#pragma once

// Optional input compiler. The engine consumes only SI vectors, mass curves
// and instantaneous jumps. Nothing in the core imports this extension.
#include <orbit/engine.hpp>

#include <algorithm>
#include <cmath>
#include <iterator>
#include <stdexcept>
#include <utility>

namespace orbit::propulsion {

inline constexpr double standard_gravity_m_s2 = 9.80665;
enum class Side { Left, Right };

struct ThrustKey {
    double elapsed_s{}, thrust_n{};
};

struct Burn {
    double start_s{}, isp_s{};
    Vec3 direction{};                   // Normalized once in the specified frame.
    std::vector<ThrustKey> thrust;       // Relative seconds, beginning at zero.
    Frame frame = Frame::Inertial;
    std::string reference_body_id{};
};

struct Kick {
    double start_s{}, isp_s{};
    Vec3 delta_v_m_s{};                  // Inertial.
};

using Maneuver = std::variant<Burn, Kick>;

class Plan {
public:
    Plan(std::string body_id, double dry_mass_kg, double fuel_mass_kg,
         std::vector<Maneuver> maneuvers = {})
        : id_(std::move(body_id)), dry_(dry_mass_kg), initial_(dry_mass_kg + fuel_mass_kg) {
        if (id_.empty() || !(dry_ > 0 && fuel_mass_kg >= 0 && std::isfinite(initial_)))
            throw std::invalid_argument("Invalid propulsion body or mass");
        compile(0., initial_, std::move(maneuvers));
    }

    const std::string& body_id() const noexcept { return id_; }
    double initial_mass_kg() const noexcept { return initial_; }
    const std::vector<Input>& inputs() const noexcept { return inputs_; }

    // Sample the compiled mass history at an absolute simulation epoch.
    // Left excludes a kick at t. Right includes it, even if a burn opens at t.
    double mass_at(double t, Side side = Side::Right) const {
        if (!(std::isfinite(t) && t >= 0.)) throw std::invalid_argument("Invalid mass epoch");
        const auto it = std::partition_point(inputs_.begin(), inputs_.end(), [&](const Input& input) {
            const double start = time(input);
            return start < t || (side == Side::Right && start == t);
        });
        if (it == inputs_.begin()) return initial_;
        const auto& input = *std::prev(it);
        if (const auto* burn = std::get_if<Force>(&input)) {
            const double elapsed = t >= burn->end_s()
                ? burn->duration_s : std::min(t - burn->start_s, burn->duration_s);
            return evaluate(*burn->mass_kg, elapsed);
        }
        return *std::get<Impulse>(input).mass_after_kg;
    }

    double fuel_at(double t, Side side = Side::Right) const {
        return mass_at(t, side) - dry_;
    }

    // Produce a candidate without touching a live world or the previous plan.
    // Submit candidate.suffix() via World::replace_at(id, t, ...). Keep the
    // candidate only after acceptance. An empty replacement cancels at t.
    Plan replace_at(double t, std::vector<Maneuver> maneuvers) const {
        const double inherited = mass_at(t, Side::Left);
        Plan candidate(*this);
        auto& commands = candidate.inputs_;
        const auto cut = std::lower_bound(commands.begin(), commands.end(), t,
            [](const Input& cmd, double at) { return time(cmd) < at; });
        commands.erase(cut, commands.end());
        if (!commands.empty()) {
            if (auto* f = std::get_if<Force>(&commands.back()); f && f->end_s() > t) {
                f->duration_s = t - f->start_s;
                f->cutoff_s = t;
            }
        }
        candidate.suffix_begin_ = commands.size();
        candidate.compile(t, inherited, std::move(maneuvers));
        return candidate;
    }

    std::vector<Input> suffix() const {
        return {inputs_.begin() + suffix_begin_, inputs_.end()};
    }

private:
    std::string id_;
    double dry_, initial_;
    std::vector<Input> inputs_;
    std::size_t suffix_begin_ = 0;

    template<class Variant>
    static double time(const Variant& action) {
        return std::visit([](const auto& a) { return a.start_s; }, action);
    }

