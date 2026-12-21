#include "program.hpp"
#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <utility>

namespace orbit::detail {
namespace {
void require(bool valid, const char* reason) {
    if (!valid) throw std::invalid_argument(reason);
}

double value(const Polynomial& p, double t) {
    return p[0]+t*(p[1]+p[2]*t);
}

void validate_curve(const Force& f, const BodySpec& body, std::size_t slot,
                    const Geometry& geometry, std::vector<double>& edges) {
    const auto& p = *f.mass_kg;
    const auto [a,b,c] = p;
    double lo = a, hi = a;
    const auto check = [&](double t) {
        const double m = value(p,t);
        require(std::isfinite(m) && m>0., "Mass must be finite and positive throughout the interval");
        lo = std::min(lo,m);
        hi = std::max(hi,m);
    };
    check(0.);
    check(f.duration_s);
    if (c!=0.) {
        const double extremum = -.5*b/c;
        if (0.<extremum && extremum<f.duration_s) {
            check(extremum);
            edges.push_back(f.start_s+extremum);
        }
    }
    geometry.validate_mass_range(slot,lo,hi);
    // A quadratic can cross the same mass-stage boundary twice. Preserve
    // both sweep edges without forcing the integrator to restart there.
    const auto add = [&](double t) {
        if (0.<t && t<f.duration_s) edges.push_back(f.start_s+t);
    };
    for (const auto& stage : body.mass_stages) {
        if (stage.limit_kg<=lo || stage.limit_kg>=hi) continue;
        const double d = a-stage.limit_kg;
        if (c==0.) {
            if (b!=0.) add(-d/b);
        } else {
            const long double disc = static_cast<long double>(b)*b-4.L*c*d;
            if (disc<0.) continue;
            const auto q = -.5L*(b+std::copysign(std::sqrt(disc),b));
            add(double(q/c));
            if (q!=0.) add(double(d/q));
        }
    }
}
} // namespace

double start(const Input& input) {
    return std::visit([](const auto& v) { return v.start_s; }, input);
}
double end(const Input& input) {
    if (auto f=std::get_if<Force>(&input)) return f->end_s();
    if (auto tau=std::get_if<Torque>(&input)) return tau->end_s();
    return start(input);
}
const Channel& channel(const Input& input) {
    return std::visit([](const auto& v)->const Channel& { return v.channel; }, input);
}
const std::string& target(const Input& input) {
    return std::visit([](const auto& v)->const std::string& { return v.body_id; }, input);
}

double MassCurve::at(double time) const {
    return value(curve,time>=stop ? duration : std::clamp(time-epoch,0.,duration));
}

std::vector<double> Interval::masses(const std::vector<double>& times) const {
    std::vector<double> out(times.size()*fixed.size());
    for (std::size_t n=0;n<times.size();++n) {
        auto row = out.begin()+n*fixed.size();
        std::copy(fixed.begin(),fixed.end(),row);
        for (const auto& v:variable) row[v.slot]=v.at(times[n]);
    }
    return out;
}

std::vector<double> Interval::masses(const std::vector<double>& times,
                                     const std::vector<std::size_t>& slots) const {
    if (slots.size()==fixed.size()) return masses(times);
    std::vector<double> out(times.size()*slots.size());
    auto curve=variable.begin();
    for (std::size_t k=0;k<slots.size();++k) {
        const auto slot=slots[k];
        while (curve!=variable.end() && curve->slot<slot) ++curve;
        const bool changing=curve!=variable.end() && curve->slot==slot;
        for (std::size_t i=0;i<times.size();++i)
            out[i*slots.size()+k]=changing ? curve->at(times[i]) : fixed[slot];
    }
    return out;
}

Schedule::Schedule(const std::vector<BodySpec>& bodies, std::size_t rails, const Slots& slots,
                   const Geometry& geometry, std::vector<Input> inputs):commands(std::move(inputs)) {
    for (std::size_t i=0;i<commands.size();++i) {
        const auto& cmd = commands[i];
        auto found = slots.find(target(cmd));
        require(found!=slots.end() && found->second>=rails, "Missing or kinematic target");
        const auto slot = found->second;
        require(std::isfinite(start(cmd)) && start(cmd)>=0., "Invalid control epoch");
        const auto& key=channel(cmd);
        require(key.source.empty()==key.name.empty(),"Incomplete control channel");
        boundaries[start(cmd)].push_back(i);
        if (auto f=std::get_if<Force>(&cmd)) {
            require(std::isfinite(end(cmd)) && end(cmd)>start(cmd) &&
                    (!f->cutoff_s || f->duration_s==*f->cutoff_s-f->start_s),"Invalid force interval");
            const bool orbital=f->frame==Frame::RTN || f->frame==Frame::VNB;
            const bool mounted=f->frame==Frame::MountedInertial || f->frame==Frame::MountedBody;
            require(f->frame==Frame::Inertial || orbital || mounted || f->frame==Frame::Body,
                    "Unknown force frame");
            require(!mounted || f->application_point_m.has_value(),"Missing mount position");
            require(!orbital ? f->reference_body_id.empty() :
                    f->reference_body_id!=f->body_id && slots.count(f->reference_body_id),
                    "Invalid frame reference");
            for (int j=0;j<3;++j)
                require(std::isfinite(f->vector[j]) && std::isfinite(f->vector[j]+f->rate[j]*f->duration_s),
                        "Invalid vector profile");
            boundaries[end(cmd)].push_back(i);
            if (f->mass_kg) histories_[slot].push_back(i);
            if (f->frame==Frame::Body || f->application_point_m) geometry.validate_rotation(slot);
            if (f->application_point_m) {
                require(!f->acceleration && !orbital,
                        "A point needs an inertial or body force in newtons");
                for (double x:*f->application_point_m)
                    require(std::isfinite(x),"Invalid application point");
            }
        } else if (const auto* tau=std::get_if<Torque>(&cmd)) {
            geometry.validate_rotation(slot);
            require(std::isfinite(end(cmd)) && end(cmd)>start(cmd) &&
                    (!tau->cutoff_s || tau->duration_s==*tau->cutoff_s-tau->start_s),"Invalid torque interval");
            for (int j=0;j<3;++j)
                require(std::isfinite(tau->vector[j]) &&
                        std::isfinite(tau->vector[j]+tau->rate[j]*tau->duration_s),"Invalid torque");
            boundaries[end(cmd)].push_back(i);
        } else {
            const auto& jump = std::get<Impulse>(cmd);
            for (double v:jump.delta_v_m_s) require(std::isfinite(v),"Invalid velocity jump");
            if (jump.mass_after_kg) histories_[slot].push_back(i);
        }
    }
    for (auto& [slot,history]:histories_) {
        const auto& body=bodies[slot];
        require(body.gravity_mass_kg==0., "Changing the mass of a gravity source is unsupported");
        // At a boundary settle the previous interval, then the instantaneous
        // jump, then the newly opening interval. Ambiguous mass writers fail.
        std::stable_sort(history.begin(),history.end(),[&](auto a,auto b){
            const auto& x=commands[a];
            const auto& y=commands[b];
            return start(x)==start(y) ? end(x)<end(y) : start(x)<start(y);
        });
        double last=-1., last_jump=-1., m=body.inertial_mass_kg;
        for (std::size_t index:history) {
            const auto& cmd=commands[index];
            require(channel(cmd)==channel(commands[history.front()]),"Conflicting mass channel owners");
            require(start(cmd)>=last,"Overlapping mass histories");
            if (auto f=std::get_if<Force>(&cmd)) {
                const auto offset=edges.size();
                validate_curve(*f,body,slot,geometry,edges);
                if (body.inertia_kg_m2 && !body.mass_stages.empty() && edges.size()>offset) {
                    auto& own=rotation_edges_[index];
                    own.assign(edges.begin()+offset,edges.end());
                    std::sort(own.begin(),own.end());
                }
                require(std::abs((*f->mass_kg)[0]-m)<=1e-13*m,
                        "Mass discontinuity requires an explicit jump");
                m=value(*f->mass_kg,f->duration_s);
            } else {
                require(start(cmd)!=last_jump,"Multiple mass jumps at the same epoch");
                last_jump=start(cmd);
                m=*std::get<Impulse>(cmd).mass_after_kg;
                require(std::isfinite(m) && m>0.,"Invalid new inertial mass");
                geometry.validate_mass_range(slot,m,m);
            }
            last=end(cmd);
        }
    }
    std::sort(edges.begin(),edges.end());
}

Interval Schedule::at(const std::vector<BodySpec>& bodies, std::size_t rails, const Slots& slots,
                      double t) const {
    Interval out;
    auto next=boundaries.upper_bound(t);
    if (next!=boundaries.end()) out.stop=next->first;
    // A checkpoint restored mid-interval must use exactly the original
    // polynomial basis, not a new one shifted to the checkpoint epoch.
    const double epoch=next==boundaries.begin() ? t : std::prev(next)->first;
    for (const auto& b:bodies) out.fixed.push_back(b.inertial_mass_kg);
    std::vector<Polynomial> mass(bodies.size());
    for (const auto& [slot,history]:histories_) {
        for (auto i:history) {
            const auto& cmd=commands[i];
            if (start(cmd)>t) break;
            if (auto f=std::get_if<Force>(&cmd)) {
                auto p=*f->mass_kg;
                const double dt=epoch-f->start_s;
                if (t>=end(cmd)) out.fixed[slot]=value(p,f->duration_s);
                else {
                    out.variable.push_back({slot,f->start_s,f->duration_s,f->end_s(),p,{}});
                    const auto edges_for_curve=rotation_edges_.find(i);
                    if (edges_for_curve!=rotation_edges_.end())
                        out.variable.back().edges=edges_for_curve->second;
                    out.fixed[slot]=value(p,dt);
                    mass[slot]={out.fixed[slot],p[1]+2*p[2]*dt,p[2]};
                }
            } else out.fixed[slot]=*std::get<Impulse>(cmd).mass_after_kg;
        }
    }
    for (const auto& cmd:commands) {
        if (const auto* tau=std::get_if<Torque>(&cmd); tau && t>=start(cmd) && t<end(cmd)) {
            out.angular.push_back({slots.at(tau->body_id),tau->start_s,tau->vector,tau->rate,
                                   tau->body_frame,std::nullopt});
        }
        auto f=std::get_if<Force>(&cmd);
        if (!f || t<start(cmd) || t>=end(cmd)) continue;
        const auto i=slots.at(f->body_id);
        const bool local=f->frame==Frame::Body || f->frame==Frame::MountedBody;
        const bool mounted=f->frame==Frame::MountedInertial || f->frame==Frame::MountedBody;
        out.body_forces |= local;
        if (f->application_point_m)
            out.angular.push_back({i,f->start_s,f->vector,f->rate,local,f->application_point_m,mounted});
        double ref=-1.;
        if (f->frame==Frame::RTN || f->frame==Frame::VNB) {
            const auto j=slots.at(f->reference_body_id);
            ref=j<rails ? -2.-double(j) : double(j-rails);
        }
        const auto frame=mounted ? (local ? Frame::Body : Frame::Inertial) : f->frame;
        std::array<double,16> row{double(i-rails),ref,double(int(frame)),double(f->acceleration),
                                  epoch,out.stop-epoch};
        for (int k=0;k<3;++k) {
            row[6+k]=f->vector[k]+(epoch-f->start_s)*f->rate[k];
            row[9+k]=f->rate[k];
        }
        row[12]=out.fixed[i];
        row[13]=mass[i][1];
        row[14]=mass[i][2];
        out.rows.push_back(row);
    }
    return out;
}

std::vector<Input> Schedule::trim(const std::string& id, double t, const Channel& key) const {
    std::vector<Input> result;
    for (auto cmd:commands) {
        if (target(cmd)==id && channel(cmd)==key) {
            if (start(cmd)>=t) continue;
            if (end(cmd)>t) {
                const auto truncate=[t](auto& f) {
                    f.duration_s=t-f.start_s;
                    f.cutoff_s=t;
                };
                if (auto* f=std::get_if<Force>(&cmd)) truncate(*f);
                else truncate(std::get<Torque>(cmd));
            }
        }
        result.push_back(std::move(cmd));
    }
    return result;
}
} // namespace orbit::detail
