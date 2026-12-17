#include "mission.hpp"
#include <algorithm>
#include <cmath>
#include <limits>
#include <stdexcept>

namespace orbit_planner {
namespace {
constexpr double pi=3.14159265358979323846;
Vec3 add(Vec3 a,Vec3 b) { return {a[0]+b[0],a[1]+b[1],a[2]+b[2]}; }
Vec3 mul(Vec3 a,double k) { return {a[0]*k,a[1]*k,a[2]*k}; }
Vec3 sub(Vec3 a,Vec3 b) { return add(a,mul(b,-1.)); }
double dot(Vec3 a,Vec3 b) { return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]; }
Vec3 cross(Vec3 a,Vec3 b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
double norm(Vec3 v) { return std::hypot(v[0],v[1],v[2]); }
Vec3 unit(Vec3 v) {
    const double n=norm(v);
    if (!(n>0. && std::isfinite(n))) throw std::invalid_argument("Singular Lambert transfer");
    return mul(v,1./n);
}

// Izzo's nondimensional time of flight, T = sqrt(2 mu / s^3) * dt.
// The hypergeometric form avoids cancellation at the parabolic limit x=1.
struct TimeOfFlight {
    double l, one_minus_l2;
    double y(double x) const { return std::sqrt(one_minus_l2+l*l*x*x); }
    double eta(double x,double v) const {
        return l*x>0. ? one_minus_l2/(v+l*x) : v-l*x;
    }
    // (l*y-x)(l*y+x) = (1-l²)(l²(1-x²)-x²). Rationalize
    // the smaller term when its operands nearly cancel.
    double radial(double x,double v) const {
        if (l*x<=0.) return l*v-x;
        return one_minus_l2*(l*l*(1.-x)*(1.+x)-x*x)/(l*v+x);
    }
    double derivative_numerator(double x,double time) const {
        const double v=y(x);
        return 3.*x*time-2.*(eta(x,v)+one_minus_l2*l*x)/v;
    }
    double operator()(double x,std::size_t m) const {
        const double v=y(x), d=(1.-x)*(1.+x);
        const double e=eta(x,v);
        if (!m && x>.8 && x<1.2) {
            const double z=((l>0.?one_minus_l2/(1.+l):1.-l)-x*e)*.5;
            double sum=1.,term=1.;
            for (int i=0;i<64;++i) {
                term*=z*(3.+i)/(2.5+i);
                sum+=term;
                if (std::abs(term)<2.e-16) break;
            }
            return 2.*e*(e*e*sum/3.+l);
        }
        const double u=std::sqrt(std::abs(d));
        const double psi=d>0. ? std::atan2(e*u,x*v+l*d) : std::asinh(e*u);
        return ((psi+double(m)*pi)/u+radial(x,v))/d;
    }
    // T is strictly decreasing for M=0 and has a single minimum for M>0.
    // Bisect the derivative numerator, keeping both singular endpoints open.
    double minimum(std::size_t m) const {
        double left=0.,right=1.;
        for (int i=0;i<48;++i) {
            const double x=(left+right)*.5;
            if (derivative_numerator(x,(*this)(x,m))>0.) right=x;
            else left=x;
        }
        return (left+right)*.5;
    }
    double root(double left,double right,double target,std::size_t m,bool increasing) const {
        double x=.5*(left+right);
        for (int i=0;i<80;++i) {
            const double T=(*this)(x,m), error=T-target;
            if (std::abs(error)<=2.e-13*target) break;
            if ((error>0.)==increasing) right=x;
            else left=x;
            const double d=(1.-x)*(1.+x);
            const double slope=std::abs(d)>1.e-7 ? derivative_numerator(x,T)/d : 0.;
            const double next=slope!=0. ? x-error/slope : left;
            const double old=x;
            x=next>left && next<right ? next : (left+right)*.5;
            if (x==old || x==left || x==right) break;
        }
        return x;
    }
};

double angle(Vec3 a,Vec3 b,Vec3 axis) {
    const double theta=std::atan2(dot(cross(a,b),axis),dot(a,b));
    return theta<0. ? theta+2.*pi : theta;
}
} // namespace

std::vector<Arc> solve_lambert(Vec3 a,Vec3 b,Vec3 normal,double seconds,double mu,
                               const LambertOptions& options,const Checkpoint& poll) {
    const double r=norm(a),R=norm(b),c=norm(sub(a,b)),s=.5*(r+R+c);
    if (!(seconds>0. && mu>0. && std::isfinite(seconds+mu+s) && c>0. &&
          options.minimum_radius_m>=0. && (options.prograde || options.retrograde)) ||
        (options.max_revs && *options.max_revs<options.min_revs))
        throw std::invalid_argument("Invalid Lambert input");
    const auto u=unit(a),v=unit(b),reference=unit(normal);
    auto h=cross(u,v);
    if (norm(h)<1.e-13) {
        if (dot(u,v)>0.) throw std::invalid_argument("Collinear Lambert endpoints");
        // At 180 degrees the endpoints alone do not define a plane.
        h=sub(reference,mul(u,dot(reference,u)));
        if (norm(h)<1.e-13) throw std::invalid_argument("Undefined Lambert plane");
    }
    h=unit(h);
    const double scale=std::sqrt(2.*mu/s)/s,T=seconds*scale;
    if (!(T>0. && T/pi<9007199254740991.)) throw std::invalid_argument("Unrepresentable Lambert time");
    // T_M >= M*pi. The actual minimum can be higher and is checked below.
    // A full revolution reaches at least max(r,R) and clears the primary.
    const auto min_axis=.5*std::max(s,std::max(r,R)+options.minimum_radius_m);
    const auto periods=seconds/(2.*pi)*std::sqrt(mu/min_axis)/min_axis;
    const auto upper=static_cast<std::size_t>(std::floor(std::min(T/pi,periods*(1.+1.e-14))));
    const auto last=std::min(upper,options.max_revs.value_or(upper));
    std::vector<Arc> result;
    if (std::min(r,R)<options.minimum_radius_m || options.min_revs>last) return result;
    const double rho=std::clamp((r-R)/c,-1.,1.);
    // The vector identities remain well conditioned near opposition and
    // for a small transverse separation between nearly radial endpoints.
    const double sigma=std::sqrt(r*R)*norm(sub(u,v))/c;
    const double lambda=std::sqrt(r*R)*norm(add(u,v))/(2.*s);
    const double gamma=std::sqrt(.5*mu*s);
    for (bool forward:{true,false}) {
        if (!(forward?options.prograde:options.retrograde)) continue;
        const bool long_way=(dot(h,reference)>=0.)!=forward;
        const auto axis=long_way ? mul(h,-1.) : h;
        const TimeOfFlight tof{long_way?-lambda:lambda,c/s};
        for (std::size_t m=options.min_revs;m<=last;++m) {
            if (poll && m%32==0) poll();
            auto emit=[&](double x,Root root) {
                const double residual=(tof(x,m)-T)/scale;
                if (!(std::abs(residual)<=std::max(1.e-7,1.e-10*seconds))) return;
                const double y=tof.y(x),minus=tof.radial(x,y),plus=tof.radial(-x,y);
                const double transverse=gamma*sigma*tof.eta(-x,y);
                Arc arc;
                arc.leave=add(mul(u,gamma*(minus-rho*plus)/r),mul(cross(axis,u),transverse/r));
                arc.arrive=add(mul(v,-gamma*(minus+rho*plus)/R),mul(cross(axis,v),transverse/R));
                arc.branch={m,forward,long_way,root};
                arc.branch.axis=axis;
                arc.branch.sweep_rad=angle(u,v,axis)+2.*pi*m;
                arc.residual_s=residual;
                const auto momentum=cross(a,arc.leave);
                const auto ecc=sub(mul(cross(arc.leave,momentum),1./mu),u);
                arc.periapsis_m=dot(momentum,momentum)/(mu*(1.+norm(ecc)));
                // For an open segment its osculating periapsis may be behind
                // the departure or beyond the actual end of the flown arc.
                const bool passes=m || norm(ecc)<1.e-12 || angle(u,ecc,axis)<=angle(u,v,axis)+1.e-12;
                arc.minimum_radius_m=passes ? arc.periapsis_m : std::min(r,R);
                if (arc.minimum_radius_m>=options.minimum_radius_m &&
                    std::isfinite(norm(arc.leave)+norm(arc.arrive)+arc.periapsis_m))
                    result.push_back(arc);
            };
            if (m==0) {
                double high=1.;
                while (tof(high,0)>T && high<1.e100) high*=2.;
                emit(tof.root(high>1.?high*.5:-1.,high,T,0,false),Root::Single);
                continue;
            }
            const auto x=tof.minimum(m);
            const auto least=tof(x,m);
            if (T<least-2.e-13*least) break;
            if (std::abs(T-least)<=2.e-13*least) emit(x,Root::Tangent);
            else {
                if (options.both_roots) emit(tof.root(-1.,x,T,m,false),Root::Left);
                emit(tof.root(x,1.,T,m,true),Root::Right);
            }
        }
    }
    return result;
}

Arc lambert(Vec3 a,Vec3 b,Vec3 normal,double seconds,double mu) {
    LambertOptions opts;
    opts.max_revs=0;
    auto solutions=solve_lambert(a,b,normal,seconds,mu,opts);
    if (solutions.empty()) throw std::invalid_argument("Lambert did not converge");
    return solutions.front();
}
} // namespace orbit_planner
