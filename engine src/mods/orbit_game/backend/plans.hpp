#pragma once

#include <orbit/host.hpp>
#include "mission.hpp"
#include <atomic>
#include <variant>
#include <map>
#include <set>
#include <utility>

namespace orbit_game {

// These parameters are supplied by the authenticated game session, never by
// the proposed maneuver. The host owns the actual evolving inertial mass.
struct Craft {
    orbit::Handle body;
    std::string primary;
    double dry_mass_kg{}, isp_s{}, max_thrust_n{};
    std::vector<std::string> watched{};
    bool watch_all=false;
};

struct Node {
    std::string id;
    double at_s{}, duration_s{};  // absolute epoch, zero duration means impulse
    orbit::Vec3 vector{};         // inertial delta-v (m/s), or continuous force (N)
    orbit::Frame frame = orbit::Frame::Inertial;
    double end_thrust_n=-1.;      // Optional linear throttle ramp for a powered leg.
};

struct Sample {
    double time_s{}, fuel_kg{};
    orbit::Row state{}, primary{};  // inertial SI, right side of any impulse
    orbit::Row baseline{}, baseline_primary{};
    orbit::Row ideal{}, ideal_primary{}; // fit only, same sample times as the powered branch
    std::vector<std::pair<std::string,orbit::Row>> context{};
    // A fleet proposal changes more than the controlled vessel.
    std::vector<std::pair<std::string,orbit::Row>> fleet_context{};
    bool has_baseline=true;
    std::vector<std::pair<std::string,double>> watched_masses{};
};

enum class Avoidance { Surfaces, All, Off };
constexpr auto default_avoidance=Avoidance::Surfaces;

struct Journey {
    std::string target;
    std::vector<std::string> via;
    double departure_s{}, flight_s{}, altitude_m{};
    bool optimize=true, capture=true, finite=false, auto_via=false;
    orbit::WorldSpec background{};
    double coverage_s{};
    double min_flight_s{}, max_flight_s{}, wait_s=-1., max_dv_m_s=-1., reserve_kg{};
    bool earliest{};
    double correction_fraction{};
    bool torch{};
    double burn_duration_s{}, brake_duration_s{}, thrust_n{}, acceleration_m_s2{};
    orbit_planner::SearchOptions search{};
    Avoidance avoidance=default_avoidance;
    orbit_planner::AssistOptions assists{};
    std::map<std::string,orbit_planner::AssistOptions> departure_options{};
};

// Selection is independent of the pilot. Each member keeps its own hardware,
// departure primary, maneuver nodes and absolute departure/arrival epochs.
struct MemberFlight {
    orbit::Handle body;
    std::string error;
    double departure_s{},arrival_s{},delta_v_m_s{},fuel_kg{},remaining_kg{},altitude_m{};
    std::vector<Node> nodes;
    std::vector<std::string> via;
};
struct FormationReview {
    std::string token,target;
    double altitude_m{};
    bool capture{};
    Avoidance avoidance{};
    std::vector<MemberFlight> flights;
};

struct Meeting {
    double departure_s{}, min_flight_s{}, max_dv_m_s=-1., reserve_kg{}, cutoff_s{};
    bool earliest{}, match_velocity=true;
    orbit::Vec3 velocity_m_s{};
    double wait_s{};
    bool finite{};
    orbit_planner::SearchOptions search{};
    Avoidance avoidance=default_avoidance;
    bool window_only=false;
    std::optional<std::pair<double,double>> fixed_window{};
};

struct RendezvousTask {
    Meeting settings;
    std::string target;
    double clearance{}, duration{};
};
using SearchTask=std::variant<Journey,RendezvousTask>;

struct Encounter {
    std::string id;
    double time_s{}, altitude_m{}, speed_m_s{}, turn_rad{};
    orbit_planner::Flyby estimate{};
};

struct Proposal {
    std::string token, plan_id, kind;
    std::uint64_t revision{};
    double boundary_s{}, end_s{}, fuel_kg{}, remaining_kg{}, delta_v_m_s{};
    double elapsed_s{}, arrival_s{};
    double altitude_m{}, miss_m{}, relative_speed_m_s{};
    double total_fuel_kg{}; // whole fleet for fleet previews, otherwise the pilot
    std::vector<Node> nodes;  // replacement suffix, empty for abort
    // Absolute-time drawing events are independent of the editable suffix.
    std::vector<Node> base_impulses{}, draft_impulses{}, ideal_impulses{};
    std::map<std::string,std::vector<Node>> reference_impulses{};
    std::vector<Sample> samples;
    std::vector<Encounter> encounters;
    std::size_t candidates{};
    double minimum_estimate{}, earliest_estimate{}, available_dv{}, clearance_m{}, velocity_error_m_s{};
    std::size_t affordable{};
    bool limited_baseline{};
    Avoidance avoidance=Avoidance::All;
    bool torch{};
    double boost_end_s{}, brake_start_s{}, boost_n{}, brake_n{}, turn_rad{};
    std::string method;
    std::vector<orbit_planner::Branch> branches;
    std::size_t omitted_ships{};
};

struct Choice {
    double departure{},arrival{},dv{},fuel{};
    std::string method;
    std::vector<orbit_planner::Branch> branches;
    std::vector<std::string> route{};
};
struct WindowCell {
    double departure{},arrival{},dv{},fuel{};
    std::string status="order";
    std::size_t turns{};
};
struct MeetingWindow {
    std::vector<double> departures,arrivals;
    std::vector<WindowCell> cells;
    std::array<int,4> picks{{-1,-1,-1,-1}};
    double epoch{},allowance{};
    size_t rows_done{};
};
struct SearchStatus {
    bool done{}, stopped{}, timed_out{};
    std::size_t examined{},attempted{},reviewed{};
    std::size_t workers=1;
    double elapsed_s{};
    std::string error;
    std::vector<Choice> choices;
    std::size_t rejected_budget{},rejected_contact{},rejected_geometry{},rejected_correction{};
    std::optional<MeetingWindow> window{};
    std::size_t omitted_ships{};
    std::size_t members{},completed{};
    bool checking_contacts{};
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

struct ForecastPage {
    std::string bytes;
    std::size_t samples{}, gaps{};
    double progress{};
    bool more=true;
};

// A cursor owns its prediction world, never a reference to the live host.
class Forecast {
public:
    using Sampler=bool (orbit::Host::*)(double,double,std::vector<orbit::Row>&,std::vector<double>&);
    Forecast(const orbit::Host&,const Craft&,double horizon_s,std::size_t intervals,
             const std::vector<Node>& scheduled={},bool adaptive=false,Sampler sampler=nullptr);
    ~Forecast();
    std::vector<Sample> next();
    ForecastPage block(const std::atomic<bool>& stop);
    const std::vector<std::string>& columns() const;
    void set_primaries(const std::map<std::string,std::string>&);
    void validate(const orbit::Host&) const;
    bool done() const;
    double progress() const;
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

// Integration and block preparation use a bounded producer queue. Only the
// session thread touches a live host or sends application replies.
class ForecastStream {
public:
    explicit ForecastStream(std::unique_ptr<Forecast>);
    ~ForecastStream();
    ForecastPage poll(const orbit::Host&);
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

// One single-writer planner per authenticated session. Issuing another preview
// invalidates the preceding token. The live world is modified only by confirm.
class Planner {
public:
    Planner();
    ~Planner();
    Planner(const Planner&) = delete;
    Planner& operator=(const Planner&) = delete;

