#include "flight_core.h"

#include <algorithm>
#include <cmath>

int cde2_fc_review_candidates(size_t count, size_t pilot, size_t intervals,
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
                // Match the FP64 order used by flight_review._curves. Form each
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
