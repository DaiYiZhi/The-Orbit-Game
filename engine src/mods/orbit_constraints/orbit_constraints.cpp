#include "orbit_constraints.hpp"

#include <algorithm>
#include <cmath>
#include <set>
#include <stdexcept>
#include <utility>

namespace orbit::constraints {
namespace {
void require(bool valid, const char* why) {
    if (!valid) throw std::invalid_argument(why);
}
Vec3 add(Vec3 a, const Vec3& b) {
    for (int i=0; i<3; ++i) a[i]+=b[i];
    return a;
}
Vec3 sub(Vec3 a, const Vec3& b) {
    for (int i=0; i<3; ++i) a[i]-=b[i];
    return a;
}
Vec3 scale(Vec3 a, double factor) {
    for (double& x:a) x*=factor;
    return a;
}
double dot(const Vec3& a, const Vec3& b) {
    return a[0]*b[0]+a[1]*b[1]+a[2]*b[2];
}
Vec3 cross(const Vec3& a, const Vec3& b) {
    return {a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]};
}
double norm(const Vec3& a) { return std::hypot(a[0],a[1],a[2]); }

Vec3 unit(const Vec3& a) {
    const auto n=norm(a);
    require(n>0 && std::isfinite(n),"Undefined contact normal");
    return scale(a,1./n);
}
Quaternion inverse(const Quaternion& q) {
    return {-q[0],-q[1],-q[2],q[3]};
}
Quaternion product(const Quaternion& a,const Quaternion& b) {
    const auto [x,y,z,w]=a;
    const auto [i,j,k,r]=b;
    return {w*i+r*x+y*k-z*j,w*j+r*y+z*i-x*k,w*k+r*z+x*j-y*i,w*r-x*i-y*j-z*k};
}
Vec3 rotate(const Quaternion& q, const Vec3& v) {
    const Vec3 axis{q[0],q[1],q[2]};
    const auto half=cross(axis,v);
    return add(v,scale(add(scale(half,q[3]),cross(axis,half)),2.));
}
Vec3 multiply(const Tensor& m,const Vec3& v) {
    const auto [a,b,c,d,e,f]=m;
    return {a*v[0]+d*v[1]+e*v[2],d*v[0]+b*v[1]+f*v[2],e*v[0]+f*v[1]+c*v[2]};
}

// Solve a symmetric positive definite inertia system by Cholesky factors.
// Scale the two sides first to avoid overflowing a cubic determinant.
Vec3 solve(const Tensor& m,const Vec3& v) {
    const double s=std::max({m[0],m[1],m[2]});
    require(s>0. && std::isfinite(s),"Invalid inertia");
    const double a=std::sqrt(m[0]/s);
    const double b=m[3]/s/a, c=m[4]/s/a;
    const double d=std::sqrt(m[1]/s-b*b), e=(m[5]/s-b*c)/d;
    const double f=std::sqrt(m[2]/s-c*c-e*e);
    require(a>0 && d>0 && f>0,"Singular inertia");
    const double p=v[0]/s/a, q=(v[1]/s-b*p)/d;
    const double z=(v[2]/s-c*p-e*q)/f/f;
    const double y=(q-e*z)/d;
    const Vec3 out{(p-b*y-c*z)/a,y,z};
    require(std::isfinite(norm(out)),"Invalid angular velocity");
    return out;
}
Vec3 spin(const BodySpec& b) {
    return rotate(b.orientation_xyzw,b.angular_velocity_rad_s);
}
Vec3 spin_momentum(const BodySpec& b) {
    return rotate(b.orientation_xyzw,multiply(*b.inertia_kg_m2,b.angular_velocity_rad_s));
}

Tensor in_world_axes(const BodySpec& b) {
    const auto column=[&](Vec3 v) {
        return rotate(b.orientation_xyzw,multiply(*b.inertia_kg_m2,rotate(inverse(b.orientation_xyzw),v)));
    };
    const auto x=column({1.,0.,0.}), y=column({0.,1.,0.}), z=column({0.,0.,1.});
    return {x[0],y[1],z[2],x[1],x[2],y[2]};
}

void copy_state(BodySpec& b,const State& s,std::size_t i) {
    const auto& r=s.rows.at(i);
    std::copy_n(r.begin(),3,b.position_m.begin());
    std::copy_n(r.begin()+3,3,b.velocity_m_s.begin());
    b.orientation_xyzw=s.orientations_xyzw.at(i);
    b.angular_velocity_rad_s=s.angular_velocity_rad_s.at(i);
    b.epoch_s=s.time_s;
}

// Both impulses use a common point, including the small positional error
// introduced by narrowing local sphere casts to Jolt's float precision.
struct Contact {
    Vec3 normal, arm_a, arm_b;
    BodySpec& a;
    BodySpec& b;

