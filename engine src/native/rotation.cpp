#include "program.hpp"

#include <algorithm>
#include <cmath>
#include <iterator>
#include <stdexcept>
#include <unordered_map>

namespace orbit::detail {
namespace {
// The same 0.1 degree maximum angular excursion as kinematic contact sweeps.
constexpr double max_angle = 0.0017453292519943296;
constexpr std::size_t max_steps = 1'000'000;

double norm(const Vec3& v) { return std::hypot(v[0], v[1], v[2]); }

Vec3 cross(const Vec3& a, const Vec3& b) {
    return {a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]};
}

Vec3 multiply(const Tensor& a, const Vec3& v) {
    const auto [x, y, z] = v;
    return {a[0]*x+a[3]*y+a[4]*z, a[3]*x+a[1]*y+a[5]*z, a[4]*x+a[5]*y+a[2]*z};
}

double inverse_bound(const Tensor& inverse) {
    const auto [a,b,c,d,e,f] = inverse;
    return std::max({a+std::abs(d)+std::abs(e), b+std::abs(d)+std::abs(f), c+std::abs(e)+std::abs(f)});
}

Tensor invert(const Tensor& tensor) {
    // Scale out the unit magnitude. Sylvester's criterion rejects a singular
    // spin axis even if the inertia would be admissible for a static shape.
    const double scale=std::max({tensor[0],tensor[1],tensor[2]});
    if (!(scale>0) || !realizable_inertia(tensor))
        throw std::invalid_argument("Invalid rotational inertia tensor");
    const long double a=tensor[0]/scale, b=tensor[1]/scale, c=tensor[2]/scale;
    const long double d=tensor[3]/scale, e=tensor[4]/scale, f=tensor[5]/scale;
    const long double determinant=a*(b*c-f*f)+d*(e*f-c*d)+e*(d*f-b*e);
    if (!(a>0 && a*b>d*d && determinant>0))
        throw std::invalid_argument("Rotation requires positive definite inertia");
    const long double factor=1.L/(determinant*scale);
    Tensor inverse{double((b*c-f*f)*factor), double((a*c-e*e)*factor), double((a*b-d*d)*factor),
                   double((e*f-d*c)*factor), double((d*f-b*e)*factor), double((d*e-a*f)*factor)};
    if (!(inverse[0]>0 && inverse[1]>0 && inverse[2]>0 && std::isfinite(inverse_bound(inverse))))
        throw std::invalid_argument("Unrepresentable inverse inertia tensor");
    return inverse;
}

Quaternion normalized(Quaternion q) {
    const double length=std::hypot(std::hypot(q[0],q[1]),std::hypot(q[2],q[3]));
    if (!(length>0 && std::isfinite(length))) throw std::runtime_error("Undefined rotor orientation");
    for (double& v:q) v/=length;
    return q;
}

Vec3 body_rate(const Spin& spin, const Tensor& inverse) {
    const auto [x,y,z,w]=spin.q;
    return multiply(inverse,rotate_vector({-x,-y,-z,w},spin.angular));
}

template<std::size_t N>
std::array<double,N> plus(std::array<double,N> value, const std::array<double,N>& rate, double dt) {
    for (std::size_t j=0;j<N;++j) value[j]+=rate[j]*dt;
    return value;
}

Vec3 load_at(const AngularLoad& load, double t) {
    return plus(load.vector,load.rate,t-load.start_s);
}

Vec3 unrotate(const Quaternion& q,const Vec3& v) {
    return rotate_vector({-q[0],-q[1],-q[2],q[3]},v);
}

Spin derivative(const Spin& spin, double t, const RotationLaw& law, const std::vector<AngularLoad>& loads) {
    const auto [x,y,z,w]=spin.q;
    const auto omega=law.profile ? spin.angular : body_rate(spin,law.inverse);
    const auto [a,b,c]=omega;
    Spin d{{.5*(w*a+y*c-z*b),.5*(w*b+z*a-x*c),.5*(w*c+x*b-y*a),-.5*(x*a+y*b+z*c)},{}};
    Tensor inertia{};
    Vec3 center{};
    if (law.profile) center=center_at(*law.profile,law.mass_at(t),&inertia);
    for (const auto& load:loads) {
        auto torque=load_at(load,t);
        if (load.body_frame) torque=rotate_vector(spin.q,torque);
        if (load.point_m) {
            Vec3 arm=*load.point_m;
            if (load.mounted) arm=plus(arm,center,-1.);
            torque=cross(rotate_vector(spin.q,arm),torque);
        }
        for (int j=0;j<3;++j) d.angular[j]+=torque[j];
    }
    if (law.profile) {
        // Mass entering/leaving co-rotates locally. Its angular momentum flux
        // I' * omega cancels that term in Euler's equation about the current
        // COM. Any additional exhaust torque is an explicit external load.
        const auto gyro=cross(omega,multiply(inertia,omega));
        d.angular=multiply(invert(inertia),plus(unrotate(spin.q,d.angular),gyro,-1.));
    }
    return d;
}

Spin integrate(const Spin& first, double t, double end, const RotationLaw& law,
               const std::vector<AngularLoad>& loads) {
    const double h=end-t;
    const auto stage=[&](const Spin& d,double dt) {
        return Spin{normalized(plus(first.q,d.q,dt)),plus(first.angular,d.angular,dt)};
    };
    const auto a=derivative(first,t,law,loads);
    const auto b=derivative(stage(a,h/2),t+h/2,law,loads);
    const auto c=derivative(stage(b,h/2),t+h/2,law,loads);
    const auto d=derivative(stage(c,h),end,law,loads);
    Spin out=first;
    for (int j=0;j<4;++j) out.q[j]+=h/6*(a.q[j]+2*(b.q[j]+c.q[j])+d.q[j]);
    out.q=normalized(out.q);
    for (int j=0;j<3;++j)
        out.angular[j]+=h/6*(a.angular[j]+2*(b.angular[j]+c.angular[j])+d.angular[j]);
    if (!std::isfinite(norm(out.angular)) || (!law.profile && !std::isfinite(norm(body_rate(out,law.inverse)))))
        throw std::runtime_error("Non-finite rotational state");
    return out;
}

// Between consecutive mass edges the mass is monotonic, the COM traverses
// a line segment and the inertia is nondecreasing in mass in the PSD order.
struct Bounds {
    double inverse, angle=max_angle, acceleration=0., max_dt;
    Bounds(const RotationLaw& law, const std::vector<AngularLoad>& loads, double begin, double end)
        :inverse(inverse_bound(law.inverse)),max_dt(end-begin) {
        Vec3 first{},last{};
        if (law.profile) {
            Tensor lo,hi;
            const double a=law.mass_at(begin), b=law.mass_at(end);
            first=center_at(*law.profile,std::min(a,b),&lo);
            last=center_at(*law.profile,std::max(a,b),&hi);
            inverse=inverse_bound(invert(lo));
            // |omega|' <= A + B |omega|², B <= ||I^-1|| ||I||.
            // h*v <= angle/2, h²*A <= angle/16 and B*angle <= 1/8
            // keep the entire step's angular excursion below angle.
            angle=std::min(max_angle,.125/(inverse*inverse_bound(hi)));
            if (a!=b) {
                // Refine even tiny rotations during rapid mass changes.
                Tensor delta{};
                for (int j=0;j<6;++j) delta[j]=hi[j]-lo[j];
                const double variation=std::max(std::abs(a-b)/std::min(a,b),inverse*inverse_bound(delta));
                max_dt*=.005/std::max(.005,variation);
            }
        }
        for (const auto& load:loads) {
            double torque=std::max(norm(load_at(load,begin)),norm(load_at(load,end)));
            if (load.point_m) {
                const auto& p=*load.point_m;
                torque*=load.mounted ? std::max(norm(plus(p,first,-1.)),norm(plus(p,last,-1.))) : norm(p);
            }
            acceleration+=inverse*torque;
        }
        if (!std::isfinite(acceleration) || !(angle>0.)) throw std::runtime_error("Excessive angular load");
    }

