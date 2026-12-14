#include "flight_core.h"
#include "ship_dynamics.h"
#include "../encounter_sweep.h"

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

// A revision's opening impulse belongs only to the right side. The old
// plan remains pinned in the caller through staging, Jolt and any rollback.
double balance(const FCShipMount& item,double t,bool left) noexcept {
    if (!item.plan) return item.fuel;
    const bool pending=item.pending && (t>item.replacement || (!left && t==item.replacement));
    const auto& plan=**static_cast<const PlanHandle*>(pending ? item.pending : item.plan);
    return plan.remaining(t,pending ? item.replacement : item.epoch,left);
}

bool arm(const FCShipMount& item,double epoch,double dt,bool right,double* position) noexcept {
    double offset[3];
    const double fuel=balance(item,epoch+dt,right);
    if (!ship::center(*item.mass,fuel,offset)) return false;
    for (size_t i=0;i<3;++i) offset[i]=item.arm[i]-offset[i];
    const double* q=right ? item.end_q : item.q;
    Quaternion temp;
    if (item.count) {
        const double t=item.elapsed+dt;
        const auto it=std::upper_bound(item.arcs,item.arcs+item.count,t,
            [](double time,const FCShipArc& a) { return time<a.start; });
        q=item.q;
        if (it!=item.arcs) {
            if (!ship::sample_arc(*(it-1),t,temp.data(),nullptr)) return false;
            q=temp.data();
        }
    }
    const Vec shift=rotate(axes(q),offset);
    for (size_t i=0;i<3;++i) position[i]+=shift[i];
    return finite_row(position,3);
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

int the_orbit_game_fc_ship_sweep(const FCShipMount* items,size_t count,double epoch,double start,double end,
                       double* rows,size_t capacity) {
    if (!items || !rows || count>65536 || count>capacity/7 || !(end>=start) ||
        !std::isfinite(epoch+start) || !std::isfinite(epoch+end)) return 1;
    for (size_t i=0;i<count;++i) {
        const auto& item=items[i];
        if (!ship::valid(item.mass) || item.slot>=capacity/7 || (item.pending && !item.plan) ||
            (item.count && !item.arcs) || item.count>SIZE_MAX/sizeof(FCShipArc)) return 1;
        double* row=rows+item.slot*7;
        if (!arm(item,epoch,start,false,row+1) || !arm(item,epoch,end,end>start,row+4)) return 9;
    }
    return 0;
}

int the_orbit_game_fc_ship_edges(const FCShipMount* items,size_t count,double epoch,double start,double end,
                       double* out,size_t capacity,size_t* written) {
    if (!items || !written || (capacity && !out) || count>65536 || !std::isfinite(epoch) || !std::isfinite(start) ||
        !std::isfinite(end) || end<start) return 1;
    size_t size=0;
    auto add=[&](double t) {
        if (start<t && t<end) {
            if (size<capacity) out[size]=t;
            ++size;
        }
    };
    for (size_t i=0;i<count;++i) {
        const auto& item=items[i];
        if (!ship::valid(item.mass) || (item.pending && !item.plan)) return 1;
        // Match Steering.edges, including acceleration ramps, without one
        // NumPy array and Python iteration per ship per control interval.
        if (item.count) {
            if (!item.arcs || !(item.spacing>0.) || !std::isfinite(item.elapsed) ||
                item.count>SIZE_MAX/sizeof(FCShipArc)) return 1;
            for (size_t j=0;j<item.count;++j) {
                const auto& arc=item.arcs[j];
                const double lo=std::max(item.elapsed+(start-epoch),arc.start);
                const double hi=std::min(item.elapsed+(end-epoch),arc.end);
                if (hi<=lo) continue;
                const double speed=std::max(arc.speed,arc.speed+(arc.end-arc.start)*arc.acceleration);
                const double n=std::ceil((hi-lo)*speed/item.spacing);
                if (!std::isfinite(n) || n>double(INT32_MAX)) return 9;
                const auto pieces=std::max(1,static_cast<int>(n));
                const double step=(hi-lo)/pieces;
                add(epoch+(lo-item.elapsed));
                for (int k=1;k<pieces;++k) add(epoch+(lo+step*k-item.elapsed));
                add(epoch+(hi-item.elapsed));
            }
        }
        if (!item.plan) continue;
        auto nodes=[&](void* handle,double epoch,double until) {
            const auto& plan=**static_cast<const PlanHandle*>(handle);
            for (const auto& s:plan.segments) {
                if (epoch+s.data.start>=until) break;
                add(epoch+s.data.start);
                if (s.data.kind && s.end_at(epoch)<until) add(s.end_at(epoch));
            }
        };
        nodes(item.plan,item.epoch,item.pending ? std::min(end,item.replacement) : end);
        if (item.pending) {
            add(item.replacement);
            nodes(item.pending,item.replacement,end);
        }
        if (item.mass->count<2) continue;
        const double hi=balance(item,start,false), lo=balance(item,end,true);
        if (!(lo<hi)) continue;
        const auto* last=item.mass->stages+item.mass->count-1;
        const auto* stage=std::upper_bound(item.mass->stages,last,lo,
            [](double f,const FCShipStage& s) { return f<s.limit; });
        for (;stage!=last && stage->limit<hi;++stage) {
            double a=start, b=end;
            for (int n=0;n<52;++n) {
                const double mid=.5*(a+b);
                if (mid==a || mid==b) break;
                if (balance(item,mid,false)>stage->limit) a=mid;
                else b=mid;
            }
            add(b);
        }
    }
    *written=size;
    return size>capacity ? 12 : 0;
}

int the_orbit_game_fc_sweep_candidates(const double* states,size_t epochs,size_t bodies,
        const double* extents,const uint32_t* owners,uint8_t* mask,size_t capacity) try {
    if (!states || !extents || !owners || !mask || !bodies || bodies>65536 ||
        epochs<2 || epochs>262144/bodies || capacity<(epochs-1)*bodies) return 1;
    using namespace the_orbit_game_encounter;
    std::vector<SpherePath> boxes(bodies);
    const size_t stride=6*bodies;
    for (size_t i=0;i<bodies;++i) {
        auto& box=boxes[i];
        if (!std::isfinite(extents[i]) || extents[i]<0) return 1;
        const double* p=states+6*i;
        std::copy_n(p,3,box.start.begin());
        box.end=box.start;
        for (size_t k=0;k<epochs;++k) {
            for (unsigned d=0;d<3;++d) {
                const double x=p[k*stride+d];
                if (!std::isfinite(x)) return 9;
                box.start[d]=std::min(box.start[d],x);
                box.end[d]=std::max(box.end[d],x);
            }
        }
        // Include rotating arms and the full range of mass centres (supplied
        // by the layout). Keep near misses for Jolt, including its float
        // shape casts. Inflate again for the two FP64 frame translations.
        double scale=0.;
        for (unsigned d=0;d<3;++d)
            scale=std::max({scale,std::abs(box.start[d]),std::abs(box.end[d])});
        box.radius=extents[i]*1.002+.01+64*std::numeric_limits<double>::epsilon()*scale;
        if (!std::isfinite(box.radius)) return 9;
    }
    std::fill_n(mask,(epochs-1)*bodies,uint8_t(0));
    BroadPhase sweep;
    sweep.visit_candidates(boxes,[&](uint32_t a,uint32_t b) {
        if (owners[a]==owners[b] || !extents[a] || !extents[b]) return;
        const double reach=boxes[a].radius+boxes[b].radius;
        const double* x=states+6*a;
        const double* y=states+6*b;
        for (size_t k=0;k+1<epochs;++k,x+=stride,y+=stride) {
            auto* active=mask+k*bodies;
            if (active[a] && active[b]) continue;
            // The relative chord stays inside its endpoint box. Distance
            // from zero to that box is a lower bound, even on a fly-through.
            double squared=0.;
            for (unsigned d=0;d<3;++d) {
                const double s=x[d]-y[d], t=x[d+stride]-y[d+stride];
                const double gap=std::max({0.,std::min(s,t),-std::max(s,t)});
                squared+=gap*gap;
            }
            if (!(squared>reach*reach) || !std::isfinite(squared)) {
                active[a]=active[b]=1;
            }
        }
    },[] {},false);
    return 0;
} catch (...) {
    return 1;
}

int the_orbit_game_fc_sweep_batch(const double* states,size_t epochs,size_t bodies,
        const int32_t* indices,const double* radii,size_t count,const double* ports,size_t port_count,
        const double* offsets,const int32_t* slots,size_t shapes,const int32_t* chords,
        const double* times,size_t frames,double* output,size_t capacity) {
    if (!states || !epochs || !bodies || epochs>262144/bodies || !indices || !radii ||
        !count || count>65536 || port_count>count || (port_count && !ports) ||
        !slots || !shapes || shapes>count || !chords || !times || !frames || frames>256 ||
        shapes>65536/frames || !output || shapes*frames>capacity/7) return 1;
    for (size_t p=0;p<port_count;++p) {
        const auto* port=ports+17*p;
        if (!finite_row(port,17) || port[0]<0 || port[0]>=count || std::floor(port[0])!=port[0] ||
            (p && port[0]<=ports[17*(p-1)])) return 1;
    }
    const size_t anchor=port_count ? size_t(indices[size_t(ports[0])]) : 0;
    if (anchor>=bodies) return 1;
    size_t p=0;
    for (size_t j=0;j<shapes;++j) {
        const size_t slot=slots[j];
        if (slot>=count || (j && slots[j]<=slots[j-1]) || size_t(indices[slot])>=bodies ||
            !std::isfinite(radii[slot]) || radii[slot]<=0.) return 1;
        while (p<port_count && ports[p*17]<slot) ++p;
        const auto* port=p<port_count && ports[p*17]==slot ? ports+p*17 : nullptr;
        for (size_t i=0;i<frames;++i) {
            const size_t k=chords[i];
            if (k>=epochs-1 || !finite_row(times+2*i,2) || times[2*i+1]<times[2*i]) return 1;
            double* row=output+(i*shapes+j)*7;
            row[0]=radii[slot];
            for (size_t side=0;side<2;++side) {
                const double* sample=states+(k+side)*bodies*6;
                double* pos=row+1+3*side;
                for (size_t d=0;d<3;++d)
                    pos[d]=sample[indices[slot]*6+d]-(port_count ? sample[anchor*6+d] : 0.);
                if (port && !arm_at(port,times[2*i+side],pos)) return 9;
                if (offsets) for (size_t d=0;d<3;++d) pos[d]+=offsets[3*slot+d];
                if (!finite_row(pos,3)) return 9;
            }
        }
    }
    return 0;
}

int the_orbit_game_fc_sweep_rows(const double* before,const double* after,size_t bodies,size_t stride,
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

int the_orbit_game_fc_port_state(const double* delta,const double* own,const double* target,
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
