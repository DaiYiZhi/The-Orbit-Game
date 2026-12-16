#pragma once

#include <orbit/engine.hpp>
#include <algorithm>
#include <cmath>
#include <limits>
#include <vector>

namespace orbit_game {

// This controls display samples only. IAS15 remains responsible for its
// internal step and the live world never receives a display deadline.
class TrajectorySampling {
    struct Source { std::size_t slot; double mu; };
    std::vector<Source> sources;
    std::vector<std::size_t> ships;
public:
    TrajectorySampling(const std::vector<orbit::BodySpec>& bodies,std::size_t pilot,
                       const std::vector<std::size_t>& context={}) : ships{pilot} {
        for (std::size_t i=0;i<bodies.size();++i)
            if (bodies[i].gravity_mass_kg>0.)
                sources.push_back({i,6.67430e-11*bodies[i].gravity_mass_kg});
        for (const auto i:context)
            if (bodies[i].gravity_mass_kg==0.) ships.push_back(i);
    }

    double next(const orbit::State& state) const {
        double interval=std::numeric_limits<double>::infinity();
        for (auto i:ships) {
            const auto& p=state.rows.at(i);
            for (auto [j,mu]:sources) {
                if (i==j) continue;
                const auto& q=state.rows.at(j);
                const double r=std::hypot(p[0]-q[0],p[1]-q[1],p[2]-q[2]);
                if (!(r>0.)) continue;
                const double speed=std::hypot(p[3]-q[3],p[4]-q[4],p[5]-q[5]);
                // Bound angular travel and radial approach, including fast
                // flybys and slow turns near apoapsis. Work in relative SI.
                interval=std::min(interval,.24*r/std::max(speed,std::sqrt(mu/r)));
            }
        }
        return state.time_s+std::max(.001,interval);
    }
};

// Spread the optional samples over flight legs. A long wait in low orbit
// must not consume all the detail before the first burn. Unused slots roll
// over to later legs, while mandatory burn and encounter times are separate.
class FlightSampleBudget {
    std::size_t capacity,used{};
    double departure;
    std::vector<double> ends;
public:
    FlightSampleBudget(std::size_t count,double start) : capacity(count),departure(start) {}
    void encounter(double time) { ends.push_back(time); }
    bool available(double now) const {
        if (now<departure) return used<std::min<std::size_t>(64,capacity/8);
        if (ends.empty()) return used<capacity;
        const std::size_t leg=std::upper_bound(ends.begin(),ends.end(),now)-ends.begin();
        return used<capacity*std::min(leg+1,ends.size())/ends.size();
    }
    void consume() { ++used; }
};

} // namespace orbit_game