    double step(const Spin& spin,bool staged) const {
        const double speed=staged ? norm(spin.angular) : inverse*norm(spin.angular);
        const double force=std::sqrt(acceleration*angle);
        const double peak=staged ? 2.*speed : .5*speed+std::hypot(.5*speed,force);
        const double divisor=std::max(peak,4*force);
        return divisor==0 ? max_dt : std::min(max_dt,angle/divisor);
    }
};
} // namespace

Vec3 rotate_vector(const Quaternion& q, const Vec3& v) {
    const auto [x, y, z, w] = q;
    const double i = y*v[2] - z*v[1], j = z*v[0] - x*v[2], k = x*v[1] - y*v[0];
    return {v[0] + 2*(w*i + y*k - z*j),
            v[1] + 2*(w*j + z*i - x*k),
            v[2] + 2*(w*k + x*j - y*i)};
}

Vec3 angular_momentum(const Quaternion& q, const Tensor& inertia, const Vec3& omega) {
    const auto momentum=rotate_vector(q,multiply(inertia,omega));
    if (!std::isfinite(norm(momentum))) throw std::invalid_argument("Angular momentum overflow");
    return momentum;
}

Rotation::Rotation(const std::vector<BodySpec>& bodies, std::size_t rails, double time) {
    rebind(bodies,rails,time);
}

