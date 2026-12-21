#include "contact.hpp"
#include "rotation.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <system_error>
#include <utility>

#ifdef _WIN32
#include "win_contact.hpp"
#else
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

namespace orbit::detail {
namespace {
constexpr std::uint32_t marker = 0xffffffffu;
constexpr std::size_t max_batch_rows = 65536;
constexpr std::size_t max_batch_frames = 256;
static_assert(sizeof(double) == 8 && std::numeric_limits<double>::is_iec559);

#ifndef _WIN32
void check_spawn(int error) {
    if (error) throw std::system_error(error, std::generic_category(), "Starting Jolt contact service");
}

struct SpawnActions {
    posix_spawn_file_actions_t actions;
    SpawnActions() { check_spawn(posix_spawn_file_actions_init(&actions)); }
    ~SpawnActions() { posix_spawn_file_actions_destroy(&actions); }
};
#endif

template<std::size_t N>
bool finite(const std::array<double, N>& row) {
    return std::all_of(row.begin(), row.end(), [](double x) { return std::isfinite(x); });
}

template<std::size_t N>
bool same(const std::array<double, N>& a, const std::array<double, N>& b) {
    for (std::size_t i = 0; i < N; ++i)
        if (std::abs(a[i] - b[i]) > 1e-12 * std::max({1., std::abs(a[i]), std::abs(b[i])}))
            return false;
    return true;
}

} // namespace

// The second moment M = I_3 * trace(I)/2 - I must be positive semidefinite.
// Testing all principal minors allows point and line masses as well.
bool realizable_inertia(const Tensor& inertia) {
    if (!finite(inertia)) return false;
    double scale = 0.;
    for (double x : inertia) scale = std::max(scale, std::abs(x));
    if (scale == 0.) return true;
    const double x = inertia[0]/scale, y = inertia[1]/scale, z = inertia[2]/scale;
    const double a = (y+z-x)/2, b = (x+z-y)/2, c = (x+y-z)/2;
    const double d = -inertia[3]/scale, e = -inertia[4]/scale, f = -inertia[5]/scale;
    constexpr double eps = 1e-13;
    return a >= -eps && b >= -eps && c >= -eps &&
           a*b-d*d >= -eps && a*c-e*e >= -eps && b*c-f*f >= -eps &&
           a*b*c + 2*d*e*f - a*f*f - b*e*e - c*d*d >= -eps;
}

namespace {
Vec3 combine(const MassStage& s, double mass, Tensor* inertia) {
    const double load = mass - s.base_kg;
    const double ratio = load / mass;
    Vec3 arm, center;
    for (int j = 0; j < 3; ++j) {
        arm[j] = s.load_position_m[j] - s.center_m[j];
        center[j] = s.center_m[j] + ratio * arm[j];
    }
    if (inertia) {
        // Shift directly to the combined COM. Subtracting large moments
        // about the local datum would lose a small intrinsic inertia.
        const auto [x, y, z] = arm;
        const Tensor shift{y*y+z*z, x*x+z*z, x*x+y*y, -x*y, -x*z, -y*z};
        const double reduced = s.base_kg * ratio;
        for (int j = 0; j < 6; ++j)
            (*inertia)[j] = s.inertia_kg_m2[j] + reduced * shift[j] +
                            (j < 3 ? load * s.specific_m2[j] : 0.);
    }
    return center;
}

void validate_stages(const std::vector<MassStage>& stages) {
    Vec3 center{};
    Tensor inertia{};
    double previous = 0;
    for (const auto& s : stages) {
        if (!(s.base_kg > 0 && s.limit_kg >= s.base_kg && std::isfinite(s.limit_kg)) ||
            !finite(s.center_m) || !finite(s.load_position_m) || !finite(s.specific_m2) ||
            !realizable_inertia(s.inertia_kg_m2) ||
            !realizable_inertia({s.specific_m2[0], s.specific_m2[1], s.specific_m2[2], 0., 0., 0.}))
            throw std::invalid_argument("Invalid mass stage");
        if (previous && (s.base_kg != previous || !same(s.center_m, center) ||
                         !same(s.inertia_kg_m2, inertia)))
            throw std::invalid_argument("Discontinuous mass stages");
        previous = s.limit_kg;
        center = combine(s, previous, &inertia);
        if (!finite(center) || !finite(inertia))
            throw std::invalid_argument("Mass stage geometry overflow");
    }
}

void validate_mass(const BodySpec& body, double low, double high) {
    const auto& stages = body.mass_stages;
    if (!(0 <= low && low <= high && std::isfinite(high)) ||
        (!stages.empty() && (low < stages.front().base_kg || high > stages.back().limit_kg)))
        throw std::invalid_argument("Inertial mass outside geometry profile");
}

} // namespace

bool has_offset(const BodySpec& body) {
    if (body.mass_stages.empty()) return body.shape_center_m!=Vec3{};
    for (const auto& stage:body.mass_stages)
        if (stage.center_m!=body.shape_center_m || stage.load_position_m!=body.shape_center_m)
            return true;
    return false;
}

Vec3 center_at(const BodySpec& body, double mass, Tensor* inertia) {
    validate_mass(body, mass, mass);
    const auto& stages = body.mass_stages;
    if (stages.empty()) {
        if (body.inertia_kg_m2) {
            if (inertia) *inertia=*body.inertia_kg_m2;
            return {};
        }
        if (inertia) {
            const double i = .4 * mass * body.radius_m * body.radius_m;
            if (!std::isfinite(i)) throw std::invalid_argument("Sphere inertia overflow");
            *inertia = {i, i, i, 0., 0., 0.};
        }
        return {};
    }
    const auto stage = std::lower_bound(stages.begin(), stages.end(), mass,
        [](const MassStage& s, double m) { return s.limit_kg < m; });
    return combine(*stage, mass, inertia);
}

namespace {
struct Kinematic {
    Quaternion q, tangent{};
    double epoch, speed;

