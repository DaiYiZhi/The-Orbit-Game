#pragma once

#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace orbit_planner {

struct BurnInterval {
    double start, duration;
};

// Fit a physical impulse without shortening the burn when subtracting
// large absolute timestamps. Direction and fuel accounting belong to callers.
inline BurnInterval burn_interval(double start,double seconds,double lower,double upper) {
    if (!(std::isfinite(start) && std::isfinite(seconds) && seconds>0. &&
          start>=lower && start<upper && seconds<=upper-lower))
        throw std::invalid_argument("Invalid finite thrust interval");
    double stop=std::min(upper,start+seconds);
    if (stop-start<seconds) {
        if (stop<upper) stop=std::nextafter(stop,upper);
        else if (start>lower) start=std::nextafter(start,lower);
    }
    const double dt=stop-start;
    if (!std::isfinite(stop) || dt<seconds || start+dt>upper || start+dt<=start)
        throw std::invalid_argument("Unrepresentable finite thrust interval");
    return {start,dt};
}
} // namespace orbit_planner
