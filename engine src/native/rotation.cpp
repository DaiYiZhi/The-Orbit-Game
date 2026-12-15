#include "rotation.hpp"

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
    return multiply(inverse,rotate_vector({-x,-y,-z,w},spin.momentum));
}

template<std::size_t N>
std::array<double,N> plus(std::array<double,N> value, const std::array<double,N>& rate, double dt) {
    for (std::size_t j=0;j<N;++j) value[j]+=rate[j]*dt;
    return value;
}

Vec3 load_at(const AngularLoad& load, double t) {
    return plus(load.vector,load.rate,t-load.start_s);
}

Spin derivative(const Spin& spin, double t, const Tensor& inverse, const std::vector<AngularLoad>& loads) {
    const auto [x,y,z,w]=spin.q;
    const auto [a,b,c]=body_rate(spin,inverse);
    // Right multiply by body angular velocity. Inertial L has no fictitious
    // gyroscopic torque, and stays exactly constant during a free coast.
    Spin d{{.5*(w*a+y*c-z*b),.5*(w*b+z*a-x*c),.5*(w*c+x*b-y*a),-.5*(x*a+y*b+z*c)},{}};
    for (const auto& load:loads) {
        auto torque=load_at(load,t);
        if (load.point_m) torque=cross(rotate_vector(spin.q,*load.point_m),torque);
        else if (load.body_frame) torque=rotate_vector(spin.q,torque);
        for (int j=0;j<3;++j) d.momentum[j]+=torque[j];
    }
    return d;
}

Spin integrate(const Spin& first, double t, double end, const Tensor& inverse,
               const std::vector<AngularLoad>& loads) {
    const double h=end-t;
    const auto stage=[&](const Spin& d,double dt) {
        return Spin{normalized(plus(first.q,d.q,dt)),plus(first.momentum,d.momentum,dt)};
    };
    // This RK4 update advances rotational degrees of freedom only. All
    // translation remains in IAS15, including the applied point force.
    const auto a=derivative(first,t,inverse,loads);
    const auto b=derivative(stage(a,h/2),t+h/2,inverse,loads);
    const auto c=derivative(stage(b,h/2),t+h/2,inverse,loads);
    const auto d=derivative(stage(c,h),end,inverse,loads);
    Spin out=first;
    for (int j=0;j<4;++j) out.q[j]+=h/6*(a.q[j]+2*(b.q[j]+c.q[j])+d.q[j]);
    out.q=normalized(out.q);
    for (int j=0;j<3;++j)
        out.momentum[j]+=h/6*(a.momentum[j]+2*(b.momentum[j]+c.momentum[j])+d.momentum[j]);
    if (!std::isfinite(norm(out.momentum)) || !std::isfinite(norm(body_rate(out,inverse))))
        throw std::runtime_error("Non-finite rotational state");
    return out;
}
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
        if (i<rails || !b.mass_stages.empty())
            throw std::invalid_argument("Only dynamic bodies with constant inertia may rotate dynamically");
        const auto inverse=invert(*b.inertia_kg_m2);
        Spin spin;
        const auto prior=existing.find(b.id);
        if (prior!=existing.end()) spin=*prior->second;
        else {
            spin.q=normalized(b.orientation_xyzw);
            spin.momentum=angular_momentum(spin.q,*b.inertia_kg_m2,b.angular_velocity_rad_s);
        }
        next.push_back({b.id,i,b.radius_m>0 && b.shape_center_m!=Vec3{},inverse,spin});
    }
    rotors_.swap(next);
}

RotationWindow Rotation::advance(double begin, double stop, const std::vector<AngularLoad>& loads) const {
    RotationWindow result;
    if (rotors_.empty() && loads.empty()) return result;
    if (!(stop>begin) || !std::isfinite(stop-begin))
        throw std::invalid_argument("Invalid rotational window");
    result.paths_.reserve(rotors_.size());
    for (const auto& r:rotors_) result.paths_.push_back({r.slot,r.contact,r.inverse,{},{{begin,r.spin}}});
    for (const auto& load:loads) {
        auto it=std::lower_bound(result.paths_.begin(),result.paths_.end(),load.slot,
            [](const auto& path,std::size_t slot){ return path.slot<slot; });
        if (it==result.paths_.end() || it->slot!=load.slot || (load.point_m && load.body_frame))
            throw std::invalid_argument("Invalid torque target or point force frame");
        it->loads.push_back(load);
    }
    std::size_t steps=0;
    for (auto& path:result.paths_) {
        // Motion of a linearly varying load is bounded by its endpoint
        // magnitudes. Rotation of the local arm preserves its length.
        const auto bound=inverse_bound(path.inverse);
        double acceleration=0.;
        for (const auto& load:path.loads) {
            const double torque=std::max(norm(load_at(load,begin)),norm(load_at(load,stop)));
            acceleration+=bound*torque*(load.point_m ? norm(*load.point_m) : 1.);
        }
        if (!std::isfinite(acceleration)) throw std::runtime_error("Excessive torque");
        for (double t=begin;t<stop;) {
            if (++steps>max_steps) throw std::length_error("Reduce the rotational window");
            const auto& spin=path.nodes.back().spin;
            const double speed=bound*norm(spin.momentum);
            // h * (speed + acceleration*h) bounds angular travel. This
            // remains valid for asymmetric tops and for reversals in a step.
            const double peak=.5*speed+std::hypot(.5*speed,std::sqrt(acceleration*max_angle));
            // Near a turning point, small angles can still carry large
            // changes of angular rate. Resolve the curvature separately.
            const double divisor=std::max(peak,4*std::sqrt(acceleration*max_angle));
            const double dt=divisor==0 ? stop-t : std::min(stop-t,max_angle/divisor);
            double next=dt==stop-t ? stop : std::min(stop,t+dt);
            if (next-t>dt) next=std::nextafter(next,t);
            if (!(next>t)) throw std::length_error("Angular step below time resolution");
            auto advanced=integrate(spin,t,next,path.inverse,path.loads);
            path.nodes.push_back({next,advanced});
            t=next;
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
        state.angular_velocity_rad_s[r.slot]=body_rate(r.spin,r.inverse);
        state.angular_momentum_kg_m2_s[r.slot]=r.spin.momentum;
    }
}

Quaternion RotationWindow::orientation(std::size_t slot, double t) const {
    const auto path=std::lower_bound(paths_.begin(),paths_.end(),slot,
        [](const auto& p,std::size_t index){return p.slot<index;});
    if (path==paths_.end() || path->slot!=slot || !std::isfinite(t) ||
        t<path->nodes.front().time || t>path->nodes.back().time)
        throw std::invalid_argument("Missing dynamic orientation");
    const auto it=std::lower_bound(path->nodes.begin(),path->nodes.end(),t,
        [](const Node& node,double at){return node.time<at;});
    if (it->time==t) return it->spin.q;
    // An extra IAS15 or Rail endpoint observes the same angular trajectory
    // without splitting or otherwise perturbing any accepted rotation step.
    const auto& left=*std::prev(it);
    return integrate(left.spin,left.time,t,path->inverse,path->loads).q;
}

void RotationWindow::add_edges(double start,double end,std::vector<double>& grid) const {
    for (const auto& path:paths_) if (path.contact)
        for (const auto& node:path.nodes) if (node.time>start && node.time<end) grid.push_back(node.time);
}
} // namespace orbit::detail