    explicit Kinematic(const BodySpec& b) : q(b.orientation_xyzw), epoch(b.epoch_s) {
        const double norm = std::hypot(std::hypot(q[0], q[1]), std::hypot(q[2], q[3]));
        const auto& omega = b.angular_velocity_rad_s;
        speed = std::hypot(omega[0], omega[1], omega[2]);
        if (!finite(q) || !std::isfinite(epoch) || std::abs(norm - 1.) > 1e-10 ||
            !std::isfinite(speed))
            throw std::invalid_argument("Invalid orientation or body angular velocity");
        for (auto& x : q) x /= norm;
        if (speed == 0) return;
        // Body-axis rate. q(t) = q0 * exp(omega * dt / 2).
        const double i = omega[0]/speed, j = omega[1]/speed, k = omega[2]/speed;
        const auto [x, y, z, w] = q;
        tangent = {w*i+y*k-z*j, w*j+z*i-x*k, w*k+x*j-y*i, -x*i-y*j-z*k};
    }

    Quaternion at(double t) const {
        if (speed == 0) return q;
        const double half = .5 * speed * (t - epoch);
        if (!std::isfinite(half)) throw std::invalid_argument("Rotation angle overflow");
        const double c = std::cos(half), s = std::sin(half);
        Quaternion value;
        for (int j = 0; j < 4; ++j) value[j] = c*q[j] + s*tangent[j];
        return value;
    }
};

} // namespace

struct JoltContacts::Pipe {
    std::array<unsigned char, 65536> buffer;
    std::size_t head = 0, tail = 0;
    Pipe(const Pipe&) = delete;
    Pipe& operator=(const Pipe&) = delete;

    void greet() {
        char hello[8];
        read(hello, sizeof(hello));
        if (std::memcmp(hello, "TOG_FLT1", sizeof(hello)) != 0)
            throw std::runtime_error("Unexpected Jolt contact protocol");
    }

#ifdef _WIN32
    win_contact::Worker worker;
    explicit Pipe(const std::filesystem::path& executable) : worker(executable) { greet(); }
    void write(const void* data, std::size_t bytes) { worker.send(data,bytes); }
#else
    // A full-duplex socket avoids changing the process-wide SIGPIPE handler.
    int fd = -1;
    pid_t child = -1;

    void ready(short events) const {
        pollfd p{fd, events, 0};
        for (;;) {
            int result = ::poll(&p, 1, 5000);
            if (result < 0 && errno == EINTR) continue;
            if (result == 0) throw std::runtime_error("Jolt contact query timed out");
            if (result < 0 || !(p.revents & events))
                throw std::runtime_error("Jolt contact channel closed");
            return;
        }
    }

