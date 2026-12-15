#pragma once
#include <orbit/engine.hpp>
#include <functional>

namespace orbit_planner {
using orbit::Row;
using orbit::Vec3;

struct Arc { Vec3 leave, arrive; };
Arc lambert(Vec3 a, Vec3 b, Vec3 normal, double seconds, double mu);
// The components of a linearized correction are evaluated as one batch.
using Matrix = std::array<Row,6>;
Row correction(Matrix jacobian, Row residual, int dimension=6);

struct Request {
    orbit::WorldSpec environment;
    orbit::BodySpec craft;
    std::string origin, target;
    std::vector<std::string> via;
    double now{}, departure{}, flight{}, coverage{}, altitude{};
    double dry{}, exhaust{}, thrust{};
    bool optimize=true, capture=true, finite=false, auto_via=false;
};
struct Action {
    double time_s{}, duration_s{};
    Vec3 vector{};
};
struct Visit {
    std::string id;
    double time_s{}, radius_m{}, lead_s{};
};
struct Solution {
    std::vector<Action> commands;
    std::vector<Visit> visits;
    std::size_t candidates{};
};

// Estimates and shooting trials never alter the client world. This output is
// a draft. The caller must review on the original world's isolated Jolt branch.
Solution solve(const Request& request, const std::function<void()>& budget);
} // namespace orbit_planner
