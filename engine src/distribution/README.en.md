# OrbitEngine 1.0.4.0 for mod authors

`World::sample_ranges` reads contiguous catalog rows from the last accepted window. Each `SampleRange{time_s, first, count}` uses zero-based indices including Rail bodies. Positive counts must sum to at most 262144. Results are concatenated in request order. An empty list returns no rows. Invalid requests fail as a unit. Endpoints use the same pre-impulse value as `sample`.

[OrbitGame](mods/orbit_game/README.en.md) is the sample application in this source tree. The [complete game](https://github.com/DaiYiZhi/The-Orbit-Game/releases/latest) includes the separately maintained [combat extension](https://github.com/DaiYiZhi/OrbitCombat).

[简体中文](README.md) · [Build your first mod](docs/mod-development.md) · [Existing mods and their commands](mods/README.en.md) · [Viewer panel guide](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md)

OrbitEngine runs orbital and rigid-body simulations. A native controller can apply forces to a world, a Viewer panel can show the result, and a C++ application can own a complete session. Choose the smallest part that needs to change.

| What you want to build | Start here | How to load it |
|---|---|---|
| A range display or a new overlay | [A read-only panel in GDScript](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md) | `--frontend ID` |
| A force, torque or impulse controller | [Build and extend Breeze](docs/mod-development.md) | `--backend ID` |
| A control panel for a native controller | [Breeze on both sides](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/breeze/README.md) | `--backend ID --frontend ID` |
| A new scenario or ship for the flight game | [OrbitGame content and code](mods/orbit_game/README.en.md) | Load the updated `orbit_game` application |
| A different simulation with its own rules | [Application interface and session lifecycle](docs/application-mods.md) | `--application ID` |
| A transfer solver or a two-body docking experiment | [Orbit planner](mods/orbit_planner/README.en.md) or [constraints](mods/orbit_constraints/README.en.md) | Link a static C++ library |
| A custom local client | [Protocol for mod authors](docs/mod-protocol.md) | Connect to the local server |

## What to download

Use the [OrbitEngine SDK](https://github.com/DaiYiZhi/OrbitEngine/releases) for your platform. It includes the controller template, CMake files, public headers, libraries, the host, the server, Jolt and three native controllers. You can work entirely headless.

For a desktop panel, also unpack [OrbitViewer 0.10.0](https://github.com/DaiYiZhi/OrbitViewer/releases/tag/v0.10.0). This gives you Godot 4.6.1, the launcher, the workbench, three controller panels and the Breeze panel example. Keep the two installations in separate directories. To play without setting up a development environment, get [The Orbit Game](https://github.com/DaiYiZhi/The-Orbit-Game/releases/tag/v1.0.5.0).

The **source** release adds the optional application, controller and panel sources, sample levels, assets and two static extensions. Building the engine alone leaves those optional game components out of the SDK. [The module catalog](mods/README.en.md) maps source paths to installed paths.

## Build this repository

These commands are for a standalone OrbitEngine checkout or the standalone source archive. On Linux x86-64, use CMake 3.20+, Ninja, C99 and C++17 compilers, OpenSSL development headers and system threads. The source includes REBOUND and Jolt.

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 4
ctest --test-dir build --output-on-failure --no-tests=error
cmake --install build --prefix "$PWD/install"
export ORBIT_SDK="$PWD/install"
"$ORBIT_SDK/bin/orbit_mod_check" --json "$ORBIT_SDK/mods/sunlight"
```

For a Windows x64 cross-build, use an x86-64 POSIX MinGW-w64 toolchain with binutils on `PATH`, a fresh build directory and `-DCMAKE_TOOLCHAIN_FILE="$PWD/platform/mingw-x86_64.cmake"`. Build native modules for their target platform. C++ consumers must match the SDK toolchain and runtime.

## Where to make a change

| Layer | Contract | Implementation to read |
|---|---|---|
| External controller | [C ABI v1](include/orbit/mod.h) and [callback rules](docs/controller-api.md) | [Breeze](sdk/template/mod.cpp), [shared example code](mods/example.hpp) |
| Package inspection | [Manifest and checker](docs/controller-api.md#inspect-a-package) | [CMake helper](sdk/OrbitMod.cmake), [loader](host/loader.cpp), [checker](sdk_check/main.cpp) |
| Scheduling, receipts, checkpoints | [Host](include/orbit/host.hpp) | [Window transaction](host/host.cpp), [host tests](tests/host.cpp) |
| Session policy | [Application API](include/orbit/application.hpp) | [OrbitGame dispatcher](mods/orbit_game/backend/application.cpp) |
| Local transport | [Commands, frames and subscriptions](docs/mod-protocol.md) | [Server](server/main.cpp), [protocol tests](tests/protocol.cpp) |
| Direct physics embedding | [World](include/orbit/engine.hpp) | [Free-flight example](examples/free_flight.cpp), [world tests](tests/world.cpp) |

Use SI units, relative seconds and double precision for physics. In a full N-body world, each body with positive gravitational mass attracts other bodies. A Rail world uses a prescribed ephemeris. Its dynamic spacecraft have zero gravitational mass and a separate, positive inertial mass. Jolt reports actual contacts. Response policies such as docking belong to the application or an extension.

Only load trusted code. Native mods run with the privileges of the host process. Checking a manifest or a hash cannot establish the safety of its callbacks.

## Distribution

See the bundled [REBOUND license](third_party/rebound/LICENSE), [Jolt license](third_party/jolt/LICENSE) and [Earth and Moon texture credits](mods/data/resources/bodies/README.md). The tree includes local changes to REBOUND, including the IAS15 trajectory observer and independent integration entry point. The upstream licenses apply to their respective components. This distribution does not grant a separate open-source license for the remaining first-party code.