    explicit Pipe(const std::filesystem::path& executable) {
        const std::uint16_t one = 1;
        if (*reinterpret_cast<const unsigned char*>(&one) != 1)
            throw std::runtime_error("TOG_FLT1 client requires little-endian hardware");
        const char* program = executable.empty() ? std::getenv("THE_ORBIT_GAME_JOLT_EXECUTABLE")
                                                  : executable.c_str();
        if (!program || !*program || executable.native().find('\0') != std::string::npos)
            throw std::invalid_argument("Specify JoltConsumer or THE_ORBIT_GAME_JOLT_EXECUTABLE");
        SpawnActions setup;
        int sockets[2];
        if (::socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sockets))
            throw std::system_error(errno, std::generic_category(), "Jolt contact socketpair");
        try {
            auto* actions = &setup.actions;
            check_spawn(posix_spawn_file_actions_addclose(actions, sockets[0]));
            check_spawn(posix_spawn_file_actions_adddup2(actions, sockets[1], STDIN_FILENO));
            check_spawn(posix_spawn_file_actions_adddup2(actions, sockets[1], STDOUT_FILENO));
#if defined(__GLIBC__) && __GLIBC_PREREQ(2, 34)
            check_spawn(posix_spawn_file_actions_addclosefrom_np(actions, 3));
#endif
            char mode[] = "--flight-frames";
            char* argv[] = {const_cast<char*>(program), mode, nullptr};
            check_spawn(::posix_spawnp(&child, program, actions, nullptr, argv, environ));
        } catch (...) {
            ::close(sockets[0]);
            ::close(sockets[1]);
            throw;
        }
        ::close(sockets[1]);
        fd = sockets[0];
        try {
            greet();
        } catch (...) {
            close();
            throw;
        }
    }

    ~Pipe() { close(); }

    void close() noexcept {
        if (fd < 0) return;
        ::shutdown(fd, SHUT_RDWR);
        ::close(fd);
        fd = -1;
        using Clock = std::chrono::steady_clock;
        const auto deadline = Clock::now() + std::chrono::seconds(2);
        while (child > 0) {
            pid_t done = ::waitpid(child, nullptr, WNOHANG);
            if (done < 0 && errno == EINTR) continue;
            if (done != 0) break;
            if (Clock::now() >= deadline) {
                ::kill(child, SIGKILL);
                while (::waitpid(child, nullptr, 0) < 0 && errno == EINTR) {}
                break;
            }
            ::poll(nullptr, 0, 2);
        }
        child = -1;
    }

    void write(const void* data, std::size_t bytes) {
        auto* cursor = static_cast<const unsigned char*>(data);
        while (bytes) {
            const auto sent = ::send(fd, cursor, bytes, MSG_NOSIGNAL | MSG_DONTWAIT);
            if (sent < 0 && errno == EINTR) continue;
            if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                ready(POLLOUT);
                continue;
            }
            if (sent <= 0) throw std::runtime_error("Jolt contact write failed");
            cursor += sent;
            bytes -= sent;
        }
    }

#endif

    void read(void* data, std::size_t bytes) {
        auto* cursor = static_cast<unsigned char*>(data);
        while (bytes) {
            if (head == tail) {
#ifdef _WIN32
                const auto got = worker.receive(buffer.data(),buffer.size());
#else
                const auto got = ::recv(fd, buffer.data(), buffer.size(), MSG_DONTWAIT);
                if (got < 0 && errno == EINTR) continue;
                if (got < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                    ready(POLLIN);
                    continue;
                }
                if (got <= 0) throw std::runtime_error("Truncated Jolt contact reply");
#endif
                head = 0;
                tail = static_cast<std::size_t>(got);
            }
            const std::size_t count = std::min(bytes, tail - head);
            std::memcpy(cursor, buffer.data() + head, count);
            cursor += count;
            head += count;
            bytes -= count;
        }
    }

    template<class T> T read() {
        T value;
        read(&value, sizeof(value));
        return value;
    }

    void expect_end() const {
        if (head != tail) throw std::runtime_error("Trailing bytes in Jolt contact reply");
    }
};

JoltContacts::JoltContacts(const std::filesystem::path& executable,bool lazy) :
    program_(executable), pipe_(lazy ? nullptr : std::make_unique<Pipe>(program_)) {}
