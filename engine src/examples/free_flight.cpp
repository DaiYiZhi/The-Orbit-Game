// Consumer of an installed SDK. No private headers, game, Jolt or scene files.
#include <orbit/engine.hpp>
#include <cmath>
#include <iomanip>
#include <iostream>

int main() {
    orbit::World world;
    orbit::BodySpec probe;
    probe.id = "sample";
    probe.inertial_mass_kg = 1000.;
    auto handles = world.spawn_many({probe});
    auto trial = orbit::World::fork(world.checkpoint());

    orbit::Force load;
    load.body_id = probe.id;
    load.duration_s = 100.;
    load.vector = {1000., 0., 0.};
    load.mass_kg = orbit::Polynomial{1000., -1., 0.};
    trial.schedule_many({load});
    trial.advance_to(100.);
    const auto state = trial.state();
    std::cout << std::setprecision(15) << state.ids.front()
              << " t=" << state.time_s << " s, mass=" << state.mass_kg.front()
              << " kg, vx=" << state.rows.front()[3] << " m/s\n";
    if (world.time_s() != 0. || state.mass_kg.front() != 900. ||
        std::abs(state.rows.front()[3] - 1000.*std::log(1000./900.)) > 1.e-9)
        return 1;
    world.remove_many(handles);
    world.advance_to(200.);
    return world.state().rows.empty() ? 0 : 1;
}
