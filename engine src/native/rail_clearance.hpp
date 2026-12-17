#pragma once
#include "kernel.hpp"
#include "rail_workers.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include "rail.h"
#include "trajectory.h"

namespace orbit::detail {
// A twice-differentiable curve stays within max|a| * h²/8 of its
// chord. Each work item covers all participants at one accepted step.
// Only a unanimous separation proof can bypass the full Jolt sweep.
inline bool certified_clear(const RailData& rail,const std::vector<TrajectoryStep>& steps,
                            const std::vector<BodySpec>& bodies,const std::vector<bool>& included,
                            RailWorkers* workers) {
    using Vec=Vec3;
    const auto fixed=rail.bodies.size();
    const auto count=bodies.size()-fixed;
    const auto finite_row=[](const double* row,size_t n){
        return std::all_of(row,row+n,[](double x){return std::isfinite(x);});
    };
    const auto length=[](const Vec& a){return std::hypot(a[0],a[1],a[2]);};
    const auto dot=[](Vec a,Vec b){return a[0]*b[0]+a[1]*b[1]+a[2]*b[2];};
    std::vector<double> radii(bodies.size());
    for (size_t i=0;i<bodies.size();++i) {
        if (!included.empty() && !included[i]) continue;
        const auto& body=bodies[i];
        if (body.radius_m==0.) continue;
        double arm=length(body.shape_center_m);
        // The COM for every load lies between the base COM and load position.
        for (const auto& stage:body.mass_stages) {
            for (const auto& center:{stage.center_m,stage.load_position_m}) {
                Vec v{};
                for (int k=0;k<3;++k) v[k]=body.shape_center_m[k]-center[k];
                arm=std::max(arm,length(v));
            }
        }
        radii[i]=(body.radius_m+arm)*1.00001;
    }
    struct Chord {
        size_t slot;
        Vec first,last;
        double radius,acceleration,low,high;
        double low_y,high_y,low_z,high_z;
    };
    const double begin=steps.front().begin;
    const double duration=steps.back().end-begin;
    const double divisions=std::ceil(duration);
    if (!(divisions>=1. && divisions<=1'000'000.)) return false;
    const auto evaluate=[&](unsigned rank,unsigned lanes) {
        std::vector<Chord> spans;
        spans.reserve(bodies.size());
        std::vector<double> acceleration(count),padding(count);
        for (size_t index=rank;index<steps.size();index+=lanes) {
            const auto& step=steps[index];
            if (step.rows.size()!=count || !(step.end>step.begin && step.dt>0.)) return false;
            const double u=(step.end-step.begin)/step.dt;
            for (size_t i=0;i<count;++i) {
                if (radii[fixed+i]==0.) continue;
                const auto& d=step.rows[i];
                Vec acc{},jump{};
                double magnitude=1.;
                for (int k=0;k<3;++k) {
                    // Include any jump between the dense polynomial and its
                    // separately stored, compensated endpoint.
                    double sum=0.,a=0.;
                    for (int j=6;j>=0;--j) {
                        const double b=d[15+3*j+k];
                        a=a*u+std::abs(b);
                        sum=sum*u+b/((j+2.)*(j+3.));
                    }
                    acc[k]=std::abs(d[6+k])+a*u;
                    const double x=d[k]+(((sum*u+d[6+k]/2.)*step.dt*u+d[3+k])*step.dt*u-d[9+k]);
                    jump[k]=std::abs(d[9+k])+std::abs(x-d[36+k]);
                    magnitude+=std::abs(d[k])+std::abs(d[36+k])+std::abs(d[3+k])*step.dt+
                               acc[k]*step.dt*step.dt;
                }
                acceleration[i]=length(acc);
                padding[i]=2.*length(jump)+1.e-11*magnitude+1.;
                if (!std::isfinite(acceleration[i]+padding[i])) return false;
            }
            for (double t=step.begin;t<step.end;) {
                the_orbit_game_rail::Interval interval;
                if (!rail.source->interval(t,interval)) return false;
                const auto knot=rail.start+interval.left*rail.dt;
                const auto end=std::min(step.end,knot+interval.h);
                if (!(end>t)) return false;
                const double factor=(end-t)*(end-t)/8.;
                spans.clear();
                auto append=[&](size_t i,Vec first,Vec last,double extra,double acc) {
                    const double radius=radii[i]+extra;
                    const double width=radius+factor*acc;
                    const auto low=std::min(first[0],last[0])-width;
                    const auto high=std::max(first[0],last[0])+width;
                    if (!std::isfinite(low) || !std::isfinite(high) ||
                        !finite_row(first.data(),3) || !finite_row(last.data(),3)) return false;
                    spans.push_back({i,first,last,radius,acc,low,high,
                        std::min(first[1],last[1])-width,std::max(first[1],last[1])+width,
                        std::min(first[2],last[2])-width,std::max(first[2],last[2])+width});
                    return true;
                };
                for (size_t i=0;i<count;++i) {
                    if (radii[fixed+i]==0.) continue;
                    Row a{},b{};
                    step.sample(i,t,a.data());
                    step.sample(i,end,b.data());
                    if (!append(fixed+i,{a[0],a[1],a[2]},{b[0],b[1],b[2]},padding[i],acceleration[i])) return false;
                }
                // Evaluate each prescribed surface once per interval for the fleet.
                for (size_t i=0;i<fixed;++i) {
                    if (radii[i]==0.) continue;
                    Row a{},b{};
                    auto q=interval;
                    q.u=0.;
                    if (!rail.source->selected(q,i,a.data())) return false;
                    q.u=1.;
                    if (!rail.source->selected(q,i,b.data())) return false;
                    Vec first{},last{},curvature{};
                    double magnitude=1.;
                    for (int k=0;k<3;++k) {
                        double c[4],v;
                        const double h=interval.h;
                        the_orbit_game_rail::coefficients(a[k],b[k],a[k+3],b[k+3],h,c);
                        curvature[k]=(2.*std::abs(c[2])+6.*std::abs(c[3]))*rail.metres/(h*h);
                        the_orbit_game_rail::component(c,interval.u,h,first[k],v);
                        the_orbit_game_rail::component(c,(end-knot)/h,h,last[k],v);
                        first[k]*=rail.metres;
                        last[k]*=rail.metres;
                        for (double value:c) magnitude+=std::abs(value)*rail.metres;
                    }
                    if (!append(i,first,last,1.e-11*magnitude,length(curvature))) return false;
                }
                // Sweep expanded intervals. Rail surfaces share one kinematic
                // owner and never collide with one another.
                std::sort(spans.begin(),spans.end(),[](const Chord& a,const Chord& b){return a.low<b.low;});
                for (size_t i=0;i<spans.size();++i) {
                    const auto& a=spans[i];
                    for (size_t j=i+1;j<spans.size() && spans[j].low<=a.high;++j) {
                        const auto& b=spans[j];
                        if (a.slot<fixed && b.slot<fixed) continue;
                        if (b.low_y>a.high_y || a.low_y>b.high_y || b.low_z>a.high_z || a.low_z>b.high_z) continue;
                        Vec p{},delta{};
                        for (int k=0;k<3;++k) {
                            p[k]=a.first[k]-b.first[k];
                            delta[k]=a.last[k]-b.last[k]-p[k];
                        }
                        const double sq=dot(delta,delta);
                        if (!std::isfinite(sq)) return false;
                        const double f=sq>0. ? std::clamp(-dot(p,delta)/sq,0.,1.) : 0.;
                        for (int k=0;k<3;++k) p[k]+=f*delta[k];
                        const double radius=a.radius+b.radius;
                        const double width=radius+factor*(a.acceleration+b.acceleration);
                        const double squared=dot(p,p);
                        if (squared>width*width) continue;
                        if (a.slot<fixed || b.slot<fixed) return false;
                        // Nearby co-orbiting ships share the same polynomial time
                        // basis. Bound their relative curvature before falling back.
                        const auto& x=step.rows[a.slot-fixed];
                        const auto& y=step.rows[b.slot-fixed];
                        Vec relative{};
                        for (int k=0;k<3;++k) {
                            double v=0.;
                            for (int l=6;l>=0;--l)
                                v=v*u+std::abs(x[15+3*l+k]-y[15+3*l+k]);
                            relative[k]=std::abs(x[6+k]-y[6+k])+v*u;
                        }
                        const double bound=length(relative);
                        const double reach=radius+factor*bound;
                        if (squared>reach*reach) continue;
                        // The coarse chord is ambiguous. Subdivide this pair at
                        // actual Jolt grid knots, never at a new sample that could
                        // change the sweep being certified. Only prove separation.
                        // A remaining candidate goes through the unmodified Jolt
                        // path with all participants and the original time grid.
                        auto between=[](const Vec& a,const Vec& b) {
                            return Vec{a[0]-b[0],a[1]-b[1],a[2]-b[2]};
                        };
                        auto clear=[&](auto&& self,double lo,double hi,Vec left,Vec right,int depth)->bool {
                            const auto delta=between(right,left);
                            const auto d2=dot(delta,delta);
                            if (!std::isfinite(d2)) return false;
                            auto closest=left;
                            const double f=d2>0.?std::clamp(-dot(left,delta)/d2,0.,1.):0.;
                            for (int k=0;k<3;++k) closest[k]+=f*delta[k];
                            const auto limit=radius+(hi-lo)*(hi-lo)*bound/8.;
                            if (dot(closest,closest)>limit*limit) return true;
                            if (!depth) return false;
                            const double tick=std::round(((lo-begin)+.5*(hi-lo))*divisions/duration);
                            const double mid=begin+duration*tick/divisions;
                            if (!(lo<mid && mid<hi)) return false;
                            Row x{},y{};
                            step.sample(a.slot-fixed,mid,x.data());
                            step.sample(b.slot-fixed,mid,y.data());
                            Vec r{x[0]-y[0],x[1]-y[1],x[2]-y[2]};
                            return self(self,lo,mid,left,r,depth-1) && self(self,mid,hi,r,right,depth-1);
                        };
                        if (!clear(clear,t,end,between(a.first,b.first),between(a.last,b.last),12)) return false;
                    }
                }
                t=end;
            }
        }
        return true;
    };
    if (!workers || steps.size()<2) return evaluate(0,1);
    std::atomic<bool> clear{true};
    workers->run([&](unsigned rank) noexcept {
        try {
            if (!evaluate(rank,workers->size())) clear.store(false,std::memory_order_relaxed);
        } catch (...) {
            // No broad-phase result means a normal Jolt query, never a miss.
            clear.store(false,std::memory_order_relaxed);
        }
    });
    return clear.load(std::memory_order_relaxed);
}
} // namespace orbit::detail
