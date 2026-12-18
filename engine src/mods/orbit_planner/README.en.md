# Use and extend the orbit planner

[简体中文](README.md) · [Public API](mission.hpp) · [Relative motion](relative.hpp) · [Analytic examples](test.cpp) · [Mod catalog](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.en.md)

`orbit_planner` is a C++17 static library linked against `orbit::engine` and system threads. It proposes transfer arcs and timed actions. Your application supplies the trajectory review, fuel rules, contact scope and execution authorization. A successful solve alone never schedules a maneuver.

## First transfer

From the OrbitEngine source root on Linux, set `ORBIT_SDK` to the installed SDK prefix.

```sh
cmake -S mods/orbit_planner -B build/planner -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build/planner --parallel 4
ctest --test-dir build/planner -R '^orbit_planner$' --output-on-failure
```

For an existing consumer call `find_package(orbit_engine 1.0.2.0 CONFIG REQUIRED COMPONENTS engine)`, add `add_subdirectory(mods/orbit_planner)` and link your executable to `orbit_planner`. The following example needs no ephemeris. It constructs a circular quarter orbit of radius 1 m and gravitational parameter 1 m³/s².

```cpp
#include <mission.hpp>
#include <cmath>
#include <iostream>

int main() {
    auto arc = orbit_planner::lambert({1.,0.,0.}, {0.,1.,0.}, {0.,0.,1.},
                                      std::acos(-1.) / 2., 1.);
    std::cout << arc.leave[1] << " " << arc.arrive[0] << "\n";
    return std::abs(arc.leave[1] - 1.) < 1.e-8 &&
           std::abs(arc.arrive[0] + 1.) < 1.e-8 ? 0 : 1;
}
```

Expect `1 -1`. Initial velocity points along +Y. Final velocity points along −X. The normal defines positive angular momentum. This example checks units and direction before adding moving targets, finite burns or flybys.

## Request several Lambert branches

`solve_lambert` uses SI positions, a reference normal, elapsed seconds and the central gravitational parameter. `lambert` is a convenience call for a prograde zero-revolution solution. In a real mission supply vectors in the same inertial frame relative to the chosen center.

```cpp
orbit_planner::LambertOptions options;
options.min_revs = 1;
options.max_revs = 4;
options.retrograde = true;     // prograde is already enabled
options.minimum_radius_m = radius_m + clearance_m;
auto arcs = orbit_planner::solve_lambert(r1, r2, normal, elapsed_s, mu, options);
```

Each `Arc` contains departure and arrival velocities, time residual, periapsis radius, minimum radius **on the traversed arc** and branch metadata. Revolutions count complete turns in addition to the oriented endpoint angle. Waiting in the parking orbit is separate. A 90° arc with one full revolution sweeps 450°.

[lambert.cpp](lambert.cpp) implements Izzo's nondimensional time-of-flight formulation. The two multi-revolution roots lie on opposite sides of its minimum. At tangency there is one solution. An omitted maximum lets time and geometry bound the search. Opposition uses the supplied normal. A same-direction collinear return needs separate handling, for example the phasing seeds in [relative.cpp](relative.cpp). See [Izzo, Revisiting Lambert’s problem](https://doi.org/10.1007/s10569-014-9587-y).

## From candidate to executable proposal

| Stage | Input and output | Code to inspect |
|---|---|---|
| Geometry | Circular, phasing, plane-crossing, close-range drift and Clohessy–Wiltshire seeds | [relative.hpp](relative.hpp) |
| Route search | Validated Rail environment, ship, origin, destination, time window, flyby options, engine parameters and budget → candidate legs | [planner.cpp](planner.cpp) |
| Trajectory correction | Independent IAS15 trials adjust the arrival position, periapsis and optional capture speed. | [planner.cpp](planner.cpp) |
| Burn timing | Place a rated burn on an absolute epoch without rounding its duration below the physical minimum. | [burn_interval.hpp](burn_interval.hpp) |
| Continuous thrust | Fit a direct boost and braking sequence with one thrust reversal. | [torch.cpp](torch.cpp) |
| Review and publication | Check the candidate in a private branch, return the reviewed result and request explicit user confirmation. | [OrbitGame plans](../orbit_game/backend/plans.cpp) |

Use `solve(request, budget, state_at, review)` for a serial search. Set `environment`, `craft`, `origin`, `target`, `now`, `departure`, `flight`, `coverage`, `altitude`, `dry`, `exhaust` and `thrust` from one consistent state. Times use seconds, altitude uses meters, exhaust velocity uses m/s and thrust uses newtons. `Solution.commands` contains timed actions. `visits` carries encounter times, branches and estimates. Copy any state needed after the call.

- A `Checkpoint` callback is a cooperative cancellation or deadline check. Invoke it inside long reviews. Reject a single invalid route with `std::invalid_argument`. Let cancellation and timeouts propagate as separate failures.
- `DepartureState` propagates the real departure state through already chosen actions. `Request.replay` can use the same observation schedule as final review. Keep branch identity local to that trial.
- `Review` should independently check the actual winding, arrival tolerances, mass budget and requested contact set. Use a fresh proposal when time, ship generation, thrust or input history changes.

### Search controls

- `wait` counts seconds after the first allowed departure. `min_flight` and `max_flight` constrain travel time. `max_dv` is in m/s and `reserve` in kg. Include corrections and optional braking in the budget.
- `search.arcs` controls direction, revolutions and roots. `density` controls temporal sampling. `results` counts desired outputs. `continuous` lets search continue after finding enough results. Objectives include Δv, earliest arrival, shortest travel and a balanced score.
- For automatic assists set `auto_via`, `assists.center` and the eligible `assists.bodies`. OrbitGame supports zero through six stops. The default is one through two. Zero minimum admits a direct alternative. `beam_width` bounds retained intermediate alternatives independently of result count.
- `match_flyby` estimates whether gravity alone can supply the turn. The game's lower radius includes clearance, the craft and a review margin. Later legs can compare correction positions at 12%, 20%, 38%, 60% and 82%. An estimated turn still needs integration. Discrete sampling can miss a valid branch.
- For a torch transfer set `torch=true` and provide either `flight` with `burn_duration_s` and `brake_duration_s`, or one of `thrust_n` and `acceleration_m_s2` with `flight` as the maximum duration. Automatic reversal treats the inertial thrust vector as changing direction. Include body turn time separately if your own model requires it.

### Parallel review

Use `solve_parallel` only when the application can isolate each review world. The coordinator screens candidates. Each worker invokes its supplied `Shooter` once, synchronously, and returns a `Publish` callback. The coordinator publishes in candidate order. Never keep references to the shooter, the worker's checkpoint or local scratch data. Deadline checks may run concurrently. Workers finish before the call returns.

OrbitGame's automatic route search uses half the logical CPU count, clamped to 1–8 workers. Explicit settings are 1–16 and limited by available work and cores. This controls **candidate review**. `WorldSpec::gravity_threads` controls **integration within a world**. Avoid creating a full integration pool for every small trial. Serial `solve` and torch search remain serial.

## When changing the solver

Start with [test.cpp](test.cpp). It covers the analytic quarter and long arcs, small angles at large radii, multi-revolution roots, flyby constraints and burn timing at large epochs. Add a case for both an admissible and a rejected candidate. For mission-level changes, follow [the application example](../orbit_game/README.en.md) through preview, review and execution. The standalone planner target does not build the combined game's journey driver.
