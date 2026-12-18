# Native controller reference

[First mod tutorial](mod-development.md) · [Built-in commands](../mods/README.en.md) · [Host header](../include/orbit/host.hpp) · [C header](../include/orbit/mod.h) · [简体中文](host.md)

Use a controller for physics inputs that recur on a simulation clock. Use a [front end](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md) to display data. An [application](application-mods.md) owns session rules, such as which operations a user may perform or which plan is confirmed.

## From manifest to instance

The launcher selects trusted package directories before a client connects. `Host::load` accepts up to 64 directories once per host. Include every dependency explicitly. The loader validates the graph, loads dependencies before their dependents and resolves ties in ID order. Each world gets a separate instance. There is no process isolation for a native controller.

The [Breeze manifest](../sdk/template/mod.json) is a complete example.

```json
{
  "id": "breeze",
  "version": "1.0.0",
  "host_api": 1,
  "state_version": 1,
  "backend": {
    "linux-x86_64": "backend/linux-x86_64/libbreeze.so",
    "windows-x86_64": "backend/windows-x86_64/breeze.dll"
  },
  "dependencies": [],
  "requires": ["state.relative.v1", "force.schedule.v1"],
  "requests": ["world.read", "force.add"],
  "commands": ["breeze.set", "breeze.stop", "breeze.status"],
  "clock": {"period_s": 0.25},
  "prediction": "simulate"
}
```

| Field | Contract |
|---|---|
| `id` | Match the package directory and the ID in the exported table. Start with a lowercase ASCII letter. The remaining characters can be lowercase letters, digits, `_`, `-` or `.`. Avoid consecutive or trailing dots. The limit is 96 bytes, including the prefix for a qualified command. |
| `version` | Three numeric components, such as `1.0.0`. This describes the package. |
| `host_api` | Use `1` for the C controller ABI. |
| `state_version` | Positive uint32 matching the exported table. Increment it when the saved byte layout changes. |
| `backend` | Declare the exact relative path for the current platform. Cross-platform manifests can list both targets. Supply each target's actual library in that target's distribution. |
| `dependencies` | Other native controller IDs the host must load first. |
| `requires` | Named services the host must supply. A front-end manifest uses the same key for a different purpose, listing active backend IDs. |
| `requests` | Capabilities needed to read the world or emit specific inputs. |
| `commands` | Every public command with its package prefix. The callback receives just the local verb. |
| `clock.period_s` | Simulation seconds between control updates, from 0.00001 through 1,000,000,000. |
| `prediction` | The supported policy is `simulate`. A controller can optionally report when it is passive. |

An ordinary manifest is at most 64 KiB. Use regular files and the platform directory layout above. The native loader checks the selected library, including a 512 MiB size limit.

## Capabilities and services

| Service | Capability | Data available or permitted |
|---|---|---|
| `state.relative.v1` | `world.read` | Committed Cartesian rows and body identities |
| `state.attitude.v1` | `world.read` | Body-to-world orientation and body angular velocity |
| `state.rotation.v1` | `world.read` | Extended view of the current inertia tensor, torque and rate limits, and response delay |
| `force.schedule.v1` | `force.add` | Inertial force in newtons |
| `torque.schedule.v1` | `torque.add` | Body-axis torque in N·m |
| `impulse.schedule.v1` | `impulse.add` | Inertial velocity jump in m/s |
| `mass.schedule.v1` | `mass.write` | Mass associated with a force or an impulse |

Without `world.read` the host supplies a zero-length body array. Only read the extended `OrbitModRotationView` if your controller negotiated `state.rotation.v1`. Match its `rotations` array to `base.bodies` by index. The base ABI and body stride stay unchanged.

**SDK 1.0.3.0 caveat.** The [host loader](../host/loader.cpp) recognizes `state.rotation.v1`. The service list in the shipped [`orbit_add_mod` helper](../sdk/OrbitMod.cmake) accepts `state.relative.v1` and `state.attitude.v1` but omits `state.rotation.v1`. Copying the attitude manifest into that helper therefore fails during configuration. If you need this service, follow the explicit module target in the [engine CMake project](../CMakeLists.txt). Keep the service declaration and use a matching host. Never cast an unnegotiated view.

## CMake and binary entry point

For an ordinary controller, `orbit_add_mod` creates a C++17 module target, links `orbit::mod_api`, defines `ORBIT_BUILD_MOD`, sets the binary name and stages the manifest. The template also links its separate smoke-test program to `orbit::host`.

```cmake
cmake_minimum_required(VERSION 3.20)
project(example_controller LANGUAGES CXX)
find_package(orbit_engine 1.0.3.0 EXACT CONFIG REQUIRED COMPONENTS engine host sdk)
orbit_add_mod(breeze MANIFEST mod.json SOURCES mod.cpp)
```

Add `FRONTEND frontend` to install a matching panel from a source directory. The helper checks its ID, API 1, `main.gd` entry and `requires` list. The generated CMake package provides `orbit_engine_PLATFORM`, `orbit_engine_VERSION` and `orbit_engine_TEMPLATE_DIR`.

Export `orbit_mod_get_api(uint32_t abi_version, uint32_t api_size)` with C linkage and `ORBIT_MOD_EXPORT`. Return a pointer to a table with static lifetime only if the ABI and table size are compatible. Set the table's ID, state version, structure size and every callback. See the [actual export](../sdk/template/mod.cpp). Catch exceptions inside the library. Callbacks use `ORBIT_MOD_OK`, `ORBIT_MOD_INVALID` and `ORBIT_MOD_FAILED`. Borrowed UTF-8 strings, arrays, contexts and callbacks expire when the call returns. Allocate and release instance memory on the same side of the ABI.

## Callback sequence

