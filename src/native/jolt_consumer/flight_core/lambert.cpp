#include "flight_core.h"
#include "plan.h"

namespace {
double norm(Vec a) noexcept { return std::hypot(a[0],a[1],a[2]); }
Vec minus(Vec a,Vec b) noexcept { return plus(a,times(b,-1)); }

// Universal-variable, zero-revolution transfer in the primary's inertial axes.
// 1 denotes a singular or unavailable solution, 2 denotes convergence failure.
int solve(Vec r,Vec target,Vec normal,double dt,double mu,Vec& departure,Vec& arrival) noexcept {
    const double r1=norm(r), r2=norm(target);
    if (!(r1>0 && r2>0 && dt>0 && mu>0 && norm(normal)>0)) return 1;
    const double cosine=dot(r,target)/(r1*r2);
    if (std::abs(cosine)>=1.-1.e-12) return 1;
    const double a=std::copysign(std::sqrt(r1*r2*(1+cosine)),dot(cross(r,target),normal));
    double y=0;
    auto evaluate=[&](double z) {
        const double w=std::sqrt(std::abs(z));
        double c2,c3;
        if (std::abs(z)<1.e-5) { c2=.5-z/24+z*z/720; c3=1./6-z/120+z*z/5040; }
        else if (z<0) { c2=(1-std::cosh(w))/z; c3=(std::sinh(w)-w)/(w*z); }
        else { double s=std::sin(w/2); c2=2*s*s/z; c3=(w-std::sin(w))/(w*z); }
        y=r1+r2+a*(z*c3-1)/std::sqrt(c2);
        if (y<=0) return 0.;
        return (std::pow(y/c2,1.5)*c3+a*std::sqrt(y))/std::sqrt(mu);
    };
    constexpr double pi=3.14159265358979323846;
    double low=-4, high=4*pi*pi, t=0;
    while (evaluate(low)>dt) {
        low*=2;
        if (low < -16384) return 1;
    }
    for (unsigned j=0;j<64;++j) {
        double mid=(low+high)/2;
        t=evaluate(mid);
        if (std::abs(t-dt)<1.e-10) break;
        if (t<dt) low=mid;
        else high=mid;
    }
    if (!(y>0 && std::abs(t-dt)<=1.e-5)) return 2;
    double g=a*std::sqrt(y/mu);
    departure=times(minus(target,times(r,1-y/r1)),1/g);
    arrival=times(minus(times(target,1-y/r2),r),1/g);
    return std::isfinite(norm(departure)) && std::isfinite(norm(arrival)) ? 0 : 2;
}
Vec read3(const double* row) noexcept { return {row[0],row[1],row[2]}; }
int estimate(const double* row,double mu,double radius,double clearance,const double* terminal,double* out) noexcept {
    const Vec r=read3(row), v=read3(row+3), target=read3(row+6), speed=read3(row+9);
    const auto normal=cross(r,v);
    Vec radial=target;
    if (!normalize(radial)) return 1;
    Vec offset=times(radial,radius+clearance), a{}, b{};
    if (!terminal) for (int i=0;i<3;++i) {
        if (int code=solve(r,plus(target,offset),normal,row[12],mu,a,b)) return code;
        Vec rel=minus(b,speed);
        if (norm(rel)<1.e-8) break;
        normalize(rel);
        Vec axis=clearance>0 ? minus(radial,times(rel,dot(radial,rel))) : times(rel,-1);
        if (norm(axis)<1.e-8) axis=cross(target,speed);
        if (!normalize(axis)) return 1;
        offset=times(axis,radius+clearance);
    }
    if (int code=solve(r,plus(target,offset),normal,row[12],mu,a,b)) return code;
    const auto rel=minus(b,speed);
    const auto first=minus(a,v), second=terminal ? minus(read3(terminal),rel) : Vec{};
    std::copy(first.begin(),first.end(),out);
    std::copy(second.begin(),second.end(),out+3);
    std::copy(offset.begin(),offset.end(),out+6);
    out[9]=norm(rel);
    return 0;
}
}

int cde2_fc_lambert_row(const double* states,size_t count,double mu,double radius,double clearance,
                         const double* terminal,double* output,size_t capacity,int32_t* status) {
    if (count>21 || !states || !output || !status || capacity<10*count ||
        !std::isfinite(mu) || !std::isfinite(radius) || !std::isfinite(clearance)) return 1;
    if (terminal) for (size_t j=0;j<3;++j) if (!std::isfinite(terminal[j])) return 1;
    for (size_t i=0;i<count;++i)
        status[i]=estimate(states+13*i,mu,radius,clearance,terminal,output+10*i);
    return 0;
}