JoltContacts::~JoltContacts() = default;
JoltContacts::JoltContacts(JoltContacts&&) noexcept = default;
JoltContacts& JoltContacts::operator=(JoltContacts&&) noexcept = default;

struct Geometry::Data {
    std::vector<BodySpec> bodies;
    std::vector<Kinematic> rotations;
    std::vector<std::size_t> slots;
    std::vector<bool> offset;
    std::vector<bool> included;
    std::vector<double> radii;
    std::vector<std::uint32_t> owners;
    std::size_t fixed;
    std::optional<std::size_t> anchor;
    double angular_rate = 0.;

    Data(const std::vector<BodySpec>& source, std::size_t rails,const ContactQuery* query) : bodies(source),fixed(rails) {
        if (rails > bodies.size()) throw std::invalid_argument("Invalid Rail count");
        std::set<std::string> ids;
        std::set<std::string> targets;
        if (query) {
            targets.insert(query->against.begin(),query->against.end());
            if (targets.count(query->body)) throw std::invalid_argument("Self contact query");
            included.resize(bodies.size());
        }
        rotations.reserve(bodies.size());
        for (std::size_t i = 0; i < bodies.size(); ++i) {
            const auto& body = bodies[i];
            if (body.id.empty() || !ids.insert(body.id).second)
                throw std::invalid_argument("Missing or duplicate geometry ID");
            validate_stages(body.mass_stages);
            validate_mass(body, body.inertial_mass_kg, body.inertial_mass_kg);
            if (body.inertia_kg_m2 && (i<rails || (!body.mass_stages.empty() &&
                *body.inertia_kg_m2!=body.mass_stages.front().inertia_kg_m2)))
                throw std::invalid_argument("Expected a dynamic body and matching base inertia");
            rotations.emplace_back(body);
            const double r = body.radius_m;
            if (!(r >= 0 && r <= std::numeric_limits<float>::max()) ||
                (r > 0 && static_cast<float>(r) == 0) || !finite(body.shape_center_m))
                throw std::invalid_argument("Invalid sphere geometry");
            if (query) {
                if (body.id!=query->body && !targets.erase(body.id)) continue;
                if (body.id==query->body && i<rails) throw std::invalid_argument("Expected a dynamic query body");
                included[i]=true;
            }
            if (r == 0) continue;
            if (slots.size() >= max_batch_rows)
                throw std::invalid_argument("Too many shapes for a Jolt sweep");
            const bool has_arm=has_offset(body);
            if (has_arm) {
                if (!anchor) anchor = slots.size(); // index in the packed sweep, not the catalog
                if (!body.inertia_kg_m2) angular_rate = std::max(angular_rate, rotations[i].speed);
            }
            slots.push_back(i);
            radii.push_back(r);
            // All kinematic Rail surfaces share one owner to suppress mutual hits.
            owners.push_back(query ? (body.id==query->body ? 1u : 0u) :
                             (i<rails ? 0u : static_cast<std::uint32_t>(slots.size())));
            offset.push_back(has_arm);
        }
        if (query && (!ids.count(query->body) || !targets.empty()))
            throw std::invalid_argument("Unknown contact query body");
    }

    void pack(std::size_t count, const double* times, const Row* states,
              const double* masses, std::vector<Row>& paths, const RotationWindow* rotation) const {
        const auto n = slots.size();
        paths.resize(count * n);
        for (std::size_t t = 0; t <= count; ++t) {
            const auto base = t * n;
            for (std::size_t k = 0; k < n; ++k) {
                const auto i = slots[k];
                const auto& b = bodies[i];
                const double m = masses[base+k];
                const Row& row = states[base+k];
                Vec3 p{row[0], row[1], row[2]};
                // Remove the shared translation before adding the local lever
                // arm so short offsets survive large absolute coordinates.
                if (anchor)
                    for (int j = 0; j < 3; ++j) p[j] -= states[base+*anchor][j];
                if (offset[k]) {
                    Vec3 arm = center_at(b, m);
                    for (int j = 0; j < 3; ++j) arm[j] = b.shape_center_m[j] - arm[j];
                    if (b.inertia_kg_m2 && !rotation)
                        throw std::logic_error("Missing rotational sweep window");
                    const auto q=b.inertia_kg_m2 ? rotation->orientation(i,times[t]) : rotations[i].at(times[t]);
                    const auto d = rotate_vector(q, arm);
                    for (int j = 0; j < 3; ++j) p[j] += d[j];
                } else {
                    validate_mass(b, m, m);
                }
                if (!finite(p)) throw std::invalid_argument("Invalid sweep position");
                if (t) std::copy(p.begin(), p.end(), paths[(t-1)*n+k].begin()+3);
                if (t < count) std::copy(p.begin(), p.end(), paths[t*n+k].begin());
            }
        }
    }
};

