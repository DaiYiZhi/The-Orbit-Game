#pragma once
#include <orbit/engine.hpp>

#include <array>
#include <cstddef>
#include <string>
#include <vector>

namespace orbit::constraints {

struct Sphere {
    std::string id;
    Vec3 center_m{}; // body-local offset from the COM
    double radius_m{};
    bool port{};     // outward direction is local -Z
};

struct Member {
    BodySpec body;
    std::vector<Sphere> shapes;
};

struct Policy {
    double restitution = .5;      // [0,1]
    double friction = 0.;         // Coulomb coefficient
    double max_closing_m_s = .25;
    double max_lateral_m_s = .025;
    double max_angle_rad = .05;   // each outward direction vs contact normal
};

struct Hit {
    double time_s{};
    std::string first_shape, second_shape;
    bool locked{};
    double closing_m_s{}, impulse_ns{}; // normal impulse for unlocked bounce
};

struct Totals {
    double mass_kg{};
    Vec3 momentum_kg_m_s{}, angular_momentum_kg_m2_s{}; // about the inertial origin
    double kinetic_j{};
};

// A local, isolated pair of unforced constant-mass members. A copy is an
// independent checkpoint. All motion and contact queries pass through World.
class Rig {
public:
    Rig(Member first, Member second, Policy policy = {}, double time_s = 0.);
    static Rig exercise(bool armed = false, double restitution = .5);

    double time_s() const noexcept { return time_; }
    bool locked() const noexcept { return locked_; }
    bool armed() const noexcept { return armed_; }
    void set_armed(bool enabled);
    void separate(double relative_speed_m_s = .2);
    std::vector<Hit> advance_to(double target_s, const WorldSpec& spec);

    std::vector<BodySpec> bodies() const;
    const std::vector<Sphere>& shapes(std::size_t index) const { return members_.at(index).shapes; }
    Vec3 center_m(std::size_t index, const std::string& shape_id) const;
    Totals totals() const;

private:
    std::array<Member, 2> members_;
    Policy policy_;
    double time_{};
    bool locked_{}, armed_{};
    std::array<std::size_t, 2> joint_{};
    void coast(double end);
    void project_joint(double end);
    bool resolve(std::size_t first, std::size_t second, Hit& hit);
    std::vector<Hit> simulate(double target, const WorldSpec& spec);
};

} // namespace orbit::constraints
