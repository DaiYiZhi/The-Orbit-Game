#pragma once
#include "mission.hpp"

namespace orbit_planner {
// All states use the same inertial axes relative to the common primary.
struct MeetingGeometry {
    Row craft, target, free_end, target_end;
    Vec3 offset, final_relative_velocity;
    double mu, duration;
};
enum class SeedKind { Local, Hill, Phasing, Lambert };
struct MeetingSeed {
    SeedKind kind;
    Vec3 impulse, brake;
    Branch branch;
};
double orbital_period(Row state,double mu);
double periapsis(Vec3 r,Vec3 v,double mu);
std::vector<double> node_times(Row craft,Row target,double mu,double span,const Checkpoint& poll={});
// Generate extra time samples at crossings of the departure radius vector.
std::vector<double> phasing_times(Row craft,Row target,double mu,double low,double high,
                                  const Checkpoint& poll={});
std::vector<MeetingSeed> meeting_seeds(const MeetingGeometry&,const LambertOptions&,
                                       const Checkpoint& poll={});
} // namespace orbit_planner