void Rotation::rebind(const std::vector<BodySpec>& bodies, std::size_t rails, double time) {
    if (rails>bodies.size() || !std::isfinite(time))
        throw std::invalid_argument("Invalid rotation layout or epoch");
    std::unordered_map<std::string,const Spin*> existing;
    for (const auto& r:rotors_) existing.emplace(r.id,&r.spin);
    std::vector<Rotor> next;
    for (std::size_t i=0;i<bodies.size();++i) {
        const auto& b=bodies[i];
        if (!b.inertia_kg_m2) continue;
        if (i<rails) throw std::invalid_argument("Rail rotation is kinematic");
        const bool staged=!b.mass_stages.empty();
        for (const auto& stage:b.mass_stages) invert(stage.inertia_kg_m2);
        if (staged) {
            Tensor full;
            center_at(b,b.mass_stages.back().limit_kg,&full);
            invert(full);
        }
        const auto inverse=invert(*b.inertia_kg_m2);
        Spin spin;
        const auto prior=existing.find(b.id);
        if (prior!=existing.end()) spin=*prior->second;
        else {
            spin.q=normalized(b.orientation_xyzw);
            spin.angular=staged ? b.angular_velocity_rad_s : angular_momentum(spin.q,*b.inertia_kg_m2,b.angular_velocity_rad_s);
        }
        next.push_back({b.id,i,b.radius_m>0 && has_offset(b),staged,inverse,spin});
    }
    rotors_.swap(next);
}