Geometry::Geometry(const std::vector<BodySpec>& bodies, std::size_t rail_count,const ContactQuery* query) :
    data_(std::make_shared<Data>(bodies, rail_count,query)) {}

const std::vector<std::size_t>& Geometry::contact_slots() const { return data_->slots; }

const std::vector<bool>& Geometry::included() const { return data_->included; }

void Geometry::validate_mass_range(std::size_t index, double low, double high) const {
    validate_mass(data_->bodies.at(index), low, high);
}

void Geometry::validate_rotation(std::size_t index) const {
    const auto& body=data_->bodies.at(index);
    if (!body.inertia_kg_m2)
        throw std::invalid_argument("Angular loads require dynamic rotation");
}

void Geometry::properties(State& s, const Rotation* rotation) const {
    const auto n = data_->bodies.size();
    if (s.mass_kg.size() != n || !std::isfinite(s.time_s))
        throw std::invalid_argument("Invalid geometry snapshot");
    s.centers_m.resize(n);
    s.inertia_kg_m2.resize(n);
    s.orientations_xyzw.resize(n);
    s.angular_velocity_rad_s.resize(n);
    s.angular_momentum_kg_m2_s.resize(n);
    for (std::size_t i = 0; i < n; ++i) {
        const auto& body=data_->bodies[i];
        s.centers_m[i] = center_at(body, s.mass_kg[i], &s.inertia_kg_m2[i]);
        if (body.inertia_kg_m2) {
            if (!rotation) throw std::logic_error("Missing dynamic orientation state");
            continue;
        }
        s.orientations_xyzw[i] = data_->rotations[i].at(s.time_s);
        s.angular_velocity_rad_s[i]=body.angular_velocity_rad_s;
        s.angular_momentum_kg_m2_s[i]=data_->rotations[i].speed==0 ? Vec3{} :
            angular_momentum(s.orientations_xyzw[i],s.inertia_kg_m2[i],body.angular_velocity_rad_s);
    }
    if (rotation) rotation->properties(s);
}

void Geometry::add_edges(double start, double end, std::vector<double>& times,
                         const RotationWindow* rotation) const {
    const double duration = end - start;
    if (!std::isfinite(duration) || duration < 0)
        throw std::invalid_argument("Invalid sweep interval");
    if (rotation) rotation->add_edges(start,end,times);
    constexpr double angle = 0.0017453292519943296; // 0.1 degrees per linear chord
    const double count = std::ceil(duration * data_->angular_rate / angle);
    if (count > 1'000'000) throw std::length_error("Use a shorter rotation window");
    double prev = start;
    for (std::size_t i = 1; i < static_cast<std::size_t>(count); ++i) {
        const double value = start + duration * (i / count);
        if (!(value > prev && value < end))
            throw std::invalid_argument("Rotation subdivision below time resolution");
        times.push_back(value);
        prev = value;
    }
}

