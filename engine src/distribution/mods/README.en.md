# Built-in mods and static extensions

[English home](../README.en.md) · [Native controller tutorial](../docs/mod-development.md) · [Panel catalog](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/built-in-mods.md) · [简体中文](README.md)

Use the command-line examples from the Viewer root. Set `ORBIT_SDK` to the SDK installation prefix. On Windows use `.\orbit.exe` with the equivalent PowerShell path variable. The first command uses the standard sandbox profile. The second selects only the workbench and attitude controller with its panel.

```sh
./orbit --engine "$ORBIT_SDK" --sandbox
./orbit --engine "$ORBIT_SDK" --frontend workbench --backend attitude --frontend attitude
```

Explicit selections replace the default profile. Each native package lives in `mods/<id>/` under the Viewer or SDK root. Viewer-local backends take precedence. Front ends load exclusively from `frontend/mods/<id>/frontend/` under the Viewer root. The SDK includes the native controllers. The Viewer ships the workbench and their panels. OrbitGame and Breeze are separate installs.

| ID | Kind and purpose | Source | Control period |
|---|---|---|---|
| `attitude` | Body-axis torque to track an orientation | [Native](attitude/mod.cpp) · [Manifest](attitude/mod.json) · [Panel](attitude/frontend/main.gd) | 0.05 s |
| `propulsion` | Preview, confirmation and fuel-limited thrust | [Native](propulsion/mod.cpp) · [Manifest](propulsion/mod.json) · [Panel](propulsion/frontend/main.gd) | 1 s |
| `sunlight` | Radiation pressure or constant inertial force | [Native](sunlight/mod.cpp) · [Manifest](sunlight/mod.json) · [Panel](sunlight/frontend/main.gd) | 1 s |
| `workbench` | Front end for the sandbox | [Panel](workbench/frontend/main.gd) · [Overlay](workbench/frontend/overlay.gd) | Snapshots |
| `breeze` | Single-target example controller and panel | [Native](../sdk/template/mod.cpp) · [Manifest](../sdk/template/mod.json) · [Panel](../sdk/template/frontend/main.gd) | 0.25 s |
| `orbit_game` | Application that owns a flight session | [Backend](orbit_game/backend/application.cpp) · [Front end](orbit_game/frontend/main.gd) · [Guide](orbit_game/README.en.md) | Application clock |
| `orbit_constraints` | Static library for two-body docking | [Interface](orbit_constraints/orbit_constraints.hpp) · [Guide](orbit_constraints/README.en.md) | Caller advances the rig |
| `orbit_planner` | Static library for transfers and flybys | [Interface](orbit_planner/mission.hpp) · [Guide](orbit_planner/README.en.md) | Caller requests a solve |

## Native controllers

Each built-in controller uses [the shared multi-body implementation](example.hpp). It stores independent settings by body ID and generation. `status []` returns `[active, control_calls, receipt_calls]`. Only `active` is per target. Both counts belong to the entire instance. They count calls to the controller's control and receipt callbacks.

A command such as `host.command("sunlight","force",h,{4.,0.,0.})` specifies a controller ID, a local verb, a current handle and SI arguments. A panel uses `api.mod_command("sunlight","force",api.selected,[4.0,0.0,0.0])` for the same operation. The declared name in the manifest and catalog is `sunlight.force`.

### Attitude

| Verb and arguments | Behavior |
|---|---|
| `hold [x,y,z,w]` | Track a body-to-world quaternion. The controller computes angular acceleration, multiplies by the current inertia tensor and compensates for gyroscopic torque. |
| `hold [x,y,z,w,kp,kd]` | Use nonnegative explicit gains in a torque-based PD controller. |
| `stop []` | Release the target. Existing angular velocity remains. |

The body needs a constant positive-definite inertia tensor or a complete mass profile followed by `enable_profile_rotation()`. The allowed quaternion norm error is 10⁻⁹. The shortest-arc controller respects the host's `set_rotation_limits` torque envelope, commanded rates and activation delay. Changing an active target does not restart its delay. Zero ratings mean unspecified limits.