RotationWindow Rotation::advance(double begin, double stop, const Interval& interval,
                                 const std::vector<BodySpec>& bodies) const {
    RotationWindow result;
    if (rotors_.empty() && interval.angular.empty()) return result;
    if (!(stop>begin) || !std::isfinite(stop-begin))
        throw std::invalid_argument("Invalid rotational window");
    result.paths_.reserve(rotors_.size());
    auto curve=interval.variable.begin();
    for (const auto& r:rotors_) {
        RotationLaw law{r.inverse};
        if (r.staged) {
            law.profile=&bodies.at(r.slot);
            law.mass=interval.fixed.at(r.slot);
            while (curve!=interval.variable.end() && curve->slot<r.slot) ++curve;
            if (curve!=interval.variable.end() && curve->slot==r.slot) law.curve=&*curve;
        }
        result.paths_.push_back({r.slot,r.contact,law,{},{{begin,r.spin}}});
    }
    for (const auto& load:interval.angular) {
        auto it=std::lower_bound(result.paths_.begin(),result.paths_.end(),load.slot,
            [](const auto& path,std::size_t slot){ return path.slot<slot; });
        if (it==result.paths_.end() || it->slot!=load.slot)
            throw std::invalid_argument("Invalid torque target");
        it->loads.push_back(load);
    }
    std::size_t steps=0;
    for (auto& path:result.paths_) {
        if (path.loads.empty() && path.nodes.front().spin.angular==Vec3{}) continue;
        for (double t=begin;t<stop;) {
            double end=stop;
            if (path.law.curve) {
                const auto& edges=path.law.curve->edges;
                const auto edge=std::upper_bound(edges.begin(),edges.end(),t);
                if (edge!=edges.end()) end=std::min(end,*edge);
            }
            const Bounds bounds(path.law,path.loads,t,end);
            while (t<end) {
                if (++steps>max_steps) throw std::length_error("Reduce the rotational window");
                const auto& spin=path.nodes.back().spin;
                const double dt=std::min(end-t,bounds.step(spin,path.law.profile!=nullptr));
                double next=dt==end-t ? end : std::min(end,t+dt);
                if (next-t>dt) next=std::nextafter(next,t);
                if (!(next>t)) throw std::length_error("Angular step below time resolution");
                auto advanced=integrate(spin,t,next,path.law,path.loads);
                path.nodes.push_back({next,advanced});
                t=next;
            }
        }
    }
    return result;
}

void Rotation::commit(RotationWindow&& window) noexcept {
    for (std::size_t i=0;i<rotors_.size();++i) rotors_[i].spin=window.paths_[i].nodes.back().spin;
}

void Rotation::properties(State& state) const {
    for (const auto& r:rotors_) {
        state.orientations_xyzw[r.slot]=r.spin.q;
        state.angular_velocity_rad_s[r.slot]=r.staged ? r.spin.angular : body_rate(r.spin,r.inverse);
        state.angular_momentum_kg_m2_s[r.slot]=r.staged ?
            angular_momentum(r.spin.q,state.inertia_kg_m2[r.slot],r.spin.angular) : r.spin.angular;
    }
}

Quaternion RotationWindow::orientation(std::size_t slot, double t) const {
    const auto path=std::lower_bound(paths_.begin(),paths_.end(),slot,
        [](const auto& p,std::size_t index){return p.slot<index;});
    if (path==paths_.end() || path->slot!=slot || !std::isfinite(t) ||
        t<path->nodes.front().time || (path->nodes.size()>1 && t>path->nodes.back().time))
        throw std::invalid_argument("Missing dynamic orientation");
    if (path->nodes.size()==1) return path->nodes.front().spin.q;
    const auto it=std::lower_bound(path->nodes.begin(),path->nodes.end(),t,
        [](const Node& node,double at){return node.time<at;});
    if (it->time==t) return it->spin.q;
    // An extra IAS15 or Rail endpoint observes the same angular trajectory
    // without splitting or otherwise perturbing any accepted rotation step.
    const auto& left=*std::prev(it);
    return integrate(left.spin,left.time,t,path->law,path->loads).q;
}

// IAS15 can finish a shorter prefix when its trajectory buffer fills.
void RotationWindow::truncate(double stop) {
    for (auto& path:paths_) {
        if (path.nodes.size()==1) continue;
        auto it=std::lower_bound(path.nodes.begin(),path.nodes.end(),stop,
            [](const Node& n,double t){return n.time<t;});
        if (it==path.nodes.end() || it==path.nodes.begin()) throw std::logic_error("Invalid rotation prefix");
        if (it->time!=stop) {
            const auto& prev=*std::prev(it);
            *it={stop,integrate(prev.spin,prev.time,stop,path.law,path.loads)};
        }
        path.nodes.erase(std::next(it),path.nodes.end());
    }
}

void RotationWindow::add_edges(double start,double end,std::vector<double>& grid) const {
    for (const auto& path:paths_) if (path.contact)
        for (const auto& node:path.nodes) if (node.time>start && node.time<end) grid.push_back(node.time);
}
} // namespace orbit::detail
