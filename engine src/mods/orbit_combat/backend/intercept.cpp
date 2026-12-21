#include "intercept.hpp"
#include <mission.hpp>
#include <numeric>
#include <unordered_map>

namespace combat {
namespace {
// Straight relative motion gives sampling hints only, never a fire solution.
std::vector<double> hints(Vec3 r,Vec3 v,double speed,double limit) {
    std::vector<double> result;
    auto add=[&](double t) {
        if (t>1e-5 && t<limit && std::isfinite(t)) result.push_back(t);
    };
    auto a=dot(v,v)-speed*speed,b=dot(r,v),c=dot(r,r),d=b*b-a*c;
    if (d>=0.) {
        const auto q=-b-std::copysign(std::sqrt(d),b);
        if (a!=0.) add(q/a);
        if (q!=0.) add(c/q);
    }
    add(closest_time(r,v));
    add(length(r)/speed);
    return result;
}
} // namespace

std::vector<BodySpec> Environment::bodies(const State& s) const {
    if (spec.mode==orbit::Mode::Rail) return {};
    auto result=sources;
    for (auto& b:result) {
        const auto& r=at(s,b.id);
        b.position_m=pos(r);
        b.velocity_m_s=vel(r);
    }
    return result;
}
orbit::WorldSpec Environment::interval(double t,double duration) const {
    auto out=spec;
    out.initial_time_s=t;
    out.window_s=duration+1.;
    out.gravity_threads=1;
    // Prediction and projectile propagation have no contact side effects.
    // Live sweeps use the separate, Jolt-enabled query world.
    out.contacts=false;
    return out;
}
double Environment::horizon(double now,double span) const {
    return end>0.?std::max(0.,std::min(end-now,span)):span;
}
const BodySpec& Environment::primary(const string& id) const {
    for (const auto& b:sources) if (b.id==id) return b;
    throw std::invalid_argument("Missing flight primary");
}

// Integrate a bounded set of non-interacting samples together. Keep the
// original end time of every request via the SDK's dense IAS15 output.
// Keep spans close to avoid advancing short shots deep past their targets.
void propagate(const Environment& env,const State& s,std::vector<Coast>& samples) {
    for (const auto& job:samples)
        if (!(job.seconds>0. && std::isfinite(job.seconds) && s.time_s+job.seconds>s.time_s) ||
            job.rows.empty() || job.rows.size()>128) throw std::invalid_argument("Invalid coast observation");
    std::vector<std::size_t> order(samples.size());
    std::iota(order.begin(),order.end(),0);
    std::stable_sort(order.begin(),order.end(),[&](auto a,auto b){return samples[a].seconds<samples[b].seconds;});
    for (std::size_t i=0;i<order.size();) {
        const double last=std::max(samples[order[i]].seconds*3.,60.);
        auto bodies=env.bodies(s);
        std::vector<orbit::SampleRange> requests;
        std::size_t n=0,end=i;
        while (end<order.size() && end-i<96) {
            const auto& job=samples[order[end]];
            if (job.seconds>last || (n && n+job.rows.size()>512)) break;
            requests.push_back({s.time_s+job.seconds,env.sources.size()+n,job.rows.size()});
            for (const auto& r:job.rows) bodies.push_back(particle("probe."+std::to_string(n++),r));
            ++end;
        }
        const double stop=requests.back().time_s;
        orbit::World branch(env.interval(s.time_s,stop-s.time_s),std::move(bodies));
        branch.advance_to(stop);
        const auto out=branch.sample_ranges(requests);
        std::size_t slot=0;
        for (std::size_t j=i;j<end;++j) {
            for (auto& r:samples[order[j]].rows) r=out.at(slot++);
        }
        i=end;
    }
}

namespace {
struct Track {
    Row parent;
    double mu,radius;
    std::size_t primary,target;
};

class Forecast {
    double epoch;
    orbit::World branch;
    State layout;
    // Coarse search epochs recur for every gun. Discard the table together
    // with this frame's forecast and never use it across live observations.
    mutable std::unordered_map<double,std::vector<Row>> coarse;

