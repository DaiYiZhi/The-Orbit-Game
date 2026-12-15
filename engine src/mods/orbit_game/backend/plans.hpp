#pragma once

#include <orbit/host.hpp>
#include <utility>

namespace orbit_game {

// These parameters are supplied by the authenticated game session, never by
// the proposed maneuver. The host owns the actual evolving inertial mass.
struct Craft {
    orbit::Handle body;
    std::string primary;
    double dry_mass_kg{}, isp_s{}, max_thrust_n{};
    std::vector<std::string> watched{};
};

struct Node {
    std::string id;
    double at_s{}, duration_s{};  // absolute epoch, zero duration means impulse
    orbit::Vec3 vector{};         // inertial delta-v (m/s), or continuous force (N)
    orbit::Frame frame = orbit::Frame::Inertial;
};

struct Sample {
    double time_s{}, fuel_kg{};
    orbit::Row state{}, primary{};  // inertial SI, right side of any impulse
    orbit::Row baseline{}, baseline_primary{};
    orbit::Row ideal{}, ideal_primary{}; // fit only, same sample times as the powered branch
    std::vector<std::pair<std::string,orbit::Row>> context{};
    // A fleet proposal changes more than the controlled vessel.
    std::vector<std::pair<std::string,orbit::Row>> fleet_context{};
};

struct Journey {
    std::string target;
    std::vector<std::string> via;
    double departure_s{}, flight_s{}, altitude_m{};
    bool optimize=true, capture=true, finite=false, auto_via=false;
    orbit::WorldSpec background{};
    double coverage_s{};
};

struct Encounter {
    std::string id;
    double time_s{}, altitude_m{}, speed_m_s{}, turn_rad{};
};

struct Proposal {
    std::string token, plan_id, kind;
    std::uint64_t revision{};
    double boundary_s{}, end_s{}, fuel_kg{}, remaining_kg{}, delta_v_m_s{};
    double elapsed_s{}, arrival_s{};
    double altitude_m{}, miss_m{}, relative_speed_m_s{};
    double total_fuel_kg{}; // whole fleet for fleet previews, otherwise the pilot
    std::vector<Node> nodes;  // replacement suffix, empty for abort
    std::vector<Sample> samples;
    std::vector<Encounter> encounters;
    std::size_t candidates{};
};

struct Status {
    std::string plan_id;
    std::uint64_t revision{};
    double remaining_kg{}, consumed_kg{};
    bool active{};
    std::vector<Node> nodes; // all accepted nodes, including the immutable prefix
};

std::vector<Sample> forecast(const orbit::Host&, const Craft&, double horizon_s,
                             std::size_t intervals = 96);

// One single-writer planner per authenticated session. Issuing another preview
// invalidates the preceding token. The live world is modified only by confirm.
class Planner {
public:
    Planner();
    ~Planner();
    Planner(const Planner&) = delete;
    Planner& operator=(const Planner&) = delete;

    Proposal manual(orbit::Host&, const Craft&, std::vector<Node> nodes,
                    double boundary_s, double horizon_s);
    Proposal fit(orbit::Host&, const Craft&, std::vector<Node> ideal,
                 double boundary_s, double horizon_s);
    Proposal fleet(orbit::Host&, const Craft& pilot, const std::vector<Craft>& ships,
                   double delay_s, double duration_s, double thrust_n, double stop_s);
    Proposal transfer(orbit::Host&, const Craft&, double target_altitude_m, double departure_s);
    Proposal journey(orbit::Host&, const Craft&, const Journey&);
    Proposal rendezvous(orbit::Host&, const Craft&, const orbit::Handle& target,
                        double clearance_m, double flight_s);
    Proposal abort(orbit::Host&, const Craft&, double boundary_s);
    Status confirm(orbit::Host&, const Craft&, const std::string& token, bool confirmed);
    Status status(const orbit::Host&, const Craft&) const;
    void invalidate();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace orbit_game
