#pragma once

#include <orbit/engine.hpp>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

namespace orbit_game {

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
};

struct Ship {
    std::string id, name;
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
    orbit::Vec3 max_torque_nm{}, max_rate_deg_s{};
    double delay_s{};
};

struct Deployment {
    orbit::WorldSpec spec;
    std::vector<orbit::BodySpec> bodies;
    SceneInfo scene;
    std::string pilot, target, focus;
    // The map key is a stable body ID. Ship::id identifies its template.
    std::map<std::string,Ship> ships;
    std::map<std::string,std::string> primaries, names;
    struct Fleet {
        double delay{}, duration{}, thrust{}, stop{};
    } fleet;
};

class Scenes {
    std::filesystem::path assets_;
public:
    explicit Scenes(std::filesystem::path assets);
    std::vector<SceneInfo> list() const;
    std::vector<Ship> ships() const;
    Deployment deploy(const std::string& level, const std::string& pilot_ship="") const;
};

} // namespace orbit_game
