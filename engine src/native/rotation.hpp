#pragma once

#include <orbit/engine.hpp>
#include <cstddef>

namespace orbit::detail {

struct AngularLoad {
    std::size_t slot;
    double start_s;
    Vec3 vector, rate;
    bool body_frame;
    // A point is measured from the fixed body COM. In this case the input
    // vector is the same inertial force already given to the orbit solver.
    std::optional<Vec3> point_m;
};

bool realizable_inertia(const Tensor&);
Vec3 rotate_vector(const Quaternion& q, const Vec3& body);
Vec3 angular_momentum(const Quaternion& q, const Tensor& inertia, const Vec3& omega);

struct Spin {
    Quaternion q;    // body to inertial, XYZW
    Vec3 momentum;   // inertial angular momentum about the COM
};

class RotationWindow {
    struct Node {
        double time;
        Spin spin;
    };
    struct Path {
        std::size_t slot;
        bool contact;
        Tensor inverse;
        std::vector<AngularLoad> loads;
        std::vector<Node> nodes;
    };
    std::vector<Path> paths_;
    friend class Rotation;
public:
    Quaternion orientation(std::size_t slot, double t) const;
    void add_edges(double start, double end, std::vector<double>& grid) const;
};

// Only bodies with an explicit constant inertia tensor occupy dynamic slots.
// The remaining bodies keep the closed-form angular velocity model.
class Rotation {
    struct Rotor {
        std::string id;
        std::size_t slot;
        bool contact;
        Tensor inverse;
        Spin spin;
    };
    std::vector<Rotor> rotors_;
public:
    Rotation() = default;
    Rotation(const std::vector<BodySpec>& bodies, std::size_t rails, double time);
    void rebind(const std::vector<BodySpec>& bodies, std::size_t rails, double time);
    RotationWindow advance(double begin, double stop, const std::vector<AngularLoad>& loads) const;
    void commit(RotationWindow&&) noexcept;
    void properties(State& state) const;
};

} // namespace orbit::detail
