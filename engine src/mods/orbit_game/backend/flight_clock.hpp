#pragma once

#include "plans.hpp"
#include <algorithm>
#include <chrono>

namespace orbit_game {

using CoastMethod=orbit::Progress (orbit::Host::*)(double);
inline orbit::Progress advance_flight(orbit::Host& host,const Planner& planner,
                                      double window_s,double end,double seek,
                                      CoastMethod coast=&orbit::Host::coast_to) {
    if (seek>host.time_s() && host.passive()) {
        // The server's realtime budget must not insert numerical stops. A
        // publication can group multiple windows but never split one. Keep
        // every comparison time used to review another ship's flight.
        const auto deadline=std::chrono::steady_clock::now()+std::chrono::milliseconds(80);
        orbit::Progress progress;
        do {
            const auto mark=planner.next_cruise_stop(host,seek);
            const auto target=std::min(mark>host.time_s() ? mark : seek,host.time_s()+window_s);
            progress=(host.*coast)(target);
        } while (!progress.coverage_end && progress.time_s<seek &&
                 std::chrono::steady_clock::now()<deadline);
        return progress;
    }
    // Live controllers need their own update periods, even during a seek.
    for (double t:planner.cruise_stops(host,end))
        if (t<end) (host.*coast)(t);
    return (host.*coast)(end);
}

} // namespace orbit_game
