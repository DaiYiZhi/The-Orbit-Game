#pragma once

#include <orbit/engine.hpp>

namespace orbit {

// An owned copy of public manifest data. No plugin pointers, private state
// or paths supplied by the machine that performed the inspection.
struct ControllerInfo {
    std::string id, version, platform, entry, prediction;
    std::uint32_t host_api{}, state_version{};
    double period_s{};
    std::vector<std::string> dependencies, commands, capabilities, services;
    // SHA-256 of the manifest, a NUL separator and the selected binary.
    // Empty only for a manifest-only check.
    std::string digest;
};

struct RotationLimits {
    Vec3 max_torque_nm{}, max_rate_rad_s{};
    double delay_s{};
};

class HostCheckpoint {
    struct Data;
    std::shared_ptr<const Data> data_;
    friend class Host;
};

// Single-writer, one independent instance of each trusted native mod per world.
// Always load by explicit package directory, never a path sent by a client.
class Host {
public:
    explicit Host(WorldSpec spec = {}, std::vector<BodySpec> bodies = {});
    ~Host();
    Host(Host&&) noexcept;
    Host& operator=(Host&&) noexcept;
    Host(const Host&) = delete;
    Host& operator=(const Host&) = delete;

    void load(const std::vector<std::filesystem::path>& directories);
    // Both functions return dependency order. inspect_controllers never opens
    // a dynamic library for execution or calls any plugin entry point.
    static std::vector<ControllerInfo> inspect_controllers(
        const std::vector<std::filesystem::path>& directories, bool manifest_only = false);
    std::vector<ControllerInfo> controllers() const;
    std::vector<std::string> mods() const;
    std::vector<std::string> commands() const;
    void disable(const std::string& id);
    std::vector<double> command(const std::string& mod_id, const std::string& verb,
                                const Handle& body, const std::vector<double>& args = {});
    Handle handle(const std::string& id) const;
    bool fixed_mass(const std::string& id) const;
    std::vector<Handle> spawn_many(const std::vector<BodySpec>& bodies);
    void remove_many(const std::vector<Handle>& bodies);
    // Trusted hardware ratings for controller use. Never supplied by the client.
    void set_rotation_limits(const Handle&, const RotationLimits&);
    Progress advance_to(double target_s);
    Progress step_ticks(std::uint64_t count = 1);
    double time_s() const;
    std::uint64_t revision() const;
    State state() const;
    std::vector<Event> events(std::uint64_t after=0, const std::string& kind={}) const;
    // Keep records until both the external reader and mods have consumed them.
    void discard_events_through(std::uint64_t sequence);
    HostCheckpoint checkpoint() const;
    static Host fork(const HostCheckpoint&);
    // A host with any active or unknown controller retains the entire plugin
    // graph on its prediction branch. Only proven passive graphs may be omitted.
    static Host fork_forecast(const HostCheckpoint&);
    // The overload narrows collision queries for this forecast only.
    static Host fork_forecast(const HostCheckpoint&,const ContactQuery&);
    bool passive() const;
    bool contacts_enabled() const;
    std::vector<BodySpec> specification() const;
    void schedule_many(const Channel& channel, std::vector<Input> inputs);
    void replace_channel_at(const Handle&, const Channel&, double at, std::vector<Input> inputs);
    Progress coast_to(double target_s);
    // Mission design: preserve dynamics, controllers and scheduled inputs,
    // deliberately omit contact queries for this interval only. Continuing
    // with coast_to starts a fresh overlap set and never replays missed hits.
    Progress coast_orbit_to(double target_s);
    // Only for isolated forecasts without controllers or contact consumers.
    // Ascending epochs, sampled from the last accepted window. Retry false
    // after checking cancellation. Output at a jump is its right limit.
    bool sample_window(double epoch,double limit,std::vector<Row>& rows,std::vector<double>& masses);
private:
    Progress coast(double target_s,bool orbit_only);
    static Host restore(const HostCheckpoint&,World);
    static Host forecast(const HostCheckpoint&,World);
    struct Impl;
    std::unique_ptr<Impl> impl_;
    explicit Host(std::unique_ptr<Impl>);
};

} // namespace orbit
