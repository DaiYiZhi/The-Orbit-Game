# Extend the two-body docking model

[简体中文](README.md) · [Public interface](orbit_constraints.hpp) · [Response implementation](orbit_constraints.cpp) · [Examples and checks](tests.cpp) · [Mod catalog](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.en.md)

`orbit_constraints` is a C++17 static library. It models two freely drifting, constant-mass rigid bodies. It asks OrbitEngine and Jolt for contacts, applies a local impact or locks the pair, then reconstructs the original members' states. OrbitGame uses this extension for its dedicated docking exercise. No `--backend orbit_constraints` package exists.

## Build it independently

From the standalone OrbitEngine source root, set `ORBIT_SDK` to your installed SDK. The following commands are for Linux.

```sh
cmake -S mods/orbit_constraints -B build/constraints -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK" \
  -DORBIT_JOLT_EXECUTABLE="$ORBIT_SDK/bin/JoltConsumer"
cmake --build build/constraints --parallel 4
ctest --test-dir build/constraints -R '^orbit_constraints$' --output-on-failure
```

To embed it in a CMake project, set up your own executable, use `find_package(orbit_engine 1.0.1.0 CONFIG REQUIRED COMPONENTS engine)`, add the source directory with `add_subdirectory(mods/orbit_constraints)` and link your target to `orbit_constraints`. The public dependency is `orbit::engine`. The contact worker is a runtime executable.

## Compare bounce and capture

The test fixture in [tests.cpp](tests.cpp) uses the same geometry as this example. Save as a C++ source file in your consumer project. Pass the path to `JoltConsumer` as its only argument.

```cpp
#include <orbit_constraints.hpp>
#include <cmath>
#include <iostream>

using namespace orbit;
using namespace orbit::constraints;

Member craft(const char* id, double sign) {
    BodySpec b;
    b.id = id;
    b.inertial_mass_kg = 1000.;
    b.radius_m = 2.;
    b.position_m = {-4.25 * sign, 0., 0.};
    b.velocity_m_s = {.1 * sign, 0., 0.};
    b.orientation_xyzw = {0., -sign * std::sqrt(.5), 0., std::sqrt(.5)};
    b.inertia_kg_m2 = Tensor{1600., 1600., 1600., 0., 0., 0.};
    return {b, {{"hull", {}, 2., false}, {"port", {0.,0.,-3.}, .25, true}}};
}

int main(int argc, char** argv) {
    if (argc != 2) return 2;
    WorldSpec spec;
    spec.contacts = true;
    spec.jolt_executable = argv[1];
    Rig free_pair(craft("left", 1.), craft("right", -1.));
    auto armed = free_pair;
    armed.set_armed(true);
    auto a = free_pair.advance_to(12., spec);
    auto b = armed.advance_to(12., spec);
    if (a.size() != 1 || b.size() != 1 || a[0].locked || !armed.locked()) return 1;
    std::cout << a[0].time_s << " s, " << a[0].impulse_ns << " N s\n";
    armed.separate(.2);
    armed.advance_to(14., spec);
    return armed.locked() ? 1 : 0;
}
```

The initial port centers are 2.5 m apart. Subtract the two 0.25 m radii to obtain a 2 m gap. At a closing speed of 0.2 m/s, expect first contact near 10 s. With restitution 0.5 the unarmed pair receives a 150 N·s normal impulse and separates at 0.1 m/s. The armed pair locks because the ports face one another and the speed limits are met. `separate(.2)` supplies energy through a pair of impulses.

## Inputs, outputs and limits

| Object | Contract |
|---|---|
| `Member` | One `BodySpec` with positive inertial mass, zero gravity mass, a constant positive-definite inertia tensor and 1–128 local spheres. No mass stages. |
| `Sphere` | Local center in meters relative to the center of mass, positive radius and a shape ID. A port points along local −Z. Both contacting spheres must be ports to permit capture. |
| `Policy` | Defaults are restitution 0.5, friction 0, maximum closing speed 0.25 m/s, lateral speed 0.025 m/s and angular error 0.05 rad. |
| `advance_to(target_s, spec)` | Absolute simulation time. One call advances at most 3,600 s and accepts up to 64 impacts. A failing command leaves the original rig unchanged. |
| `Hit` | Event time, shape IDs, closing speed, lock result and normal impulse for a bounce. |
| `bodies()`, `center_m(index, shape_id)`, `totals()` | Original member identities and poses, world-space sphere centers, mass, linear momentum, angular momentum about the inertial origin and kinetic energy. |

### Where to change behavior

1. **New approach policy.** Adjust `Policy` and the lock check in `Rig::resolve`. Keep authorization separate from geometric eligibility. Check just above and below each limit with an armed and an unarmed pair.
2. **Off-center impact.** Contact velocity includes the rotational contribution at the shared point. Friction and the normal impulse are coupled. Check for a second closing impulse at the same instant as well as linear and angular momentum conservation. A dissipative impact should not create kinetic energy.
3. **A different docking shape.** Change the member's local sphere set. Include spin and unequal masses in your cases. Jolt supplies the contact time. Treat tiny deviations in floating-point shape casts as numerical error.
4. **Lock and release.** The joined inertia includes rotated member tensors and parallel-axis terms. Preserve total angular momentum and reconstruct both velocities after propagation. Keep the release command distinct from a clock step.

Use an isolated, local meter-scale setup with initially separated bodies. The model excludes self-gravity, external forcing, third bodies, persistent stacks, penetration repair and arbitrary joint networks. Simultaneous contacts are handled in order, so results can depend on that order. For orbital motion and ordinary contacts, use the main host.
