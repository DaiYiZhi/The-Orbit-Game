#pragma once

#include "plans.hpp"

namespace orbit_game {

// Display samples are deliberately unrelated to Proposal and Status. Nothing
// on this path can authorize, schedule or alter a maneuver in the live host.
struct SketchPoint {
    double time;
    orbit::Row craft, primary, reference;
};

struct SketchResult {
    std::uint64_t serial{};
    bool ready=false, isolated=false;
    std::vector<SketchPoint> points;
};

class Sketch {
public:
    Sketch();
    ~Sketch();
    Sketch(const Sketch&)=delete;
    Sketch& operator=(const Sketch&)=delete;

    std::uint64_t submit(const orbit::Host&, const orbit::WorldSpec&, const Planner&, const Craft&,
                         const std::string& reference, const std::string& selected,
                         std::vector<Node>, double boundary, double end, Forecast::Sampler);
    SketchResult poll(const orbit::Host&, double serial) const;
    void cancel();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace orbit_game
