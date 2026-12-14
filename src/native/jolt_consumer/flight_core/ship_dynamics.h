#pragma once
#include "flight_core.h"
#include "plan.h"

// The stage table belongs to an immutable, validated type in the caller.
// Operations below have no shared state, allocations or integration side effects.
namespace ship {
inline bool valid(const FCShipMass* m) noexcept {
    return m && m->stages && m->count && m->count<=SIZE_MAX/sizeof(FCShipStage)
        && m->dry>0 && std::isfinite(m->dry);
}

inline bool finite(const double* values,size_t n) noexcept {
    for (size_t i=0;i<n;++i) if (!std::isfinite(values[i])) return false;
    return true;
}

inline bool center(const FCShipMass& m,double fuel,double* out,double* inertia=nullptr) noexcept {
    if (!(fuel>=0.) || !std::isfinite(fuel) || fuel>m.stages[m.count-1].limit) return false;
    const auto* stage=std::lower_bound(m.stages,m.stages+m.count,fuel,
        [](const FCShipStage& stage,double value) { return stage.limit<value; });
    if (stage==m.stages+m.count) return false;
    const auto& s=*stage;
    const double load=fuel-s.base;
    if (load<0 || !std::isfinite(m.dry+fuel)) return false;
    const double ratio=load/(m.dry+s.base+load);
    Vec d;
    for (size_t j=0;j<3;++j) {
        d[j]=s.tank[j]-s.center[j];
        out[j]=s.center[j]+ratio*d[j];
    }
    if (inertia) {
        const auto [x,y,z]=d;
        const double parallel[]={y*y+z*z,x*x+z*z,x*x+y*y,-x*y,-x*z,-y*z};
        const double reduced=(m.dry+s.base)*ratio;
        for (size_t j=0;j<6;++j)
            inertia[j]=s.inertia[j]+reduced*parallel[j]+(j<3 ? load*s.specific[j] : 0.);
        if (!finite(inertia,6)) return false;
    }
    return finite(out,3);
}

inline bool sample_arc(const FCShipArc& a,double t,double* q,double* omega) noexcept {
    if (!std::isfinite(t) || !(a.end>=a.start)) return false;
    const double dt=std::clamp(t,a.start,a.end)-a.start;
    const double half=.5*(dt*(a.speed+.5*a.acceleration*dt));
    const double n=std::hypot(a.axis[0],a.axis[1],a.axis[2]);
    if (!(n>0.) || !std::isfinite(n)) return false;
    const double sine=std::sin(half), c=std::cos(half);
    const double i=a.axis[0]/n*sine, j=a.axis[1]/n*sine, k=a.axis[2]/n*sine;
    const auto& [x,y,z,w]=a.q;
    q[0]=w*i+x*c+y*k-z*j;
    q[1]=w*j-x*k+y*c+z*i;
    q[2]=w*k+x*j-y*i+z*c;
    q[3]=w*c-x*i-y*j-z*k;
    const double length=std::sqrt(q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3]);
    if (!(length>1e-15) || !std::isfinite(length)) return false;
    for (size_t d=0;d<4;++d) q[d]/=length;
    if (omega) {
        const double speed=t>=a.start && t<a.end ? a.speed+a.acceleration*dt : 0.;
        for (size_t d=0;d<3;++d) omega[d]=a.axis[d]*speed;
        if (!finite(omega,3)) return false;
    }
    return true;
}
} // namespace ship