    Contact(Member& first,Member& second,std::size_t i,std::size_t j)
        : a(first.body),b(second.body) {
        const auto& x=first.shapes.at(i);
        const auto& y=second.shapes.at(j);
        const auto u=rotate(a.orientation_xyzw,x.center_m);
        const auto v=rotate(b.orientation_xyzw,y.center_m);
        const auto span=sub(b.position_m,a.position_m);
        normal=unit(add(span,sub(v,u)));
        arm_a=scale(add(add(u,span),add(v,scale(normal,x.radius_m-y.radius_m))),.5);
        arm_b=sub(arm_a,span);
    }

    Vec3 relative() const {
        return add(sub(b.velocity_m_s,a.velocity_m_s),sub(cross(spin(b),arm_b),cross(spin(a),arm_a)));
    }
    double inverse_mass(const Vec3& axis,const Vec3& response) const {
        auto contribution=[&](const BodySpec& body,const Vec3& arm) {
            const auto local=rotate(inverse(body.orientation_xyzw),cross(arm,axis));
            const auto observed=rotate(inverse(body.orientation_xyzw),cross(arm,response));
            return dot(axis,response)/body.inertial_mass_kg+dot(observed,solve(*body.inertia_kg_m2,local));
        };
        return contribution(a,arm_a)+contribution(b,arm_b);
    }
    double effective_inverse_mass(const Vec3& axis) const { return inverse_mass(axis,axis); }
    void apply(const Vec3& impulse) {
        auto kick=[](BodySpec& body,const Vec3& arm,const Vec3& d) {
            body.velocity_m_s=add(body.velocity_m_s,scale(d,1./body.inertial_mass_kg));
            const auto local=rotate(inverse(body.orientation_xyzw),cross(arm,d));
            body.angular_velocity_rad_s=add(body.angular_velocity_rad_s,solve(*body.inertia_kg_m2,local));
            require(std::isfinite(norm(body.velocity_m_s)) && std::isfinite(norm(body.angular_velocity_rad_s)),
                    "Impulse overflow");
        };
        kick(a,arm_a,scale(impulse,-1.));
        kick(b,arm_b,impulse);
    }
};
} // namespace

Rig::Rig(Member first, Member second, Policy policy, double time_s)
    : members_{std::move(first),std::move(second)},policy_(policy),time_(time_s) {
    require(std::isfinite(time_) && time_>=0. && policy.restitution>=0. && policy.restitution<=1. &&
            policy.friction>=0. && std::isfinite(policy.friction) && policy.max_closing_m_s>=0. &&
            std::isfinite(policy.max_closing_m_s) && policy.max_lateral_m_s>=0. &&
            std::isfinite(policy.max_lateral_m_s) && policy.max_angle_rad>=0. &&
            policy.max_angle_rad<=std::acos(-1.)/2.,"Invalid local constraint policy");
    for (auto& member:members_) {
        auto& body=member.body;
        require(body.gravity_mass_kg==0. && body.mass_stages.empty() && body.inertia_kg_m2 &&
                !member.shapes.empty() && member.shapes.size()<=128,
                "Expected fixed positive inertia, local bodies and 1-128 spheres");
        body.epoch_s=time_;
        std::set<std::string> ids;
        for (const auto& shape:member.shapes)
            require(!shape.id.empty() && ids.insert(shape.id).second && shape.radius_m>0. &&
                    std::isfinite(shape.radius_m) && std::isfinite(norm(shape.center_m)),
                    "Invalid or duplicate component sphere");
    }
    // Share the engine's numerical checks for body frames, masses and tensors.
    WorldSpec spec;
    spec.initial_time_s=time_;
    const auto checked=World(spec,bodies()).state();
    for (std::size_t i=0;i<2;++i) copy_state(members_[i].body,checked,i);
}

