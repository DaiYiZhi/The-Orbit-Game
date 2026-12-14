#pragma once
#include "plan.h"

#include <limits>

// Elliptic, one-revolution Lambert geometry, independent of the maneuver
// ledger and integrator. See Izzo, Revisiting Lambert's Problem (2015),
// for the dimensionless x parameter and radial/transverse reconstruction.
namespace the_orbit_game_lambert {
struct Arc {
    Vec departure{}, arrival{};
    bool valid=false;
};

struct OneTurn {
    double lambda, chord_ratio;
    static constexpr double pi=3.14159265358979323846;

    double y(double x) const noexcept {
        return std::sqrt(chord_ratio + (lambda*x)*(lambda*x));
    }

    // T = flight seconds * sqrt(2 mu / s^3). Both open endpoints are
    // singular. atan2 keeps the angle on the correct side of pi/2.
    double time(double x) const noexcept {
        const double u=(1.-x)*(1.+x), v=std::sqrt(u), b=y(x);
        const double psi=std::atan2((b-lambda*x)*v,x*b+lambda*u);
        return ((psi+pi)/v - x + lambda*b)/u;
    }

    // dT/dx has the sign of this numerator. For M=1 there is one
    // minimum at positive x. Bisect its derivative rather than subtracting
    // neighboring flight times, which loses precision near a double root.
    double minimum() const noexcept {
        double lo=0., hi=1.;
        for (int i=0;i<52;++i) {
            const double x=(lo+hi)*.5;
            const double slope=3.*x*time(x)-2.+2.*lambda*lambda*lambda*x/y(x);
            if (slope<0.) lo=x;
            else hi=x;
        }
        return (lo+hi)*.5;
    }

    double root(double turn, double target, bool ascending) const noexcept {
        double lo=ascending ? turn : -1., hi=ascending ? 1. : turn;
        for (int i=0;i<64;++i) {
            const double x=(lo+hi)*.5;
            if (x==lo || x==hi) break;
            const double value=time(x);
            if (value==target) return x;
            if ((value<target)==ascending) lo=x;
            else hi=x;
        }
        // Select the closer representable interior point, never +/-1.
        if (hi==1.) return lo;
        if (lo==-1.) return hi;
        return std::abs(time(lo)-target)<std::abs(time(hi)-target) ? lo : hi;
    }
};

// Result slots are ordered by increasing unwrapped eccentric anomaly change.
// A negative count indicates an invalid numerical evaluation.
inline int one_revolution(Vec r, Vec end, Vec normal, double seconds, double mu,
                          std::array<Arc,2>& arcs) noexcept {
    const auto length=[](Vec v) { return std::hypot(v[0],v[1],v[2]); };
    const double r1=length(r), r2=length(end);
    if (!std::isfinite(r1) || !std::isfinite(r2) || !std::isfinite(seconds)) return -1;
    if (!(r1>0 && r2>0 && seconds>0) || !normalize(normal)) return 0;
    const Vec first=times(r,1./r1), last=times(end,1./r2);
    if (std::abs(dot(first,last))>=1.-1.e-12) return 0;
    Vec pole=cross(first,last);
    if (!normalize(pole)) return 0;
    const double sign=dot(pole,normal)<0. ? -1. : 1.;
    pole=times(pole,sign);
    const double chord=length(plus(end,times(r,-1.)));
    const double s=(r1+r2+chord)*.5;
    const double scale=std::sqrt(2.*(mu/s))/s;
    const double target=seconds*scale;
    if (!std::isfinite(target) || !(scale>0. && chord>0.)) return -1;
    // a >= s/2, so a complete revolution alone needs at least pi units.
    if (target<OneTurn::pi) return 0;
    // Equivalent to sqrt(1-c/s) without cancellation near antipodal ends.
    const double product=std::sqrt(r1)*std::sqrt(r2);
    const OneTurn orbit{sign*product*length(plus(first,last))/(2.*s),chord/s};
    const double turn=orbit.minimum(), minimum=orbit.time(turn);
    if (!std::isfinite(minimum)) return -1;
    const double tol=64.*std::numeric_limits<double>::epsilon()*std::max(minimum,scale);
    if (target<minimum-tol) return 0;
    const int count=target<=minimum+tol ? 1 : 2;
    const double rho=(r1-r2)/chord;
    const double sigma=product*length(plus(first,times(last,-1.)))/chord;
    const double gamma=std::sqrt(mu*.5)*std::sqrt(s);
    const Vec t1=cross(pole,first), t2=cross(pole,last);
    for (int i=0;i<count;++i) {
        const double x=count==1 ? turn : orbit.root(turn,target,i==0);
        const double residual=std::abs(orbit.time(x)-target);
        if (!(residual<=std::max(tol,1.e-12*target))) continue;
        const double y=orbit.y(x), ly=orbit.lambda*y;
        const double radial1=(ly-x)-rho*(ly+x), radial2=-(ly-x)-rho*(ly+x);
        const double transverse=sigma*(y+orbit.lambda*x);
        auto& a=arcs[i];
        a.departure=times(plus(times(first,radial1),times(t1,transverse)),gamma/r1);
        a.arrival=times(plus(times(last,radial2),times(t2,transverse)),gamma/r2);
        a.valid=std::isfinite(length(a.departure)) && std::isfinite(length(a.arrival));
    }
    return count;
}
}
