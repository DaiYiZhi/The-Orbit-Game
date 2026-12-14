#include "relative_review.h"
#include "../rail_contact_sweep.h"

#include <algorithm>
#include <cmath>
#include <limits>

namespace {
constexpr size_t max_intervals = 262144;
constexpr uint64_t subdivisions = 1u << 20;

bool valid_interval(const double* p, double t0, double t1) noexcept {
    if (!(t0<t1) || !std::isfinite(t1-t0)) return false;
    for (size_t i=0;i<12;++i) if (!std::isfinite(p[i])) return false;
    return true;
}

// Every cubic lies inside the box of its four controls. This bound can
// reject distant intervals but never establishes a physical event.
double lower_bound(const double* p) noexcept {
    double squared=0.;
    for (int j=0;j<3;++j) {
        const double low=std::min({p[j],p[j+3],p[j+6],p[j+9]});
        const double high=std::max({p[j],p[j+3],p[j+6],p[j+9]});
        const double gap=std::max(0.,std::max(low,-high));
        squared+=gap*gap;
    }
    return std::sqrt(squared);
}

struct Minimum {
    long double distance=std::numeric_limits<long double>::infinity();
    double when=0.;

    void consider(const double* p, double t0, double t1, double start, double stop) noexcept {
        const double begin=std::max(start,t0), end=std::min(stop,t1);
        const long double duration=static_cast<long double>(t1)-t0;
        const long double lo=(static_cast<long double>(begin)-t0)/duration;
        const long double hi=(static_cast<long double>(end)-t0)/duration;
        const the_orbit_game_rail::contact::RelativeCurve curve(p);
        auto check=[&](long double u,double t) {
            const auto x=curve.position(u);
            const auto d=std::hypot(x[0],x[1],x[2]);
            if (d<distance || (d==distance && t<when)) {
                distance=d;
                when=t;
            }
        };
        check(lo,begin);
        if (lo==hi) return;
        check(hi,end);
        // Reuse the Rail solver for the degree-five stationary-distance
        // polynomial. In particular, avoid fitting a sampled distance curve.
        const auto extrema=the_orbit_game_rail::contact::distance_extrema(curve);
        for (size_t k=0;k<extrema.size;++k) {
            const auto u=extrema.values[k];
            if (lo<u && u<hi)
                check(u,std::clamp(double(t0+duration*u),begin,end));
        }
    }
};

struct ChordBatch {
    double radius;
    uint64_t cursor;
    double* out;
    size_t capacity, written=0;

    void visit(const double* p, double t0, double t1, uint64_t offset, uint64_t width) noexcept {
        if (offset+width<=cursor || written==capacity) return;
        if (lower_bound(p)>radius) {
            cursor=offset+width;
            return;
        }
        if (width>1 && t1-t0>1.e-5) {
            // Same 20 micrometre component threshold and depth cap as the
            // original preview. Port rotation is refined by the Jolt owner.
            bool split=false;
            for (int j=0;j<3;++j) {
                const double delta=p[9+j]-p[j];
                if (std::abs(p[3+j]-(p[j]+delta*(1./3)))>2.e-5 ||
                    std::abs(p[6+j]-(p[j]+delta*(2./3)))>2.e-5) split=true;
            }
            const double mid=0.5*(t0+t1);
            if (split && t0<mid && mid<t1) {
                double left[12],right[12];
                for (int j=0;j<3;++j) {
                    const double a=(p[j]+p[3+j])*.5;
                    const double b=(p[3+j]+p[6+j])*.5;
                    const double c=(p[6+j]+p[9+j])*.5;
                    const double d=(a+b)*.5, e=(b+c)*.5;
                    left[j]=p[j]; left[3+j]=a; left[6+j]=d;
                    left[9+j]=right[j]=(d+e)*.5;
                    right[3+j]=e; right[6+j]=c; right[9+j]=p[9+j];
                }
                visit(left,t0,mid,offset,width/2);
                visit(right,mid,t1,offset+width/2,width/2);
                return;
            }
        }
        double* row=out+8*written++;
        row[0]=t0;
        row[1]=t1;
        std::copy_n(p,3,row+2);
        std::copy_n(p+9,3,row+5);
        cursor=offset+width;
    }
};
}

int the_orbit_game_fc_review_curves(const double* times, const int32_t* map, size_t count,
        const double* positions, const double* velocities, size_t rows,
        const double* events, size_t event_count, double* out, size_t capacity) {
    if (!count || count>max_intervals || rows>max_intervals || event_count>max_intervals ||
        !times || !map || !positions || !velocities || (event_count && !events) ||
        !out || count>capacity/12) return 1;
    for (size_t i=0;i<=count;++i) {
        const int64_t id=map[i];
        if (id<0 ? size_t(-1-id)>=event_count : size_t(id)>=rows) return 1;
    }
    for (size_t i=0;i<count;++i) {
        const double h=(times[i+1]-times[i])/3.;
        if (!std::isfinite(h) || !(times[i+1]>times[i])) return 9;
        const int64_t left=map[i], right=map[i+1];
        // The interval starts *after* any impulse and ends just before the
        // next one. Match the operation order in the fleet candidate filter.
        const double* a=left<0 ? events+12*(-1-left)+6 : positions+3*left;
        const double* va=left<0 ? a+3 : velocities+3*left;
        const double* b=right<0 ? events+12*(-1-right) : positions+3*right;
        const double* vb=right<0 ? b+3 : velocities+3*right;
        for (int j=0;j<3;++j) {
            out[j]=a[j]; out[3+j]=a[j]+h*va[j];
            out[6+j]=b[j]-h*vb[j]; out[9+j]=b[j];
            if (!std::isfinite(out[3+j]) || !std::isfinite(out[6+j])) return 9;
        }
        out+=12;
    }
    return 0;
}