void Rig::set_armed(bool enabled) {
    require(!locked_,"Release the joint before changing authorization");
    armed_=enabled;
}

std::vector<BodySpec> Rig::bodies() const {
    return {members_[0].body,members_[1].body};
}

Vec3 Rig::center_m(std::size_t index,const std::string& shape_id) const {
    const auto& m=members_.at(index);
    for (const auto& shape:m.shapes) if (shape.id==shape_id)
        return add(m.body.position_m,rotate(m.body.orientation_xyzw,shape.center_m));
    throw std::invalid_argument("Unknown component sphere");
}

Totals Rig::totals() const {
    Totals result;
    for (const auto& member:members_) {
        const auto& b=member.body;
        const auto p=scale(b.velocity_m_s,b.inertial_mass_kg), l=spin_momentum(b);
        result.mass_kg+=b.inertial_mass_kg;
        result.momentum_kg_m_s=add(result.momentum_kg_m_s,p);
        result.angular_momentum_kg_m2_s=add(result.angular_momentum_kg_m2_s,add(l,cross(b.position_m,p)));
        result.kinetic_j+=.5*(dot(b.velocity_m_s,p)+dot(spin(b),l));
    }
    return result;
}

void Rig::coast(double end,double window) {
    if (end==time_) return;
    WorldSpec spec;
    spec.initial_time_s=time_;
    spec.window_s=window;
    World motion(spec,bodies());
    motion.advance_to(end);
    const auto s=motion.state();
    for (std::size_t i=0;i<2;++i) copy_state(members_[i].body,s,i);
    time_=end;
}

void Rig::project_joint(double end,double window) {
    // The aggregate frame initially coincides with inertial axes. Merge each
    // rotated inertia about the common COM and include orbital angular momentum.
    const auto& a=members_[0].body;
    const auto& b=members_[1].body;
    BodySpec assembly;
    assembly.id="assembly";
    assembly.inertial_mass_kg=a.inertial_mass_kg+b.inertial_mass_kg;
    const double ratio=b.inertial_mass_kg/assembly.inertial_mass_kg;
    const auto span=sub(b.position_m,a.position_m);
    assembly.position_m=add(a.position_m,scale(span,ratio));
    assembly.velocity_m_s=add(a.velocity_m_s,scale(sub(b.velocity_m_s,a.velocity_m_s),ratio));
    const std::array<Vec3,2> arms{scale(span,-ratio),scale(span,1.-ratio)};
    Tensor inertia{};
    Vec3 angular{};
    for (std::size_t i=0;i<2;++i) {
        const auto& part=members_[i].body;
        const auto rotated=in_world_axes(part);
        const auto [x,y,z]=arms[i];
        const Tensor shift{y*y+z*z,x*x+z*z,x*x+y*y,-x*y,-x*z,-y*z};
        for (std::size_t j=0;j<6;++j) inertia[j]+=rotated[j]+part.inertial_mass_kg*shift[j];
        const auto rel=sub(part.velocity_m_s,assembly.velocity_m_s);
        angular=add(angular,add(spin_momentum(part),scale(cross(arms[i],rel),part.inertial_mass_kg)));
    }
    assembly.inertia_kg_m2=inertia;
    assembly.angular_velocity_rad_s=solve(inertia,angular);
    assembly.epoch_s=time_;
    if (end>time_) {
        WorldSpec spec;
        spec.initial_time_s=time_;
        spec.window_s=window;
        World body(spec,{assembly});
        body.advance_to(end);
        copy_state(assembly,body.state(),0);
    }
    const auto omega=spin(assembly);
    for (std::size_t i=0;i<2;++i) {
        auto& part=members_[i].body;
        const auto arm=rotate(assembly.orientation_xyzw,arms[i]);
        part.orientation_xyzw=product(assembly.orientation_xyzw,part.orientation_xyzw);
        auto& q=part.orientation_xyzw;
        const double length=std::hypot(std::hypot(q[0],q[1]),std::hypot(q[2],q[3]));
        require(length>0. && std::isfinite(length),"Invalid joint orientation");
        for (double& x:q) x/=length;
        part.position_m=add(assembly.position_m,arm);
        part.velocity_m_s=add(assembly.velocity_m_s,cross(omega,arm));
        part.angular_velocity_rad_s=rotate(inverse(part.orientation_xyzw),omega);
        part.epoch_s=end;
    }
    time_=end;
}