std::vector<Event> Geometry::sweep(JoltContacts& jolt, const std::vector<double>& times,
                                   const std::vector<Row>& states, const std::vector<double>& masses,
                                   Touching& touching, const RotationWindow* rotation) const {
    const auto& g = *data_;
    const auto n = g.slots.size();
    const auto stride = n;
    if (times.size() < 2 || stride > std::numeric_limits<std::size_t>::max() / times.size() ||
        states.size() != stride * times.size() || masses.size() != states.size() ||
        !std::is_sorted(times.begin(), times.end()) ||
        !std::all_of(times.begin(), times.end(), [](double x) { return std::isfinite(x); }))
        throw std::invalid_argument("Invalid Jolt trajectory grid");
    if (n < 2 || std::none_of(g.owners.begin(),g.owners.end(),[](auto owner){return owner!=0;})) {
        touching.clear();
        return {};
    }
    static_assert(sizeof(Row) == 6 * sizeof(double));
    const auto limit = std::min(max_batch_frames, max_batch_rows / n);
    std::vector<Row> paths;
    std::vector<double> intervals, echoed;
    std::vector<Event> events;
    Touching staged = touching;
    if (!jolt.pipe_) jolt.pipe_ = std::make_unique<JoltContacts::Pipe>(jolt.program_);
    auto& pipe = *jolt.pipe_;
    for (std::size_t first = 0; first < times.size()-1; first += limit) {
        const auto count = std::min(limit, times.size()-1-first);
        const auto* grid = times.data()+first;
        g.pack(count, grid, states.data()+stride*first, masses.data()+stride*first, paths, rotation);
        intervals.resize(2*count);
        echoed.resize(2*count);
        for (std::size_t i = 0; i < count; ++i) {
            intervals[2*i] = grid[i];
            intervals[2*i+1] = grid[i+1];
        }
        try {
            const std::uint32_t header[] = {marker, static_cast<std::uint32_t>(n),
                                            static_cast<std::uint32_t>(count)};
            pipe.write(header, sizeof(header));
            pipe.write(intervals.data(), intervals.size() * sizeof(double));
            pipe.write(g.owners.data(), n * sizeof(std::uint32_t));
            pipe.write(g.radii.data(), n * sizeof(double));
            pipe.write(paths.data(), paths.size() * sizeof(Row));
            pipe.read(echoed.data(), echoed.size() * sizeof(double));
            if (std::memcmp(echoed.data(), intervals.data(), intervals.size() * sizeof(double)))
                throw std::runtime_error("Jolt reply belongs to another interval");

            std::size_t current = 0;
            std::uint64_t records = 0;
            Touching following;
            std::set<std::uint64_t> seen;
            auto advance = [&](std::size_t frame) {
                if (current == frame) return;
                // Empty intervals separate every pair, including at batch edges.
                if (current+1 == frame) staged.swap(following);
                else staged.clear();
                following.clear();
                seen.clear();
                current = frame;
            };
            for (;;) {
                const auto a = pipe.read<std::uint32_t>();
                const auto b = pipe.read<std::uint32_t>();
                const double fraction = pipe.read<double>();
                const auto flags = pipe.read<std::uint32_t>();
                if (a == marker) {
                    if (fraction != 0 || flags || (b && b != marker))
                        throw std::runtime_error("Invalid Jolt control record");
                    if (!b) continue; // Heartbeat on long searches.
                    const auto candidates = pipe.read<std::uint64_t>();
                    if (candidates < records || candidates > count * n * (n-1) / 2)
                        throw std::runtime_error("Invalid Jolt candidate count");
                    pipe.expect_end();
                    advance(count);
                    break;
                }
                const auto frame = flags >> 1;
                if (!(a < b && b < n && g.owners[a] != g.owners[b] &&
                      fraction >= 0 && fraction <= 1 && current <= frame && frame < count))
                    throw std::runtime_error("Invalid Jolt contact record");
                advance(frame);
                if (!seen.emplace((std::uint64_t(a) << 32) | b).second)
                    throw std::runtime_error("Duplicate Jolt contact record");
                ++records;
                const auto& left = g.bodies[g.slots[a]].id;
                const auto& right = g.bodies[g.slots[b]].id;
                const std::pair<std::string, std::string> pair = std::minmax(left, right);
                const double t = grid[frame] + fraction * (grid[frame+1] - grid[frame]);
                if (!staged.count(pair))
                    events.push_back({0, t, "contact.begin", {left, right},
                                      {g.slots[a]<g.fixed ? "surface" : "sphere", g.slots[b]<g.fixed ? "surface" : "sphere"}});
                if ((flags & 1) || t == grid[frame+1]) following.insert(pair);
            }
        } catch (...) {
            // A broken or incomplete response cannot be resumed. A later
            // explicit retry gets a fresh pipe with the original overlap set.
            jolt.pipe_.reset();
            throw;
        }
    }
    std::sort(events.begin(), events.end(), [](const Event& a, const Event& b) {
        return a.time_s != b.time_s ? a.time_s < b.time_s : a.bodies < b.bodies;
    });
    touching.swap(staged);
    return events;
}

} // namespace orbit::detail
