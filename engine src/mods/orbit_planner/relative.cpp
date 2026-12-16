#include "relative.hpp"
#include <algorithm>
#include <cmath>
#include <limits>
#include <stdexcept>

namespace orbit_planner {
namespace {
constexpr double tau=6.2831853071795864769;
Vec3 r(Row a) { return {a[0],a[1],a[2]}; }
Vec3 v(Row a) { return {a[3],a[4],a[5]}; }
Vec3 add(Vec3 a,Vec3 b) { return {a[0]+b[0],a[1]+b[1],a[2]+b[2]}; }
Vec3 mul(Vec3 a,double k) { return {a[0]*k,a[1]*k,a[2]*k}; }
Vec3 sub(Vec3 a,Vec3 b) { return add(a,mul(b,-1.)); }
double dot(Vec3 a,Vec3 b) { return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]; }
Vec3 cross(Vec3 a,Vec3 b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
double norm(Vec3 v) { return std::hypot(v[0],v[1],v[2]); }
Vec3 unit(Vec3 a) {
    const auto n=norm(a);
    if (!(n>0.)) throw std::invalid_argument("Undefined meeting frame");
    return mul(a,1./n);
}
struct Axes {
    Vec3 x,z,y;
    explicit Axes(Row b):x(unit(r(b))),z(unit(cross(x,v(b)))),y(cross(z,x)) {}
    Vec3 project(Vec3 w) const { return {dot(w,x),dot(w,y),dot(w,z)}; }
    Vec3 inertial(Vec3 w) const { return add(add(mul(x,w[0]),mul(y,w[1])),mul(z,w[2])); }
};

// Use mean anomaly to time a crossing even on an eccentric parking orbit.
// Only seeds depend on these osculating elements. The actual target is
// sampled from the checkpoint, including its previously committed burns.
std::vector<double> crossings(Row body,Vec3 ray,double mu,double low,double high,const Checkpoint& poll) {
    std::vector<double> times;
    const auto period=orbital_period(body,mu);
    const auto h=cross(r(body),v(body));
    if (!std::isfinite(period) || !(period>0.) || norm(h)==0.) return times;
    const auto eccentricity=sub(mul(cross(v(body),h),1./mu),unit(r(body)));
    const double e=norm(eccentricity);
    if (e>=1.) return times;
    const auto p=e>1.e-10 ? unit(eccentricity) : unit(r(body));
    const auto q=cross(unit(h),p);
    const auto mean=[&](Vec3 dir) {
        const auto f=std::atan2(dot(dir,q),dot(dir,p));
        const auto E=std::atan2(std::sqrt(1.-e*e)*std::sin(f),e+std::cos(f));
        return E-e*std::sin(E);
    };
    const double phase=(mean(ray)-mean(r(body)))/tau;
    double t=period*(std::ceil(low/period-phase)+phase);
    for (;t<=high;t+=period) {
        if (poll) poll();
        if (t>=low) times.push_back(t);
        if (!(t+period>t)) break;
    }
    return times;
}

// Solve the Clohessy-Wiltshire position block for the initial relative
// velocity. Transform both velocities with their respective rotating frames.
std::optional<MeetingSeed> hill(const MeetingGeometry& g) {
    const Axes a(g.target),b(g.target_end);
    const double n=std::sqrt(g.mu/std::pow(norm(r(g.target)),3));
    const auto xyz=a.project(sub(r(g.craft),r(g.target)));
    const auto goal=b.project(g.offset);
    const double t=n*g.duration,s=std::sin(t),c=std::cos(t),d=2.*std::pow(std::sin(t*.5),2);
    const double det=s*(4.*s-3.*t)+4.*d*d;
    if (std::abs(det)<1.e-12 || std::abs(s)<1.e-9) return {};
    const double X=n*(goal[0]-(4.-3.*c)*xyz[0]);
    const double Y=n*(goal[1]-xyz[1]-6.*(s-t)*xyz[0]);
    const Vec3 w{((4.*s-3.*t)*X-2.*d*Y)/det,(2.*d*X+s*Y)/det,
                 n*(goal[2]-c*xyz[2])/s};
    const auto initial=a.inertial({w[0]-n*xyz[1],w[1]+n*xyz[0],w[2]});
    const auto end=b.inertial({3.*n*s*xyz[0]+c*w[0]+2.*s*w[1]-n*goal[1],
        -6.*n*d*xyz[0]-2.*s*w[0]+(4.*c-3.)*w[1]+n*goal[0],-n*s*xyz[2]+c*w[2]});
    return MeetingSeed{SeedKind::Hill,sub(initial,sub(v(g.craft),v(g.target))),
                       sub(g.final_relative_velocity,end),{}};
}
} // namespace

double orbital_period(Row state,double mu) {
    if (!(mu>0. && norm(r(state))>0.)) return std::numeric_limits<double>::infinity();
    const double inv=2./norm(r(state))-dot(v(state),v(state))/mu;
    return inv>0. ? tau/std::sqrt(mu*inv*inv*inv) : std::numeric_limits<double>::infinity();
}

double periapsis(Vec3 p,Vec3 speed,double mu) {
    const auto h=cross(p,speed);
    return dot(h,h)/(mu*(1.+norm(sub(mul(cross(speed,h),1./mu),unit(p)))));
}

std::vector<double> node_times(Row craft,Row target,double mu,double span,const Checkpoint& poll) {
    const auto h=cross(r(craft),v(craft)),other=cross(r(target),v(target));
    const auto line=cross(h,other);
    if (norm(line)<=1.e-10*norm(h)*norm(other)) return {};
    auto times=crossings(craft,line,mu,0.,span,poll);
    const auto descending=crossings(craft,mul(line,-1.),mu,0.,span,poll);
    times.insert(times.end(),descending.begin(),descending.end());
    std::sort(times.begin(),times.end());
    return times;
}

std::vector<double> phasing_times(Row craft,Row target,double mu,double low,double high,
                                  const Checkpoint& poll) {
    auto times=crossings(target,r(craft),mu,low,high,poll);
    if (mu>0.) {
        // Half-period of the Hohmann transfer and its full-turn extensions.
        const double axis=.5*(norm(r(craft))+norm(r(target)));
        const double period=tau*std::sqrt(axis*axis*axis/mu);
        for (double t=period*(std::ceil(low/period-.5)+.5);t<=high && t+period>t;t+=period) {
            if (poll) poll();
            if (t>=low) times.push_back(t);
        }
    }
    return times;
}

std::vector<MeetingSeed> meeting_seeds(const MeetingGeometry& g,const LambertOptions& options,
                                       const Checkpoint& poll) {
    std::vector<MeetingSeed> seeds;
    const auto start=r(g.craft),arrival=add(r(g.target_end),g.offset);
    const auto desired=add(v(g.target_end),g.final_relative_velocity);
    const double dt=g.duration;
    const double period=orbital_period(g.craft,g.mu);
    const auto normal=cross(start,v(g.craft));
    const auto close=norm(sub(start,r(g.target)))<.15*norm(start);
    if (options.prograde && options.min_revs==0 && dt<period && (close || dt<90. || !(g.mu>0.))) {
        const auto dv=mul(sub(arrival,r(g.free_end)),1./dt);
        seeds.push_back({SeedKind::Local,dv,sub(sub(desired,v(g.free_end)),dv),{}});
        if (g.mu>0. && close && norm(cross(r(g.target),v(g.target)))>0. &&
            norm(cross(r(g.target_end),v(g.target_end)))>0.) {
            if (const auto seed=hill(g)) seeds.push_back(*seed);
        }
    }
    if (!(g.mu>0. && norm(normal)>0. && norm(arrival)>0.)) return seeds;
    try {
        for (const auto& arc:solve_lambert(start,arrival,normal,dt,g.mu,options,poll))
            seeds.push_back({SeedKind::Lambert,sub(arc.leave,v(g.craft)),sub(desired,arc.arrive),arc.branch});
    } catch (const std::invalid_argument&) {
        // Coincident radial directions admit a family of phasing ellipses.
    }
    if (norm(sub(arrival,start))<.03*norm(start) && std::isfinite(period)) {
        const double radius=norm(start);
        const auto tangent=unit(cross(normal,start));
        const double min_axis=.5*(radius+options.minimum_radius_m);
        const double cycles=dt/(tau*std::sqrt(min_axis*min_axis*min_axis/g.mu));
        if (cycles<9007199254740991.) {
            const auto first=std::max(std::size_t(1),options.min_revs);
            const auto possible=static_cast<std::size_t>(std::floor(cycles));
            const auto last=std::min(possible,options.max_revs.value_or(possible));
            for (auto m=first;m<=last;++m) {
                if (poll) poll();
                const double a=std::cbrt(g.mu*std::pow(dt/(tau*m),2));
                if (std::min(radius,2.*a-radius)<options.minimum_radius_m || a<=.5*radius) continue;
                for (bool forward:{true,false}) {
                    if (!(forward?options.prograde:options.retrograde)) continue;
                    const auto speed=mul(tangent,(forward?1.:-1.)*std::sqrt(g.mu*(2./radius-1./a)));
                    seeds.push_back({SeedKind::Phasing,sub(speed,v(g.craft)),sub(desired,speed),
                        {m,forward,false,Root::Single,mul(unit(normal),forward?1.:-1.),tau*m}});
                }
            }
        }
    }
    return seeds;
}
} // namespace orbit_planner