    static double evaluate(const Polynomial& p, double dt) {
        return p[0] + dt * (p[1] + dt * p[2]);
    }

    static double exhaust(double isp_s) {
        const double speed = isp_s * standard_gravity_m_s2;
        if (!(speed > 0 && std::isfinite(speed))) throw std::invalid_argument("Invalid specific impulse");
        return speed;
    }

    void check_mass(double mass) const {
        if (!(mass >= dry_ && std::isfinite(mass))) throw std::invalid_argument("Insufficient propellant");
    }

    void compile(double start, double m, std::vector<Maneuver> actions) {
        for (const auto& a : actions)
            if (!(time(a) >= start && std::isfinite(time(a))))
                throw std::invalid_argument("Invalid maneuver epoch");
        // At a shared boundary settle the old force, then the kick, then
        // open the next force. This is the engine's mass history ordering.
        std::stable_sort(actions.begin(), actions.end(), [](const auto& a, const auto& b) {
            const double x = time(a), y = time(b);
            if (x != y) return x < y;
            return std::holds_alternative<Kick>(a) && std::holds_alternative<Burn>(b);
        });
        double last = start, last_kick = -1.;
        for (const auto& action : actions) {
            if (time(action) < last) throw std::invalid_argument("Overlapping propulsion intervals");
            if (const auto* kick = std::get_if<Kick>(&action)) {
                if (kick->start_s == last_kick) throw std::invalid_argument("Duplicate kick epoch");
                last = last_kick = kick->start_s;
                const auto& dv = kick->delta_v_m_s;
                const double speed = std::hypot(dv[0], dv[1], dv[2]);
                if (!std::isfinite(speed)) throw std::invalid_argument("Invalid velocity jump");
                m *= std::exp(-speed / exhaust(kick->isp_s));
                check_mass(m);
                inputs_.emplace_back(Impulse{id_, last, dv, m});
                continue;
            }
            const auto& burn = std::get<Burn>(action);
            const auto& d = burn.direction;
            const double norm = std::hypot(d[0], d[1], d[2]);
            const double ve = exhaust(burn.isp_s);
            if (!(norm > 0 && std::isfinite(norm)) || burn.thrust.size() < 2 ||
                burn.thrust.front().elapsed_s != 0.)
                throw std::invalid_argument("Invalid burn direction or curve");
            const bool absolute = burn.frame == Frame::Inertial || burn.frame == Frame::Body;
            if ((!absolute && burn.frame != Frame::RTN && burn.frame != Frame::VNB) ||
                absolute != burn.reference_body_id.empty() || burn.reference_body_id == id_)
                throw std::invalid_argument("Invalid burn frame or reference");
            last = burn.start_s;
            for (std::size_t i = 1; i < burn.thrust.size(); ++i) {
                const auto& a = burn.thrust[i-1];
                const auto& b = burn.thrust[i];
                const double end = burn.start_s + b.elapsed_s;
                const double duration = end - last;
                if (!(b.elapsed_s > a.elapsed_s && end > last && std::isfinite(end) &&
                      a.thrust_n >= 0 && b.thrust_n >= 0 && std::isfinite(a.thrust_n) &&
                      std::isfinite(b.thrust_n)))
                    throw std::invalid_argument("Invalid thrust key");
                const double slope = (b.thrust_n - a.thrust_n) / duration;
                Vec3 vector, rate;
                for (int j = 0; j < 3; ++j) {
                    vector[j] = d[j] / norm * a.thrust_n;
                    rate[j] = d[j] / norm * slope;
                }
                // Integrate dm/dt = -(T0 + slope*t) / ve once per segment.
                // Numerical substeps may retry without mutating any balance.
                const Polynomial curve{m, -a.thrust_n / ve, -.5 * slope / ve};
                m = evaluate(curve, duration);
                check_mass(m);
                inputs_.emplace_back(Force{id_, last, duration, vector, rate, curve,
                                           burn.frame, burn.reference_body_id, false, end});
                last = end;
            }
        }
    }
};

} // namespace orbit::propulsion