bool Rig::resolve(std::size_t first, std::size_t second, Hit& hit) {
    Contact c(members_[0],members_[1],first,second);
    const auto& x=members_[0].shapes[first];
    const auto& y=members_[1].shapes[second];
    const auto velocity=c.relative();
    const double closing=-dot(velocity,c.normal);
    if (!std::isfinite(closing)) throw std::runtime_error("Contact speed overflow");
    // A new query at the same boundary sees the separating pair at t=0
    // again. Do not impart a second impulse or emit a second impact.
    if (!(closing>1.e-12)) return false;
    const auto lateral=add(velocity,scale(c.normal,closing));
    hit={time_,x.id,y.id,false,closing,0.};
    if (armed_ && x.port && y.port && closing<=policy_.max_closing_m_s &&
        norm(lateral)<=policy_.max_lateral_m_s) {
        const auto nose_a=rotate(c.a.orientation_xyzw,{0.,0.,-1.});
        const auto nose_b=rotate(c.b.orientation_xyzw,{0.,0.,-1.});
        const double threshold=std::cos(policy_.max_angle_rad);
        if (dot(nose_a,c.normal)>=threshold && dot(nose_b,c.normal)<=-threshold) {
            locked_=hit.locked=true;
            armed_=false;
            joint_={first,second};
            project_joint(time_);
            return true;
        }
    }

    const double knn=c.effective_inverse_mass(c.normal);
    hit.impulse_ns=(1.+policy_.restitution)*closing/knn;
    c.apply(scale(c.normal,hit.impulse_ns));
    if (policy_.friction>0.) {
        // Eliminate the normal row of the coupled contact matrix. Applying
        // -jt along the slip must also change jn by Knt/Knn * jt to keep the
        // requested rebound. Project jt onto the *final* Coulomb cone.
        const auto post=c.relative();
        const auto slip=sub(post,scale(c.normal,dot(post,c.normal)));
        const auto speed=norm(slip);
        if (speed>1.e-12) {
            const auto tangent=scale(slip,1./speed);
            const double cross_term=c.inverse_mass(tangent,c.normal);
            const double ratio=cross_term/knn;
            const double effective=c.effective_inverse_mass(tangent)-cross_term*ratio;
            require(effective>0. && std::isfinite(effective),"Singular contact inertia");
            double value=speed/effective;
            const double denominator=1.-policy_.friction*ratio;
            if (denominator>0.) value=std::min(value,policy_.friction*hit.impulse_ns/denominator);
            hit.impulse_ns+=value*ratio;
            c.apply(add(scale(c.normal,value*ratio),scale(tangent,-value)));
        }
    }
    return true;
}

