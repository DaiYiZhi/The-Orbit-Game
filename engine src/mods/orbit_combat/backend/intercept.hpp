#pragma once
#include "geometry.hpp"

namespace combat {
// The actual flight session supplies epoch, ephemeris, origin and sources.
// Rail worlds own their kinematic rows. Never copy them as dynamic masses.
struct Environment {
    orbit::WorldSpec spec;
    std::vector<BodySpec> sources;
    double end=0.;
    std::vector<BodySpec> bodies(const State& state) const;
    orbit::WorldSpec interval(double start,double duration) const;
    double horizon(double now,double span=900.) const;
    const BodySpec& primary(const string& id) const;
};
struct Solution {
    bool valid=false;
    Vec3 aim{}, intercept{};
    double seconds=0., error_m=0., delta_v=0.;
};
// Each observation is scoped to one committed frame. Only ballistic
// trajectories are shared. Neither orders nor thrust schedules are visible.
struct Sight {
    string primary,target;
    Row muzzle;
    double speed;
};
struct Coast {
    double seconds;
    std::vector<Row> rows;
};
void propagate(const Environment&,const State&,std::vector<Coast>& samples);
std::vector<Solution> intercepts(const Environment&,const State&,const std::vector<Sight>&,double span=900.);
Solution intercept(const Environment&,const State&,const Sight&,double span=900.);
std::vector<std::optional<Vec3>> pursuit_arcs(const Environment&,const State&,const string& primary,
        const string& target,const Row& observed,const Row& from,double span,const std::vector<double>& times);
} // namespace combat