    // Compile an untrusted display draft against a copy of the accepted history.
    // This read-only path cannot replace a pending review or issue a token.
    std::vector<orbit::Input> sketch_inputs(const Craft&, double mass, double now, double boundary,
                                           double end, std::vector<Node> nodes, bool& active) const;
    Proposal manual(orbit::Host&, const Craft&, std::vector<Node> nodes,
                    double boundary_s, double horizon_s, double coverage_end_s=0.);
    Proposal fit(orbit::Host&, const Craft&, std::vector<Node> ideal,
                 double boundary_s, double horizon_s);
    Proposal fleet(orbit::Host&, const Craft& pilot, const std::vector<Craft>& ships,
                   double delay_s, double duration_s, double thrust_n, double stop_s);
    Proposal transfer(orbit::Host&, const Craft&, double target_altitude_m, double departure_s);
    Proposal journey(orbit::Host&, const Craft&, const Journey&);
    Proposal rendezvous(orbit::Host&, const Craft&, const orbit::Handle& target,
                        double clearance_m, double flight_s, const Meeting& settings={});
    Proposal abort(orbit::Host&, const Craft&, double boundary_s);
    std::string start_search(const orbit::Host&,const Craft&,SearchTask);
    std::string start_formation(const orbit::Host&,std::vector<Craft>,Journey);
    const FormationReview& formation_review(const orbit::Host&,const std::string& id,bool issue=true);
    void confirm_formation(orbit::Host&,const std::string& id,const std::string& token,
                           bool confirmed,const std::vector<std::string>& selected);
    std::string review_cell(const orbit::Host&,const std::string& id,std::size_t index);
    SearchStatus poll_search(const orbit::Host&,const std::string& id,bool stop);
    Proposal select(const orbit::Host&,const std::string& id,std::size_t index);
    Status confirm(orbit::Host&, const Craft&, const std::string& token, bool confirmed);
    Status status(const orbit::Host&, const Craft&) const;
    // Re-key immutable ledgers after an extension appends new bodies to a
    // fork. Never transfer an outstanding preview or search authorization.
    std::unique_ptr<Planner> for_appended_catalog(const orbit::Host& old_world,const orbit::Host& new_world) const;
    bool has_ledger(const orbit::Handle&) const;
    struct StationReview {
        std::string token;
        double begin{},end{},miss{};
        struct Member {
            std::string id;
            double dv{},cost{},remaining{};
            std::vector<orbit::Vec3> path;
        };
        std::vector<Member> members;
    };
    // An optional formation request supplies relative RTN slots or a
    // common velocity change. Game remains the only ledger writer.
    StationReview stations(const orbit::Host&,const std::vector<Craft>&,
                            const std::vector<orbit::Vec3>& slots,const orbit::Vec3& common,
                            double first,double duration);
    void accept_stations(orbit::Host&,const std::vector<Craft>&,const std::string&,bool confirmed);
    std::map<std::string,std::vector<Node>> watched_nodes(const Craft&,double now,double end) const;
    std::set<double> cruise_stops(const orbit::Host&,double end_s) const;
    double next_cruise_stop(const orbit::Host&,double target) const;
    void invalidate();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace orbit_game
