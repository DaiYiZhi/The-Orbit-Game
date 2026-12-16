#pragma once

#include <orbit/engine.hpp>
#include <cstddef>

namespace orbit::detail {

struct Interval;
struct MassCurve {
    std::size_t slot;
    double epoch, duration, stop;
    Polynomial curve;
    std::vector<double> edges;
    double at(double time) const;
};

struct AngularLoad {
    std::size_t slot;
    double start_s;
    Vec3 vector, rate;
    bool body_frame;
    // The same net force is also integrated exactly once by IAS15.
    std::optional<Vec3> point_m;
    bool mounted = false;
};

bool realizable_inertia(const Tensor&);
Vec3 rotate_vector(const Quaternion& q, const Vec3& body);
Vec3 angular_momentum(const Quaternion& q, const Tensor& inertia, const Vec3& omega);

struct Spin {
    Quaternion q;    // body to inertial, XYZW
    // Fixed tensor: inertial L. Co-rotating mass flow: body omega, which
    // stays continuous across mass jumps even when L changes abruptly.
    Vec3 angular;
};

// Borrowed from the current immutable layout and interval until commit.
struct RotationLaw {
    Tensor inverse;
    const BodySpec* profile = nullptr;
    const MassCurve* curve = nullptr;
    double mass = 0.;
    double mass_at(double t) const { return curve ? curve->at(t) : mass; }
};

class RotationWindow {
    struct Node {
        double time;
        Spin spin;
    };
    struct Path {
        std::size_t slot;
        bool contact;
        RotationLaw law;
        std::vector<AngularLoad> loads;
        std::vector<Node> nodes;
    };
    std::vector<Path> paths_;
    friend class Rotation;
public:
    Quaternion orientation(std::size_t slot, double t) const;
    void truncate(double stop);
    void add_edges(double start, double end, std::vector<double>& grid) const;
};

// Only bodies that opt into rotational dynamics occupy dynamic slots.
// The remaining bodies keep the closed-form angular velocity model.
class Rotation {
    struct Rotor {
        std::string id;
        std::size_t slot;
        bool contact;
        bool staged;
        Tensor inverse;
        Spin spin;
    };
    std::vector<Rotor> rotors_;
public:
    Rotation() = default;
    Rotation(const std::vector<BodySpec>& bodies, std::size_t rails, double time);
    void rebind(const std::vector<BodySpec>& bodies, std::size_t rails, double time);
    RotationWindow advance(double begin, double stop, const Interval& interval,
                           const std::vector<BodySpec>& bodies) const;
    void commit(RotationWindow&&) noexcept;
    void properties(State& state) const;
};

} // namespace orbit::detail