void Rig::separate(double relative_speed_m_s) {
    require(locked_ && relative_speed_m_s>0 && std::isfinite(relative_speed_m_s),
            "Separation requires a locked pair and a positive speed");
    Rig candidate=*this;
    Contact c(candidate.members_[0],candidate.members_[1],joint_[0],joint_[1]);
    const double impulse=relative_speed_m_s/c.effective_inverse_mass(c.normal);
    c.apply(scale(c.normal,impulse));
    candidate.locked_=false;
    candidate.armed_=false;
    *this=std::move(candidate);
}

std::vector<Hit> Rig::simulate(double target, const WorldSpec& spec) {
    std::vector<Hit> hits;
    while (time_<target) {
        if (locked_) {
            project_joint(target,spec.window_s);
            break;
        }
        // Identical free-body kinematics for each offset shape. The copies
        // have zero gravitational mass and may never influence each other.
        // Filter their same-member notifications before response.
        std::vector<BodySpec> shapes;
        shapes.reserve(members_[0].shapes.size()+members_[1].shapes.size());
        for (const auto& m:members_) {
            for (const auto& s:m.shapes) {
                auto proxy=m.body;
                proxy.id=std::to_string(shapes.size());
                proxy.radius_m=s.radius_m;
                proxy.shape_center_m=s.center_m;
                // A free spherical rotor has constant body-axis omega. Use
                // the engine's analytic pose for every offset on that rotor.
                // The two physical members retain their complete tensors.
                const auto& tensor=*m.body.inertia_kg_m2;
                if (tensor[0]==tensor[1] && tensor[0]==tensor[2] &&
                    tensor[3]==0. && tensor[4]==0. && tensor[5]==0.)
                    proxy.inertia_kg_m2.reset();
                shapes.push_back(std::move(proxy));
            }
        }
        WorldSpec settings;
        // A proxy is not a gravity source. Do not inherit an accelerated
        // all-body summation backend or a global zero-force error estimate.
        settings.contacts=true;
        settings.jolt_executable=spec.jolt_executable;
        // Bound total proxy work for non-spherical rotors as well. World
        // retains the same Jolt worker across these numerical sub-windows.
        settings.window_s=std::min(spec.window_s,3600./shapes.size());
        settings.initial_time_s=time_;
        World check(settings,std::move(shapes));
        check.advance_to(target);
        const std::size_t split=members_[0].shapes.size();
        bool changed=false;
        for (const auto& event:check.events(0,"contact.begin")) {
            const auto a=static_cast<std::size_t>(std::stoul(event.bodies.at(0)));
            const auto b=static_cast<std::size_t>(std::stoul(event.bodies.at(1)));
            const auto i=std::min(a,b), j=std::max(a,b);
            if (i>=split || j<split) continue;
            // First cross-member Jolt hit invalidates the trajectory suffix.
            // Replay only the accepted prefix, including the impact epoch.
            coast(event.time_s,spec.window_s);
            Hit hit;
            if (!resolve(i,j-split,hit)) continue;
            if (hits.size()>=64) throw std::runtime_error("Too many contact transitions in one command");
            hits.push_back(std::move(hit));
            changed=true;
            break;
        }
        if (!changed) coast(target,spec.window_s);
    }
    return hits;
}

std::vector<Hit> Rig::advance_to(double target_s, const WorldSpec& spec) {
    require(spec.mode==Mode::NBody && spec.contacts && spec.rail_path.empty() &&
            spec.rail_sha256.empty() && !spec.origin && spec.window_s>0. && std::isfinite(spec.window_s),
            "Local constraints require Jolt and a free-space N-body configuration");
    require(std::isfinite(target_s) && target_s>=time_ && target_s-time_<=3600.,
            "Expected a finite forward interval of at most one hour");
    Rig candidate=*this;
    auto result=candidate.simulate(target_s,spec);
    *this=std::move(candidate);
    return result;
}

} // namespace orbit::constraints
