#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <variant>
#include <vector>

namespace orbit {

using Vec3 = std::array<double,3>;
using Row = std::array<double,6>; // x y z vx vy vz
using Tensor = std::array<double,6>; // xx yy zz xy xz yz
using Quaternion = std::array<double,4>; // x y z w
using Polynomial = std::array<double,3>; // a + b*t + c*t*t (local seconds)
// Inertial and Body use COM-relative points. MountedInertial and MountedBody
// take the point in the same fixed local datum as BodySpec::shape_center_m.
enum class Frame { Inertial, RTN, VNB, Body, MountedInertial, MountedBody };
enum class Mode { NBody, Rail };
// On a forecast branch restrict contact queries to one body against a
// specified set. An empty query omits contacts. No body state is removed.
struct ContactQuery {
    std::string body;
    std::vector<std::string> against;
};
enum class Ias15Step { Default, Global };
enum class GravityBackend { Reference, Direct, OpenCL, CUDA };

struct Origin {
    double epoch_s{};
    Vec3 position_ssb_m{}, velocity_ssb_m_s{};
};
struct WorldSpec {
    Mode mode = Mode::NBody;
    double initial_time_s{}, softening_m{}, window_s = 30.;
    std::filesystem::path rail_path;
    std::string rail_sha256;
    std::optional<Origin> origin;
    bool contacts = false;
    std::filesystem::path jolt_executable;
    // Select the global acceleration scale for symmetric N-body systems.
    // Rail and ordinary worlds retain their existing method by default.
    Ias15Step ias15_step = Ias15Step::Default;
    // Direct summation for NBody, or independent-target IAS15 stages for
    // Rail. Threads include the caller. Interdependent loads run serially.
    GravityBackend gravity_backend = GravityBackend::Reference;
    std::uint32_t gravity_threads = 1;
};

struct GravityInfo {
    std::string implementation, device;
    std::uint32_t threads{};
};
// Resolves the actual CPU path or probes the requested GPU.
// Throws on unsupported configurations. No implicit GPU-to-CPU fallback.
GravityInfo gravity_info(const WorldSpec&, std::size_t bodies);

struct MassStage {
    double limit_kg{}, base_kg{};
    Vec3 center_m{}, load_position_m{};
    Tensor inertia_kg_m2{};
    Vec3 specific_m2{};
};

struct BodySpec {
    std::string id;
    Vec3 position_m{}, velocity_m_s{};
    double inertial_mass_kg = 1., gravity_mass_kg{}, radius_m{};
    Vec3 shape_center_m{};
    Quaternion orientation_xyzw{0.,0.,0.,1.};
    Vec3 angular_velocity_rad_s{};
    double epoch_s{};
    std::vector<MassStage> mass_stages;
    // Opt in to angular dynamics. Without stages this tensor is constant.
    // With stages it is the dry tensor, checked against the first stage.
    // Orientation and angular velocity then refer to creation time.
    std::optional<Tensor> inertia_kg_m2{};
    void enable_profile_rotation() { inertia_kg_m2 = mass_stages.at(0).inertia_kg_m2; }
};

struct Handle {
    std::uint64_t world{};
    std::string id;
    std::uint64_t generation{};
};

// Empty source is reserved for direct World calls. The host supplies the
// plugin identity, never trusting an ID passed across a plugin boundary.
struct Channel {
    std::string source, name;
    bool operator==(const Channel& rhs) const { return source==rhs.source && name==rhs.name; }
};

struct Force {
    std::string body_id;
    double start_s{}, duration_s{};
    Vec3 vector{}, rate{};
    std::optional<Polynomial> mass_kg;
    Frame frame = Frame::Inertial;
    std::string reference_body_id;
    bool acceleration = false;
    // Preserve an exact absolute stop when start + (stop - start) rounds
    // to a different double. If present, duration_s must equal stop - start.
    std::optional<double> cutoff_s{};
    // Local point for a force in newtons. See Frame for the point origin.
    std::optional<Vec3> application_point_m{};
    Channel channel{};
    double end_s() const { return cutoff_s.value_or(start_s + duration_s); }
};

struct Torque {
    std::string body_id;
    double start_s{}, duration_s{};
    Vec3 vector{}, rate{}; // N m and N m/s
    bool body_frame = false;
    std::optional<double> cutoff_s{};
    Channel channel{};
    double end_s() const { return cutoff_s.value_or(start_s + duration_s); }
};

struct Impulse {
    std::string body_id;
    double start_s{};
    Vec3 delta_v_m_s{};
    std::optional<double> mass_after_kg;
    Channel channel{};
};
using Input = std::variant<Force,Impulse,Torque>;

struct Event {
    std::uint64_t sequence{};
    double time_s{};
    std::string kind;
    std::vector<std::string> bodies, shapes;
    Channel channel{};
};

struct State {
    double time_s{};
    std::uint64_t revision{};
    std::vector<std::string> ids;
    std::vector<Row> rows;
    std::vector<double> mass_kg;
    std::vector<Quaternion> orientations_xyzw;
    std::vector<Vec3> centers_m;
    std::vector<Tensor> inertia_kg_m2;
    std::vector<Vec3> angular_velocity_rad_s; // body axes
    std::vector<Vec3> angular_momentum_kg_m2_s; // inertial axes
    std::vector<uint8_t> rotational; // accepts torque, fixed or staged tensor
};

// A half-open interval of catalog rows at one epoch in the last accepted
// window. Indices are scoped to the current World layout, not body handles.
struct SampleRange {
    double time_s;
    std::size_t first, count;
};

struct Progress {
    double time_s{};
    bool coverage_end{};
    std::uint64_t last_sequence{};
};

class Checkpoint {
    struct Data;
    std::shared_ptr<const Data> data_;
    friend class World;
};

class World {
public:
    explicit World(WorldSpec spec = {}, std::vector<BodySpec> bodies = {});
    ~World();
    World(World&&) noexcept;
    World& operator=(World&&) noexcept;
    World(const World&) = delete;
    World& operator=(const World&) = delete;
    double time_s() const;
    std::uint64_t revision() const;
    Handle handle(const std::string& id) const;
    bool fixed_mass(const std::string& id) const;
    std::vector<BodySpec> specification() const;
    bool contacts_enabled() const;
    std::vector<Handle> spawn_many(const std::vector<BodySpec>& bodies);
    void remove_many(const std::vector<Handle>& bodies);
    void schedule_many(const std::vector<Input>& inputs);
    void replace_at(const std::string& id, double time_s, const std::vector<Input>& inputs);
    void cancel_at(const std::string& id, double time_s);
    void replace_channel_at(const Handle&, const Channel&, double time_s, std::vector<Input> inputs);
    void cancel_channel_at(const Handle&, const Channel&, double time_s);
    Progress advance_to(double target_s);
    Progress step_ticks(std::uint64_t count = 1);
    State state() const;
    std::vector<std::vector<Row>> sample(const std::vector<double>& times_s) const;
    // Concatenate nonempty ranges in request order, with the same endpoint
    // convention as sample(). Invalid ranges fail the complete read.
    std::vector<Row> sample_ranges(const std::vector<SampleRange>& requests) const;
    std::vector<Event> events(std::uint64_t after = 0, const std::string& kind = {}) const;
    void discard_events_through(std::uint64_t sequence);
    Checkpoint checkpoint() const;
    static World fork(const Checkpoint& checkpoint);
private:
    friend class Host;
    static World forecast(const Checkpoint&,const ContactQuery&);
    bool sample_window(double epoch,double limit,std::vector<Row>& rows,std::vector<double>& masses);
    Progress control_window(double until, const std::vector<std::string>& renew,
                            const std::vector<Input>& inputs,
                            const std::function<void(double,const std::vector<Event>&)>& accept,
                            bool orbit_only);
    double coverage_end() const;
    struct Impl;
    std::unique_ptr<Impl> impl_;
    explicit World(std::unique_ptr<Impl> impl);
};

} // namespace orbit
