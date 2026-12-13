#include "flight_core.h"
#include "plan.h"

#include <algorithm>
#include <array>
#include <cmath>

namespace {
using Quaternion = std::array<double,4>;
using Basis = std::array<Vec,3>;  // Columns of the body-to-inertial rotation.

bool finite_row(const double* values,size_t count) noexcept {
    for (size_t i=0;i<count;++i) if (!std::isfinite(values[i])) return false;
    return true;
}

Basis axes(const double* q) noexcept {
    const auto x=q[0], y=q[1], z=q[2], w=q[3];
    return {{{1-2*(y*y+z*z), 2*(x*y+z*w), 2*(x*z-y*w)},
             {2*(x*y-z*w), 1-2*(x*x+z*z), 2*(y*z+x*w)},
             {2*(x*z+y*w), 2*(y*z-x*w), 1-2*(x*x+y*y)}}};
}

Vec rotate(const Basis& basis,const double* v) noexcept {
    return plus(plus(times(basis[0],v[0]),times(basis[1],v[1])),times(basis[2],v[2]));
}

// The owner schedules a constant-rate shortest slew. Do not advance the
// attitude here: the enclosing Jolt transaction can still be rolled back.
bool arm_at(const double* port,double seconds,double* position) noexcept {
    const double* q=port+4;
    const double* omega=port+12;
    const double remaining=port[15], rate=port[16];
    if (!(rate>0) || remaining<0) return false;
    Quaternion temp;
    if (remaining<=seconds*rate) {
        q=port+8;
    } else if (seconds>0) {
        const double n=std::hypot(omega[0],omega[1],omega[2]);
        if (!std::isfinite(n) || n<1e-15) return false;
        const double half=0.5*(seconds*rate);
        const double sine=std::sin(half), c=std::cos(half);
        const double i=omega[0]/n*sine, j=omega[1]/n*sine, k=omega[2]/n*sine;
        const double x=q[0], y=q[1], z=q[2], w=q[3];
        temp={w*i+x*c+y*k-z*j, w*j-x*k+y*c+z*i, w*k+x*j-y*i+z*c, w*c-x*i-y*j-z*k};
        const double length=std::sqrt(temp[0]*temp[0]+temp[1]*temp[1]+temp[2]*temp[2]+temp[3]*temp[3]);
        if (!std::isfinite(length) || length<1e-15) return false;
        for (auto& v:temp) v/=length;
        q=temp.data();
    }
    const auto shift=rotate(axes(q),port+1);
    for (size_t k=0;k<3;++k) position[k]+=shift[k];
    return finite_row(position,3);
}
}

int cde2_fc_sweep_rows(const double* before,const double* after,size_t bodies,size_t stride,
        const int32_t* indices,const double* radii,size_t count,const double* ports,size_t port_count,
        double start,double end,double* out,size_t capacity) {
    if (!before || !after || !indices || !radii || !out || !bodies || count>65536 || count>capacity/7 ||
        (stride!=3 && stride!=6) || bodies>SIZE_MAX/stride || port_count>count || (port_count && !ports) ||
        !std::isfinite(start) || !std::isfinite(end) || end<start) return 1;
    constexpr size_t width=17;
    for (size_t i=0;i<port_count;++i) {
        const double* p=ports+i*width;
        if (!finite_row(p,width) || p[0]<0 || p[0]>=count || std::floor(p[0])!=p[0] ||
            (i && p[0]<=ports[(i-1)*width])) return 1;
    }
    // Translate before adding the short lever arms to retain millimetre gaps.
    const size_t anchor=port_count ? size_t(indices[size_t(ports[0])]) : 0;
    if (anchor>=bodies) return 1;
    for (size_t i=0;i<count;++i) {
        const size_t idx=indices[i];
        if (idx>=bodies || !(radii[i]>0) || !std::isfinite(radii[i])) return 1;
        double* row=out+i*7;
        row[0]=radii[i];
        for (size_t j=0;j<3;++j) {
            row[1+j]=before[idx*stride+j]-(port_count ? before[anchor*stride+j] : 0.);
            row[4+j]=after[idx*stride+j]-(port_count ? after[anchor*stride+j] : 0.);
        }
        if (!finite_row(row+1,6)) return 9;
    }
    for (size_t i=0;i<port_count;++i) {
        const double* p=ports+i*width;
        double* row=out+7*size_t(p[0]);
        if (!arm_at(p,start,row+1) || !arm_at(p,end,row+4)) return 9;
    }
    return 0;
}

int cde2_fc_port_state(const double* delta,const double* own,const double* target,
                       double speed,double* out,size_t capacity) {
    if (!delta || !own || !target || !out || capacity<14 || !std::isfinite(speed) || !(speed>0) ||
        !finite_row(own,10) || !finite_row(target,10) || !finite_row(delta,6)) return 1;
    const auto a=axes(own+3), b=axes(target+3);
    const Vec pa=rotate(a,own), pb=rotate(b,target);
    const Vec va=cross(rotate(a,own+7),pa), vb=cross(rotate(b,target+7),pb);
    Vec p{},v{};
    for (size_t i=0;i<3;++i) {
        p[i]=delta[i]+pa[i]-pb[i];
        v[i]=delta[3+i]+va[i]-vb[i];
    }
    double values[14];
    for (size_t i=0;i<3;++i) {
        values[i]=dot(b[i],p);
        values[3+i]=dot(b[i],v);
        values[8+i]=b[2][i];
    }
    constexpr double degrees=180./3.14159265358979323846;
    values[6]=degrees*std::acos(std::clamp(-dot(b[2],a[2]),-1.,1.));
    values[7]=degrees*std::atan2(dot(b[0],a[1]),dot(b[1],a[1]));
    const double span=std::max(.1,-values[2]/speed);
    for (size_t j=0;j<2;++j) values[11+j]=1000.*(-values[j]/span-values[3+j]);
    values[13]=1000.*(speed-values[5]);
    if (!finite_row(values,14)) return 9;
    std::copy_n(values,14,out);
    return 0;
}