    std::array<Row,2> pair_at(const Track& sight,double t,bool reuse) const {
        const auto time=epoch+t;
        if (reuse) {
            auto hit=coarse.find(time);
            if (hit==coarse.end() && coarse.size()<128) {
                auto rows=branch.sample({time});
                hit=coarse.emplace(time,std::move(rows.front())).first;
            }
            if (hit!=coarse.end()) return {hit->second.at(sight.primary),hit->second.at(sight.target)};
        }
        auto rows=branch.sample_ranges({{time,sight.primary,1},{time,sight.target,1}});
        return {rows[0],rows[1]};
    }

    static std::vector<BodySpec> initial(const Environment& env,const State& s,const std::vector<string>& targets) {
        auto bodies=env.bodies(s);
        for (const auto& id:targets) bodies.push_back(particle(id,at(s,id)));
        return bodies;
    }
public:
    Forecast(const Environment& env,const State& s,const std::vector<string>& targets,double span):
        epoch(s.time_s),branch(env.interval(epoch,span),initial(env,s,targets)),layout(branch.state()) {
        branch.advance_to(epoch+span);
    }
    Track track(const Environment& env,const string& primary,const string& target) const {
        const auto& body=env.primary(primary);
        return {at(layout,primary),G*body.gravity_mass_kg,body.radius_m,index(layout,primary),index(layout,target)};
    }
    Row target(const Track& sight,double t) const {return branch.sample_ranges({{epoch+t,sight.target,1}}).front();}
    std::optional<Vec3> transfer(const Track& sight,const Row& shooter,double t,bool reuse=false) const {
        const auto [center,target]=pair_at(sight,t,reuse);
        const auto a=pos(shooter)-pos(sight.parent),b=pos(target)-pos(center);
        const auto v=vel(shooter)-vel(sight.parent);
        orbit_planner::LambertOptions options;
        options.max_revs=0;
        const auto reference=unit(cross(a,v));
        const auto normal=cross(unit(a),unit(b));
        options.prograde=length(normal)<1.e-13 || dot(normal,reference)>=0.;
        options.retrograde=!options.prograde;
        options.minimum_radius_m=sight.radius;
        try {
            const auto arcs=orbit_planner::solve_lambert(a,b,reference,t,sight.mu,options);
            for (const auto& arc:arcs) if (!arc.branch.long_way) return arc.leave-v;
        } catch (const std::invalid_argument&) {
            // Coincident / collinear Lambert endpoints are gaps, never a direct shot.
        }
        return std::nullopt;
    }
};

// A turret retains its own bracket, bore direction, time and correction
// count. An invalid arc only resumes this search, never a neighbour's.
struct Search {
    const Sight& gun;
    Track sight;
    std::vector<double> marks;
    double lo=0.,t=0.;
    std::size_t cursor=0;
    int attempts=0;
    Vec3 direction{};
    Search(const Sight& weapon,Track observed,const Row& target,double span):gun(weapon),sight(observed) {
        if (!(gun.speed>0. && span>1.e-5)) return;
        marks=hints(pos(target)-pos(gun.muzzle),vel(target)-vel(gun.muzzle),gun.speed,span);
        marks.push_back(span);
        for (int i=1;i<24;++i) marks.push_back(span*i*i/(24.*24.));
        std::sort(marks.begin(),marks.end());
    }
    bool next(const Forecast& paths) {
        while (cursor<marks.size()) {
            auto hi=marks[cursor++];
            auto dv=paths.transfer(sight,gun.muzzle,hi,true);
            if (!dv || length(*dv)>gun.speed+1e-7) {lo=hi;continue;}
            // An arc blocked by the planet is not a valid fixed-speed root.
            // Scale the speed residual by flight time to remove the
            // short-transfer singularity. Use bracketed interpolation while
            // both arcs exist and bisect on gaps or stalled interpolation.
            double lower=0.,upper=hi*(length(*dv)-gun.speed);
            for (int i=0;i<48 && hi-lo>1e-10 && std::abs(upper)>1.e-6*std::min(1.,hi);++i) {
                double mid=.5*(lo+hi);
                if (i<12 && lower>0. && upper<0. && i%4!=3) {
                    const auto estimate=hi+(hi-lo)*upper/(lower-upper);
                    if (estimate>lo && estimate<hi) mid=estimate;
                }
                auto candidate=paths.transfer(sight,gun.muzzle,mid);
                const double residual=candidate?mid*(length(*candidate)-gun.speed):0.;
                if (!candidate || residual>0.) {
                    lo=mid;
                    lower=residual;
                } else {
                    hi=mid;
                    upper=residual;
                    dv=candidate;
                }
            }
            lo=hi;
            if (std::abs(length(*dv)-gun.speed)<.002 && hi>1e-5) {
                direction=unit(*dv);
                t=hi;
                attempts=0;
                return true;
            }
        }
        return false;
    }
    bool correct(const Forecast& paths,const Row& shot,Solution& out) {
        const auto goal=paths.target(sight,t);
        const auto error=pos(goal)-pos(shot),dv=vel(shot)-vel(goal);
        const double miss=length(error);
        ++attempts;
        if (miss<=.02 || (attempts==5 && miss<=.25)) {
            out={true,direction,pos(goal),t,miss,gun.speed};
            return false;
        }
        if (attempts==5 || std::abs(dot(dv,direction))<1.e-5) return next(paths);
        // Keep the exact muzzle speed. Correct transverse residual by
        // pointing, and along-track residual by changing arrival time.
        const double dt=dot(error,direction)/dot(dv,direction);
        direction=unit(direction+(error-dv*dt)*(1./(gun.speed*t)));
        t+=dt;
        return (t>1e-5 && t<=marks.back()) || next(paths);
    }
};
} // namespace

std::vector<Solution> intercepts(const Environment& env,const State& s,const std::vector<Sight>& guns,double span) {
    std::vector<Solution> out(guns.size());
    const double limit=env.horizon(s.time_s,span);
    if (limit<=1.e-5) return out;
    for (std::size_t begin=0;begin<guns.size();) {
        // Limit the work per dense sample. Multiple mounts tracking one
        // body can observe exactly the same coasting trajectory.
        std::vector<string> targets;
        std::size_t end=begin;
        while (end<guns.size() && end-begin<192) {
            const auto& id=guns[end].target;
            if (std::find(targets.begin(),targets.end(),id)==targets.end()) {
                if (targets.size()==48) break;
                targets.push_back(id);
            }
            ++end;
        }
        Forecast paths(env,s,targets,limit);
        std::vector<Search> search;
        std::vector<std::size_t> pending;
        for (std::size_t i=begin;i<end;++i) {
            const auto& gun=guns[i];
            search.emplace_back(gun,paths.track(env,gun.primary,gun.target),at(s,gun.target),limit);
            if (search.back().next(paths)) pending.push_back(i-begin);
        }
        while (!pending.empty()) {
            std::vector<Coast> samples;
            for (const auto k:pending) {
                const auto& aim=search[k];
                const auto& muzzle=aim.gun.muzzle;
                samples.push_back({aim.t,{row(pos(muzzle),vel(muzzle)+aim.direction*aim.gun.speed)}});
            }
            propagate(env,s,samples);
            std::size_t keep=0;
            for (std::size_t i=0;i<pending.size();++i) {
                const auto k=pending[i];
                if (search[k].correct(paths,samples[i].rows[0],out[begin+k])) pending[keep++]=k;
            }
            pending.resize(keep);
        }
        begin=end;
    }
    return out;
}

Solution intercept(const Environment& env,const State& s,const Sight& gun,double span) {
    return intercepts(env,s,{gun},span).front();
}

std::vector<std::optional<Vec3>> pursuit_arcs(const Environment& env,const State& s,
        const string& primary,const string& target,const Row& observed,const Row& from,double span,const std::vector<double>& times) {
    const auto limit=env.horizon(s.time_s,span);
    std::vector<std::optional<Vec3>> changes(times.size());
    if (limit<=1e-5) return changes;
    State track;
    track.time_s=s.time_s;
    for (const auto& source:env.sources) {
        track.ids.push_back(source.id);
        track.rows.push_back(at(s,source.id));
    }
    track.ids.push_back(target);
    track.rows.push_back(observed);
    Forecast paths(env,track,{target},limit);
    auto sight=paths.track(env,primary,target);
    for (std::size_t i=0;i<times.size();++i)
        if (times[i]>0. && times[i]<=limit) changes[i]=paths.transfer(sight,from,times[i]);
    return changes;
}
} // namespace combat