int the_orbit_game_fc_review_closest(const double* curves, const double* times, size_t count,
        double start, double stop, double* distance, double* when) {
    if (!count || count>max_intervals || !curves || !times || !distance || !when ||
        !std::isfinite(start) || !std::isfinite(stop) || stop<start) return 1;
    size_t seed=count;
    double lowest=std::numeric_limits<double>::infinity();
    for (size_t i=0;i<count;++i) {
        if (!valid_interval(curves+12*i,times[i],times[i+1])) return 9;
        if (times[i+1]<start || times[i]>stop) continue;
        const auto bound=lower_bound(curves+12*i);
        if (seed==count || bound<lowest) { seed=i; lowest=bound; }
    }
    if (seed==count) return 13;
    Minimum best;
    best.consider(curves+12*seed,times[seed],times[seed+1],start,stop);
    // The best box gives an initial witness. A second linear pass needs no
    // permutation array, heap allocation or sort, even on long previews.
    for (size_t i=0;i<count;++i) {
        if (i==seed || times[i+1]<start || times[i]>stop) continue;
        const auto bound=lower_bound(curves+12*i);
        if (bound>best.distance*(1+8*std::numeric_limits<double>::epsilon())) continue;
        best.consider(curves+12*i,times[i],times[i+1],start,stop);
    }
    if (!std::isfinite(double(best.distance))) return 9;
    *distance=double(best.distance);
    *when=best.when;
    return 0;
}

int the_orbit_game_fc_review_chords(const double* curves, const double* times, size_t count,
        double radius, double until, uint64_t* cursor, double* out, size_t capacity, size_t* written) {
    if (!count || count>max_intervals || !curves || !times || !cursor || *cursor>count*subdivisions ||
        !out || !capacity || capacity>max_intervals || !written || !std::isfinite(radius) || radius<0 ||
        !std::isfinite(until)) return 1;
    ChordBatch batch{radius,*cursor,out,capacity};
    for (size_t i=*cursor/subdivisions;i<count && batch.written<capacity;++i) {
        if (!valid_interval(curves+12*i,times[i],times[i+1])) return 9;
        if (times[i]>=until) break;
        batch.visit(curves+12*i,times[i],times[i+1],i*subdivisions,subdivisions);
    }
    *written=batch.written;
    *cursor=batch.cursor;
    return 0;
}

int the_orbit_game_fc_review_candidates(size_t count, size_t pilot, size_t intervals,
        const double* const* starts, const double* const* ends, const double* times,
        const double* radii, uint8_t* mask, size_t capacity) {
    if (!count || count > 262144 || intervals > 262144/count || pilot >= count ||
        count > capacity || !radii || !mask || (intervals && (!starts || !ends || !times))) return 1;
    for (size_t j=0; j<count; ++j)
        if (!std::isfinite(radii[j]) || radii[j]<0.) return 1;
    std::fill_n(mask,count,0);
    for (size_t i=0; i<intervals; ++i) {
        const double h=(times[i+1]-times[i])/3.;
        if (!std::isfinite(h) || !(times[i+1]>times[i]) || !starts[i] || !ends[i]) return 1;
        const double* p=starts[i]+6*pilot;
        const double* q=ends[i]+6*pilot;
        for (size_t j=0; j<count; ++j) {
            const double* a=starts[i]+6*j;
            const double* b=ends[i]+6*j;
            double squared=0.;
            for (int k=0; k<3; ++k) {
                // Match the FP64 order used by the_orbit_game_fc_review_curves. Form each
                // control point before subtracting, including at large origins.
                const double x0=p[k]-a[k], x1=(p[k]+h*p[k+3])-(a[k]+h*a[k+3]);
                const double x2=(q[k]-h*q[k+3])-(b[k]-h*b[k+3]), x3=q[k]-b[k];
                if (!std::isfinite(x0) || !std::isfinite(x1) ||
                    !std::isfinite(x2) || !std::isfinite(x3)) return 9;
                const double low=std::min(std::min(x0,x1),std::min(x2,x3));
                const double high=std::max(std::max(x0,x1),std::max(x2,x3));
                const double gap=std::max(0.,std::max(low,-high));
                squared+=gap*gap;
            }
            // A tangent is still a candidate. Even retained bodies must pass
            // the finite-state check on every remaining interval.
            mask[j] |= std::sqrt(squared)<=radii[j];
        }
    }
    return 0;
}
