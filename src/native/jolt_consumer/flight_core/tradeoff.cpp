#include "flight_core.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <tuple>

namespace {
struct Point {
    double resource, time;
    size_t index;
};

// On the sorted frontier a later point costs more and takes less time.
// Compare the weighted changes without adding two large absolute costs.
// Extended precision also keeps subnormal binary64 products in range.
bool improves(const Point& candidate, const Point& best, long double weight) noexcept {
    const long double extra = static_cast<long double>(candidate.resource) - best.resource;
    const long double saved = static_cast<long double>(best.time) - candidate.time;
    return (1.L-weight)*extra < weight*saved;
}
}

int the_orbit_game_fc_tradeoff(const double* costs, size_t count, double time_weight,
                     size_t* output, size_t capacity) {
    std::array<Point, 1024> points;
    if (!costs || !count || count > points.size() || !output || capacity < 4 ||
        !std::isfinite(time_weight) || time_weight < 0. || time_weight > 1.) return 1;
    for (size_t i=0; i<count; ++i) {
        const double resource=costs[2*i], time=costs[2*i+1];
        if (!std::isfinite(resource) || !std::isfinite(time) || resource < 0. || time < 0.) return 1;
        points[i] = {resource, time, i};
    }
    std::sort(points.begin(), points.begin()+count, [](const Point& a, const Point& b) noexcept {
        return std::tie(a.resource, a.time, a.index) < std::tie(b.resource, b.time, b.index);
    });

    // A strict new time minimum is necessary and sufficient for admission.
    // The ordering leaves the earliest occurrence of each duplicate first.
    size_t chosen=0, earliest=0, frontier=1;
    for (size_t i=1; i<count; ++i) {
        if (points[i].time >= points[earliest].time) continue;
        earliest = i;
        ++frontier;
        if (improves(points[i], points[chosen], time_weight)) chosen = i;
    }
    output[0] = points[chosen].index;
    output[1] = points[0].index;
    output[2] = points[earliest].index;
    output[3] = frontier;
    return 0;
}
