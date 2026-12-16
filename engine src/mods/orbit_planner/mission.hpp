#pragma once
#include <orbit/engine.hpp>
#include <functional>
#include <optional>

namespace orbit_planner {
using orbit::Row;
using orbit::Vec3;

// Revolutions count full turns in addition to the oriented terminal angle.
// Left and right refer to the two roots around the minimum of Izzo's T(x).
enum class Root { Single, Left, Right, Tangent };
struct Branch {
    std::size_t revolutions{};
    bool prograde=true, long_way=false;
    Root root=Root::Single;
    Vec3 axis{}; // oriented unit normal of this arc
    double sweep_rad{}; // includes full revolutions
};
struct Arc {
    Vec3 leave, arrive;
    Branch branch{};
    double residual_s{}, periapsis_m{}, minimum_radius_m{};
};
struct LambertOptions {
    std::size_t min_revs{};
    std::optional<std::size_t> max_revs{};
    bool prograde=true, retrograde=false, both_roots=true;
    double minimum_radius_m{};
};
enum class Objective { DeltaV, Earliest, Shortest, Balanced };
struct SearchOptions {
    LambertOptions arcs{};
    double min_altitude_m{};
    std::size_t density=1, results=1;
    double budget_s=0.; // Zero means no wall-clock deadline.
    bool continuous=false;
    std::size_t workers=0; // Background Lambert search: 0 automatic, 1 serial.
    // Number of alternatives per incoming branch, independent of display count.
    std::size_t beam_width=4;
    Objective objective=Objective::DeltaV;
};
struct Flyby {
    double radius_m{}, turn_rad{}, maximum_rad{}, mismatch_m_s{}, correction_m_s{};
};
Flyby match_flyby(Vec3 incoming,Vec3 outgoing,double mu,double minimum_radius_m,double maximum_radius_m);
struct AssistOptions {
    std::string center;
    std::vector<std::string> bodies;
    std::size_t minimum=1,maximum=2;
    double min_altitude_m=100000.;
    std::vector<double> correction_fractions{.12,.2,.38,.6,.82};
};
using Checkpoint=std::function<void()>;
// normal is the positive angular-momentum reference, including at opposition.
std::vector<Arc> solve_lambert(Vec3 a,Vec3 b,Vec3 normal,double seconds,double mu,
                               const LambertOptions& options={},const Checkpoint& poll={});
Arc lambert(Vec3 a, Vec3 b, Vec3 normal, double seconds, double mu);
// The components of a linearized correction are evaluated as one batch.
using Matrix = std::array<Row,6>;
Row correction(Matrix jacobian, Row residual, int dimension=6);

struct Solution;
struct Request {
    orbit::WorldSpec environment;
    orbit::BodySpec craft;
    std::string origin, target;
    std::vector<std::string> via;
    double now{}, departure{}, flight{}, coverage{}, altitude{};
    double dry{}, exhaust{}, thrust{};
    bool optimize=true, capture=true, finite=false, auto_via=false;
    // All windows are relative to the first allowed departure, in seconds.
    // Zero max_flight and negative wait select the legacy reference-time scan.
    double min_flight{}, max_flight{}, wait=-1.;
    double max_dv=-1., reserve{};
    bool earliest{};
    // An optional terminal trim reduces long-arc sensitivity. Zero disables it.
    double correction_fraction{};
    bool torch{};
    // Torch: either set the two burn durations or choose one of the two
    // drive settings, and use flight as the latest permitted arrival offset.
    double burn_duration_s{}, brake_duration_s{}, thrust_n{}, acceleration_m_s2{};
    SearchOptions search{};
    std::function<void(std::size_t,std::size_t)> progress{};
    AssistOptions assists{};
    std::function<void(const std::string&)> rejected{};
    // Replay a partial solution on the caller's exact review time grid.
    std::function<Row(double,const Solution&,const Checkpoint&)> replay{};
};
struct Action {
    double time_s{}, duration_s{};
    Vec3 vector{};
    double end_thrust_n=-1.;
};
struct Visit {
    std::string id;
    double time_s{}, radius_m{}, lead_s{};
    Branch branch{};
    Flyby estimate{};
};
struct Solution {
    std::vector<Action> commands;
    std::vector<Visit> visits;
    std::size_t candidates{};
    double minimum_estimate{}, earliest_estimate{}, available_dv{};
    std::size_t affordable{};
    double boost_end_s{}, brake_start_s{};
    std::string center;
};

// Estimates are drafts. The caller supplies an isolated review and determines
// which constraints and contact queries apply.
using DepartureState = std::function<Row(double,const std::vector<Action>&,double)>;
// An invalid_argument from review rejects just that route. Timeouts and
// other failures propagate to the caller without attempting another route.
using Review = std::function<void(const Solution&)>;
Solution solve_torch(const Request&,const std::function<void()>&,const Review&);
Solution solve(const Request& request, const std::function<void()>& budget,
               const DepartureState& state_at={},const Review& review={});

// For clients with isolated review worlds. Run the supplied shooter once on
// the worker and return a publication callback. Only the coordinator publishes,
// in the original route order. Poll the checkpoint during long client work.
using Shooter = std::function<Solution(const DepartureState&)>;
using Publish = std::function<void()>;
using Attempt = std::function<Publish(const Shooter&,const Checkpoint&)>;
constexpr std::size_t max_workers=16;
std::size_t search_workers(std::size_t requested);
void solve_parallel(const Request&,const Checkpoint&,const Attempt&);
} // namespace orbit_planner
