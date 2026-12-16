#pragma once

#include "plans.hpp"
#include <algorithm>
#include <atomic>
#include <map>
#include <stdexcept>

namespace orbit_game {

// One immutable source for all members. A single-ship Rail fork must start
// at the reviewed instant, including any mass and rotation already consumed.
class DepartureFleet {
    const orbit::State state;
    const std::vector<orbit::BodySpec> bodies;
    std::map<std::string,std::size_t> slots;
public:
    explicit DepartureFleet(const orbit::Host& source)
        : state(source.state()),bodies(source.specification()) {
        for (std::size_t i=0;i<state.ids.size();++i) slots.emplace(state.ids[i],i);
    }
    orbit::BodySpec initial(const std::string& id) const {
        const auto k=slots.at(id);
        auto body=bodies.at(k);
        std::copy_n(state.rows[k].begin(),3,body.position_m.begin());
        std::copy_n(state.rows[k].begin()+3,3,body.velocity_m_s.begin());
        body.inertial_mass_kg=state.mass_kg.at(k);
        body.orientation_xyzw=state.orientations_xyzw.at(k);
        body.angular_velocity_rad_s=state.angular_velocity_rad_s.at(k);
        body.epoch_s=state.time_s;
        return body;
    }
};

// The full-contact policy needs a single replay with all proposed inputs
// together. Only Jolt contact events disqualify a member here.
class FormationReplay {
    std::vector<orbit::Input> inputs;
    std::set<double> stops;
    std::map<std::string,std::size_t> members;
public:
    void add(std::size_t index,const MemberFlight& row,const std::vector<orbit::Input>& suffix,
             const std::vector<double>& marks) {
        inputs.insert(inputs.end(),suffix.begin(),suffix.end());
        stops.insert(marks.begin(),marks.end());
        stops.insert(row.arrival_s);
        members.emplace(row.body.id,index);
    }
    std::set<std::size_t> conflicts(const orbit::HostCheckpoint& point,const orbit::Channel& channel,
                                    const std::set<double>& accepted,double window,const std::atomic<bool>& stop) {
        if (inputs.empty()) return {};
        const double end=*stops.rbegin();
        auto review=orbit::Host::fork_forecast(point);
        for (double t:accepted) if (t>review.time_s() && t<end) stops.insert(t);
        review.schedule_many(channel,std::move(inputs));
        for (double t:stops) {
            while (review.time_s()<t) {
                if (stop) return {};
                const auto before=review.time_s();
                review.coast_to(std::min(t,before+std::min(21600.,window)));
                if (review.time_s()<=before) throw std::invalid_argument("Transfer outside coverage");
            }
        }
        std::set<std::size_t> rejected;
        for (const auto& event:review.events(0,"contact.begin"))
            for (const auto& id:event.bodies) {
                const auto it=members.find(id);
                if (it!=members.end()) rejected.insert(it->second);
            }
        return rejected;
    }
};

} // namespace orbit_game
