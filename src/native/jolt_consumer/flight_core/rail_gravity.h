#pragma once

#if defined(__GNUC__) && (defined(__x86_64__) || defined(__i386__))
#include <immintrin.h>
#endif

namespace {
bool accumulate_gravity(reb_particle& p,double x,double y,double z) noexcept {
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z)) return false;
    p.ax+=x; p.ay+=y; p.az+=z;
    return true;
}

bool scalar_gravity(reb_particle& p,const Rail& rail) noexcept {
    double ax=0,ay=0,az=0;
    for (size_t i=0;i<rail.indices.size();++i) {
        const double* s=rail.states.data()+6*rail.indices[i];
        const double dx=s[0]-p.x,dy=s[1]-p.y,dz=s[2]-p.z;
        const double r2=dx*dx+dy*dy+dz*dz+rail.eps2;
        if (r2<=0) continue;
        const double inv=1./std::sqrt(r2);
        const double factor=rail.mu[i]*inv*inv*inv;
        ax+=dx*factor; ay+=dy*factor; az+=dz*factor;
    }
    return accumulate_gravity(p,ax,ay,az);
}

#if defined(__GNUC__) && (defined(__x86_64__) || defined(__i386__))
// Four independent targets per register. Keep REBOUND's particle layout and
// source addition order. No horizontal sums, approximate reciprocals or FMA.
__attribute__((target("avx2")))
bool gravity_blocks(reb_particle* p,size_t count,const Rail& rail) noexcept {
    const auto zero=_mm256_setzero_pd(), one=_mm256_set1_pd(1.);
    const auto eps=_mm256_set1_pd(rail.eps2);
    for (size_t j=0;j<count;j+=4,p+=4) {
        const auto x=_mm256_set_pd(p[3].x,p[2].x,p[1].x,p[0].x);
        const auto y=_mm256_set_pd(p[3].y,p[2].y,p[1].y,p[0].y);
        const auto z=_mm256_set_pd(p[3].z,p[2].z,p[1].z,p[0].z);
        auto ax=zero,ay=zero,az=zero;
        for (size_t i=0;i<rail.indices.size();++i) {
            const double* s=rail.states.data()+6*rail.indices[i];
            const auto dx=_mm256_sub_pd(_mm256_set1_pd(s[0]),x);
            const auto dy=_mm256_sub_pd(_mm256_set1_pd(s[1]),y);
            const auto dz=_mm256_sub_pd(_mm256_set1_pd(s[2]),z);
            const auto xy=_mm256_add_pd(_mm256_mul_pd(dx,dx),_mm256_mul_pd(dy,dy));
            const auto r2=_mm256_add_pd(_mm256_add_pd(xy,_mm256_mul_pd(dz,dz)),eps);
            const auto skip=_mm256_cmp_pd(r2,zero,_CMP_LE_OQ);
            const auto inv=_mm256_div_pd(one,_mm256_sqrt_pd(_mm256_blendv_pd(r2,one,skip)));
            const auto mu=_mm256_andnot_pd(skip,_mm256_set1_pd(rail.mu[i]));
            const auto factor=_mm256_mul_pd(_mm256_mul_pd(_mm256_mul_pd(mu,inv),inv),inv);
            ax=_mm256_add_pd(ax,_mm256_mul_pd(dx,factor));
            ay=_mm256_add_pd(ay,_mm256_mul_pd(dy,factor));
            az=_mm256_add_pd(az,_mm256_mul_pd(dz,factor));
        }
        alignas(32) double gx[4],gy[4],gz[4];
        _mm256_store_pd(gx,ax); _mm256_store_pd(gy,ay); _mm256_store_pd(gz,az);
        for (int k=0;k<4;++k)
            if (!accumulate_gravity(p[k],gx[k],gy[k],gz[k])) return false;
    }
    return true;
}
#endif

bool rail_gravity(reb_particle* particles,unsigned first,unsigned stop,const Rail& rail) noexcept {
#if defined(__GNUC__) && (defined(__x86_64__) || defined(__i386__))
    if (stop-first>=4 && __builtin_cpu_supports("avx2")) {
        const size_t count=(stop-first)/4*4;
        if (!gravity_blocks(particles+first,count,rail)) return false;
        first+=count;
    }
#endif
    for (;first<stop;++first)
        if (!scalar_gravity(particles[first],rail)) return false;
    return true;
}
}