| Stage | What a controller does | What the host checks |
|---|---|---|
| `create` | Allocate private state with deterministic defaults. | The instance must exist and immediately support `save`. |
| `command` | Validate the local verb, argument count, target and arguments. Write results to the supplied buffer. | The handle belongs to this world and generation, the verb is registered and the output fits. |
| `on_control` | Read the committed view once. Emit the full set of new inputs for this source in the granted window. | Channel uniqueness, times, permissions, finite values, body identity and mass ownership. |
| `after_commit` | Consume ordered events and update only reversible internal state. | All controllers must accept their receipts and serialize successfully before the window becomes final. |
| `save` and `restore` | Encode all state needed to replay the same commands and inputs. | A failed operation restores the last accepted image. An unrecoverable restore faults the host. |
| `destroy` | Release resources owned by this world instance. | The library stays loaded while its instances and checkpoint images need it. |

The host owns the control clock. IAS15 may evaluate a trial step repeatedly. Schedule a force once per granted interval instead of advancing controller state on every integral evaluation.

### Commands

`Host::command("breeze", "set", handle, {4.})` calls `breeze.set`. Target by world, ID and generation. When a world forks or recreates a body, get a fresh handle. Direct calls accept up to 256 finite input numbers and 256 result numbers. The local WebSocket interface limits command arguments to 64.

- `status` must leave the serialized state byte-for-byte unchanged. Use this for observations. Respect `OrbitModResult::capacity` and set `count`.
- `preview` may keep a proposal in private state. Keep actual outputs unchanged until the user explicitly confirms.
- Other successful verbs restart this controller's clock at the current time and update the host revision. If a command fails, the host restores the previous accepted state.
- `Host::disable(id)` removes the instance and revokes its outstanding input. Disable dependents first. A new host is required to reload a disabled backend.

### What to emit

An `OrbitModInput` identifies the target by `body_id` and `generation`. Choose a stable channel name such as `wind`. The host injects the producer identity. A single callback may emit at most one input for a given body and channel. Channels allow unrelated forces and torques to coexist. A new control batch replaces this source's previous outputs. Reissue everything that should continue.

For every input, `view.time_s <= start_s < view.next_s` and `end_s <= view.next_s`. Forces and torques have positive duration. Impulses use equal start and end times. The total pending output budget is 65,536 rows. Treat any failed `emit` as failure of the entire batch.

| Kind | `vector[3]` | Optional mass |
|---|---|---|
| `ORBIT_MOD_FORCE` | Fixed inertial XYZ force in N | `mass_kg = {a,b,c}` gives `a + bτ + cτ²` in kg with τ in seconds since this input's start. |
| `ORBIT_MOD_TORQUE` | Body-axis torque in N·m | Disallowed. The target needs rotational dynamics. |
| `ORBIT_MOD_IMPULSE` | Instantaneous inertial Δv in m/s | `mass_kg[0]` is the mass immediately after the jump. |

Set `has_mass` only when writing mass. Only one source may prescribe a body's mass for a given interval. Continuous mass laws must start at the accepted mass and remain finite and positive. Rail background bodies are kinematic. Bodies with positive gravitational mass have fixed mass. An application using the C++ API can express additional force frames and application points. The v1 controller writer has the three input forms above.

### Save, restore and branch

For `save(instance, nullptr, 0, &size)` return the exact number of bytes required. The upper limit is 1 MiB per instance. Serialize IDs, generations, counters, active parameters, random number state and any other information that changes future behavior. Avoid object padding, pointers and unordered iteration. Validate the whole image into temporary state before accepting it. [Breeze](../sdk/template/mod.cpp) uses explicit fields. The [built-in controllers](../mods/example.hpp) share a deterministic multi-target serializer.

`after_commit` runs inside the transaction. A later controller can still reject it. Delay external writes, sounds and network notifications until the host call succeeds. External consumers can read `events(after)` and call `discard_events_through(sequence)` once they have consumed the data. The host also respects the controller cursor. A fork starts a fresh external journal while retaining the controller receipt sequence.

### Passive operation and prediction

A controller can export `extern "C" ORBIT_MOD_EXPORT bool orbit_mod_passive_v1(const void*)`. Return true only when skipped callbacks cannot change future physical behavior, including delayed or scheduled work. A missing query keeps normal control scheduling. The host checks every controller and the validity of outstanding inputs. When the last active control stops, the host can revoke residual output immediately.

Use `Host::fork` and `advance_to` when you need exact controller state and callback counts. `fork_forecast` can omit proven passive controllers. `coast_to` can skip empty receipts while still delivering real events. For display sampling and contact policies, see [application forecasts](application-mods.md#forecast-branches).

## Inspect a package

Run these from the SDK root. Include each dependency once. Paths starting with a hyphen can follow `--`.

```sh
./bin/orbit_mod_check --manifest-only ./mods/attitude
./bin/orbit_mod_check --json ./mods/sunlight ./mods/attitude ./mods/propulsion
```

The checker loads no executable code. Manifest-only mode checks the selected platform declaration and dependency order. Full inspection also hashes the raw manifest bytes, one NUL byte and the selected library bytes in that order. Whitespace and line endings affect the result. Paths, dependencies and resources are outside this digest. Verify the release archive separately.

The JSON schema is `orbit.controller-check.v1`. Read `controllers` on success or `error` on failure. `package_sha256` is null in manifest-only mode. Exit codes are 0 for success, 1 for validation failure and 2 for usage errors. Only a real load and exercise checks the exported table, runtime dependencies and callbacks.

The matching C++ entry points are `Host::inspect_controllers(paths, manifest_only)` and `host.controllers()`. Returned `ControllerInfo` values own their metadata. See [loader tests](../tests/loader.cpp), [host tests](../tests/host.cpp) and [checker tests](../sdk_check/test.cpp) for error cases.
