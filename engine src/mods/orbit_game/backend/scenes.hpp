#pragma once

#include <orbit/engine.hpp>
#include <orbit_constraints.hpp>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <vector>

namespace orbit_game {

struct LevelSettings {
    std::filesystem::path file;
    std::string sha256;
    double duration_s{};
    bool orbit_only{};
    unsigned rail_threads{}; // zero selects the deployment policy
};

struct FlightSettings {
    std::filesystem::path directory;
    std::map<std::string,LevelSettings> levels;
};

struct SceneInfo {
    std::string id, title, summary, primary, epoch;
    int count{};
    double coverage_s{};
    bool available{};
    std::string reason;
    std::vector<double> altitudes_km{};
    std::vector<std::string> goals{};
    struct Region { std::string primary,label; int count; };
    std::vector<Region> regions{};
    std::string rail{}, rail_sha256{};
    std::string default_rail;
    double default_coverage_s{};
    double duration_s{};
    bool states{}, contact_pair{}, allow_ship_selection{true}, allow_personal_ships{}, fit_hulls{};
    bool orbit_only{};
    unsigned rail_threads{};
    std::string view, reference, hint, pilot_ship;
    double altitude_km{800.};
    struct Transfer {
        std::string target;
        double days{}, altitude_km{};
        bool capture{}, optimize{};
        bool torch{};
        double boost_days{},brake_days{};
    } transfer;
    struct Rendezvous { double max_gap_m{}, max_speed_m_s{}; } rendezvous;
    struct Fleet { double delay{}, duration{}, thrust{}, stop{}; } fleet;
    struct Contact {
        orbit::constraints::Policy policy;
        double separation{}, advance{}, step_limit{};
    } contact;
    double end_s() const { return duration_s>0. ? duration_s : coverage_s; }
};

struct Ship {
    std::string id, name;
    std::string model;
    bool selectable{true};
    double dry_kg{}, fuel_kg{}, isp_s{}, thrust_n{}, radius_m{};
    double spin_rate_deg_s{};
    std::string port_id;
    orbit::Vec3 port_position_m{};
    double port_radius_m{};
    double fixed_pitch_inertia{};
    struct Tank {
        std::string id;
        double empty_kg, full_kg, pitch_inertia, specific_pitch, lever_squared;
    };
    std::vector<Tank> tanks{};
    bool auxiliary=false;
    orbit::Vec3 max_torque_nm{}, max_rate_deg_s{};
    double delay_s{};
};

struct Deployment {
    orbit::WorldSpec spec;
    std::vector<orbit::BodySpec> bodies;
    SceneInfo scene;
    std::string pilot, target, focus, central_body;
    // The map key is a stable body ID. Ship::id identifies its template.
    std::map<std::string,Ship> ships;
    std::map<std::string,std::string> primaries, names;
    std::optional<orbit::constraints::Rig> rig;
};

class Scenes {
    std::filesystem::path assets_;
    std::vector<std::string> ids_;
    std::vector<std::string> types_;
    std::string default_ship_;
    std::string central_body_;
    std::map<std::string,std::string> parents_;
    std::map<std::string,std::string> pins_;
    void configure(SceneInfo& scene, orbit::WorldSpec& spec, const FlightSettings& settings) const;
public:
    explicit Scenes(std::filesystem::path assets);
    std::vector<SceneInfo> list(const FlightSettings& settings={}) const;
    std::vector<Ship> ships() const;
    Deployment deploy(const std::string& level, const std::string& pilot_ship="",
                      const FlightSettings& settings={}) const;
};

} // namespace orbit_game
