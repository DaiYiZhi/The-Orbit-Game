#pragma once
#include "burn_fit.h"
#include "plan.h"

// Project the least-aligned coordinate axis into each tangent plane. The
// basis depends only on the reference burns, never on a solver perturbation.
namespace {
bool curve_endpoints(Vec axis,const double* controls,size_t burn,double* out,double* jac) noexcept {
    if (std::abs(dot(axis,axis)-1.)>1.e-12 || !normalize(axis)) return false;
    size_t least=0;
    for (size_t j=1;j<3;++j)
        if (std::abs(axis[j])<std::abs(axis[least])) least=j;
    Vec u=times(axis,-axis[least]);
    u[least]+=1.;
    if (!normalize(u)) return false;
    const Vec v=cross(axis,u);
    const size_t column=1+2*burn;
    const double* centre=controls+column;
    const double* bend=centre+4;
    const Vec middle=plus(axis,plus(times(u,centre[0]),times(v,centre[1])));
    const Vec sweep=plus(times(u,bend[0]),times(v,bend[1]));
    for (size_t side=0;side<2;++side) {
        const double sign=side ? 1. : -1.;
        const Vec q=plus(middle,times(sweep,sign));
        const double length=std::hypot(q[0],q[1],q[2]);
        if (!std::isfinite(length) || length<=1.e-14) return false;
        const Vec n=times(q,1./length);
        std::copy(n.begin(),n.end(),out+3*side);
        if (!jac) continue;
        // d(q/|q|) = (I - n n^T) dq / |q|. A bend changes the
        // same tangent-plane coordinates with opposite signs at each end.
        for (size_t j=0;j<2;++j) {
            const Vec& basis=j ? v : u;
            const Vec dn=times(plus(basis,times(n,-dot(n,basis))),1./length);
            for (size_t k=0;k<3;++k) {
                double* row=jac+(3*side+k)*9;
                row[column+j]=dn[k];
                row[column+4+j]=sign*dn[k];
            }
        }
    }
    return true;
}

int curve_schedule(const double* base,size_t base_count,const double* controls,
        size_t width,double* rows,double* arcs) noexcept {
    if (!base || base_count!=10 || !controls || width!=9) return 1;
    for (size_t j=0;j<base_count;++j) if (!std::isfinite(base[j])) return 1;
    for (size_t j=0;j<width;++j)
        if (!std::isfinite(controls[j]) || (j && std::abs(controls[j])>.5)) return 1;

    // One split variable preserves total thrust time. The first ignition
    // and last cutoff stay anchored to the original two-burn plan.
    const double start=base[0],end=base[1],total=base[2];
    const double first=base[3]+controls[0]*total,second=total-first;
    if (!(start>=0. && end>start && total<=end-start && first>0. && second>0.)) return 1;
    double late=end-second;
    if (late+second>end) late=std::nextafter(late,-INFINITY);
    if (!(start+first>start && start+first<=late && late+second>late && late+second<=end)) return 1;

    rows[0]=start; rows[1]=first;
    rows[8]=late; rows[9]=second;
    for (size_t i=0;i<2;++i) {
        const double* axis=base+4+3*i;
        double* jac=arcs ? arcs+i*FC_CURVE_ARC_SIZE+9+2*9 : nullptr;
        if (!curve_endpoints({axis[0],axis[1],axis[2]},controls,i,rows+8*i+2,jac))
            return 1;
    }
    return 0;
}
}

int the_orbit_game_fc_curve_schedule(const double* base,size_t base_count,const double* controls,
        size_t width,double* out,size_t capacity) {
    double rows[16]{};
    if (!out || capacity<16 || curve_schedule(base,base_count,controls,width,rows,nullptr)) return 1;
    std::copy_n(rows,16,out);
    return 0;
}

int the_orbit_game_fc_curve_parameters(const double* base,size_t base_count,const double* controls,
        size_t width,double epoch,double arrival,double mass,double thrust,double isp,
        double* out,size_t capacity) {
    std::array<double,FC_CURVE_PARAMETERS> params{epoch,arrival,mass,thrust};
    if (!out || capacity<params.size() || !(epoch>=0. && arrival>epoch && mass>0. && thrust>0. && isp>0.)
            || !std::isfinite(arrival) || !std::isfinite(mass) || !std::isfinite(thrust)
            || !std::isfinite(isp)) return 1;
    double rows[16]{};
    if (curve_schedule(base,base_count,controls,width,rows,params.data()+4)) return 1;
    const double flow=thrust/(Plan::g0*isp);
    if (!(flow>0. && flow*base[2]<mass)) return 1;
    double previous=epoch;
    for (size_t i=0;i<2;++i) {
        const double* row=rows+8*i;
        double* arc=params.data()+4+i*FC_CURVE_ARC_SIZE;
        arc[0]=isp;
        arc[1]=row[0];
        arc[2]=row[0]+row[1];
        // All four switches must remain distinguishable in absolute time.
        const double start=epoch+arc[1],end=epoch+arc[2];
        if ((arc[1]>0. && start<=previous) || !(start<end && end<=arrival)) return 1;
        previous=end;
        std::copy_n(row+2,6,arc+3);
        // The first cutoff and second ignition move together. The outer
        // endpoints are fixed, even when the last ignition rounds down.
        arc[9+(1-i)*9]=base[2];
    }
    std::copy(params.begin(),params.end(),out);
    return 0;
}