The [manifest](attitude/mod.json) uses state version 2 and negotiates `state.rotation.v1`. Read the [SDK helper caveat](../docs/controller-api.md#capabilities-and-services) before making an external variant. Keep quaternion conversion and display in the panel, and torque limiting in `Attitude::step`. Test a non-diagonal inertia tensor and a retarget during the initial delay.

### Propulsion

| Verb and arguments | Behavior |
|---|---|
| `preview [Fx,Fy,Fz,Isp,dry_kg,duration_s]` | Compute the mass budget for an inertial force in newtons at the given specific impulse in seconds. Return `[token, predicted_final_mass_kg]`. |
| `confirm [token,1]` | Arm the exact proposal after explicit approval, at unchanged time, mass and revision. The token is consumed. |
| `stop []` | Cancel the stored token and stop the current program. |

Use a dynamic body with variable inertial mass and zero gravity mass. The first confirmed program binds the dry mass for that generation. A burn can end exactly at dry mass. The next interval evaluates the original mass law at its endpoints so repeated subtraction cannot exhaust the tank early. State affected by execution belongs in `Program` and its serializer. Cover an exact-empty burn, a real overrun, a mid-burn fork and an expired proposal.

OrbitGame has its own ledger and confirmation policy. It allows attitude and sunlight on its ships. Keep this separate `propulsion` controller for the sandbox or your own host. A body's mass has a single writer in any interval.

### Sunlight

| Verb and arguments | Behavior |
|---|---|
| `force [Fx,Fy,Fz]` | Set a fixed inertial force in newtons. No reference body is needed. |
| `enable [area_m2,pressure_pa]` | Compute radiation pressure away from a separate `sun` body. Both arguments must be positive. |
| `disable []` | End either mode for this target. The controller stays loaded. |

The two modes replace each other on each target. For a distance `r` in meters, force magnitude is `area_m2 × pressure_pa × (149597870700 / r)²`. The controller refreshes the vector once per simulated second, assumes constant projected area and omits eclipses. The demo uses a small pressure for its compact distances.

`Sunlight::update` records the Sun's generation. A missing or replaced Sun, or zero separation, can reject advancement. Disable pressure before removing its reference. When adding another shared source use `Batch::source` to look it up once per callback across all targets.

## Workbench and Breeze

The [workbench](workbench/frontend/main.gd) is a front end. On an empty server it creates an illustrative Sun, Moon and probe. It manages selection, clock controls, body creation, removal, and guides. `--frontend workbench` alone starts it without native controllers. Hiding a panel leaves backend inputs active. The [Viewer guide](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/built-in-mods.md) maps buttons to source methods.

Breeze demonstrates a different status schema. Build it using [the controller tutorial](../docs/mod-development.md) and launch with `--frontend workbench --backend breeze --frontend breeze`.

| Verb and arguments | Behavior |
|---|---|
| `set [force_n]` | Bind one body and apply the signed inertial X force. Setting a different body transfers the binding. |
| `stop []` | Clear the binding on the matching body generation. |
| `status []` | Return `[active, force_n]` for the requested target, or two zeroes for an unbound target. |

The sample's `wind` channel is renewed on every active control interval. Its checkpoint stores the target ID, generation and signed force. The optional `reverse` verb is an exercise in the tutorial. The distributed template provides only the three verbs above.

## OrbitGame and its two libraries

Launch with `--application orbit_game` after installing both halves of the [application package](orbit_game/README.en.md). Add `--backend attitude --frontend attitude --backend sunlight --frontend sunlight` for the bundled flight configuration.

- [OrbitGame](orbit_game/README.en.md) owns deployment, forecasting, maneuver review, contact policy and execution. A new level can be pure JSON. A new authority or command requires the application's dispatcher.
- [Orbit constraints](orbit_constraints/README.en.md) handles two isolated constant-mass rigid bodies. Jolt supplies the contact. The extension decides the response, including bounce, friction, lock and separation.
- [Orbit planner](orbit_planner/README.en.md) generates and corrects candidate transfers. A candidate still needs an application review and explicit authorization to execute.

The two libraries are linked at build time. They have no controller manifest or `--backend` entry. The [application tutorial](../docs/application-mods.md) shows how to write a separate session owner.

## Adding a controller to this family

Start with the single-body template or read `Instance<Controller,StateVersion>` in [example.hpp](example.hpp) for per-body dispatch. The shared helper calls `update` on a candidate copy, invokes `step` for enabled bodies, prunes missing generations and serializes a deterministic map. Implement `active` and `pack` consistently with your state. A new field that changes future results belongs in both serialization directions and may require a new `state_version`.

Keep commands, units and state contracts synchronized with the panel. For a new package, use its own ID, optional panel, smoke consumer and [manifest inspection](../docs/controller-api.md#inspect-a-package). For test ideas, see [host integration](../tests/host.cpp) and [protocol behavior](../tests/protocol.cpp).
