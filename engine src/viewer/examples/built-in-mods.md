# Existing Viewer mods

[First panel](README.md) · [Panel API](panels.md) · [Engine command reference](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.en.md)

The desktop package includes four ready-to-load front ends. Breeze ships as an example you install separately. OrbitGame is an optional application. The following examples assume `ORBIT_SDK` points to your SDK root and you are in the Viewer directory. On Windows use `.\orbit.exe` and the PowerShell variable `$SDK`.

```sh
./orbit --engine "$ORBIT_SDK" --sandbox
./orbit --engine "$ORBIT_SDK" --frontend workbench
./orbit --engine "$ORBIT_SDK" --frontend workbench --backend attitude --frontend attitude
```

| ID | Front end | Required native package | Example to study |
|---|---|---|---|
| `workbench` | [Main panel](../frontend/mods/workbench/frontend/main.gd) and [overlay](../frontend/mods/workbench/frontend/overlay.gd) | None | A complete sandbox, roster changes, selection, camera and drawing |
| `sunlight` | [Force and pressure](../frontend/mods/sunlight/frontend/main.gd) | `sunlight` | Numeric input validation and a reference-body lookup |
| `attitude` | [Attitude hold](../frontend/mods/attitude/frontend/main.gd) | `attitude` | Converting human-readable angles into an accurate quaternion |
| `propulsion` | [Variable-mass thrust](../frontend/mods/propulsion/frontend/main.gd) | `propulsion` | Two-step authorization and invalidating a stale preview |
| `breeze` | [Source example](breeze/frontend/main.gd) | Build `breeze` from the SDK | A minimal standalone card and a signed force |
| `orbit_game` | [Application front end](https://github.com/DaiYiZhi/OrbitEngine/tree/main/mods/orbit_game/frontend) | The `orbit_game` application | A full-screen application, paged predictions and a plan editor |

## Workbench

The workbench opens a three-body demonstration when it mounts into an empty session. The illustrative Sun and Moon are gravity sources. The 1,000 kg probe is a test particle with a rotational tensor. This makes the probe a useful target for the three controller cards. Distances and forces in this compact demo have intentionally small scales.

| Control in the current UI | What happens | Where to extend |
|---|---|---|
| **运行** / **暂停** | Run or pause the server clock. | `_toggle`, `_sync` and `timing_changed` |
| **步进 1 s** | Request 20 ticks while paused. | `_request` and `_reply` |
| **全景** / **跟随** | Fit all bodies or follow the selection. | `viewport_3d.fit_all` and `focus` |
| **＋ 物体** / **移除** | Add a body or confirm removal of a specific generation. | `_build_form`, `_spawn` and `_ask_remove` |
| **参考线** | Toggle illustrative guides. | `_guides`, `_orbits` and the overlay |
| **面板** | Toggle front ends selected at launch. Active native controls continue. | `_manage` and `_toggle_panel` |

The form uses SI position, velocity, inertial mass, gravitational mass and radius. For positive radius it assigns the inertia of a solid sphere. If you add an input, validate it in the form and keep the server's own validation. Selection follows a new ID only after it appears in a committed catalog and state. A new overlay should use a private layer key and release it on unmount.

## Sunlight

Open **光压与外力** and expand **设置** (Settings). **施加惯性系外力** sends `force [Fx,Fy,Fz]` in newtons. The default 80 N vector acts along inertial X. **启用光压** sends `enable [area_m2,pressure_pa]` using pressure at 1 AU. The demonstration's small pressure is intentional. The controller computes the force away from `sun` once per simulated second. **关闭** sends `disable []`.

Changing a field only edits the proposal. The controller switches modes when the user applies it. Read `_enable` before adding another reference-body check. It rejects the source itself and zero separation and subtracts the Cartesian rows in double precision.

## Attitude

Open **姿态保持**. Enter the target X, Y and Z angles in degrees and nonnegative gains. **保持姿态** converts them to an XYZW quaternion and sends `hold [x,y,z,w,kp,kd]`. The panel uses scalar doubles for this conversion. The backend checks unit length within 10⁻⁹. Rounding through a default Godot quaternion can violate that tolerance.

**解除** sends `stop []` and leaves the physical angular velocity intact. A body needs rotational dynamics to accept `hold`. OrbitGame also uses the four-value automatic-gain command. Keep torque envelopes, rate limits and response delay in the native controller.

## Propulsion

Use the paused demo probe. The default fields specify `[0,120,0,300,800,4]`, or 120 N in inertial Y, specific impulse 300 s, dry mass 800 kg and duration 4 s.

1. **预算预览** sends `preview` and stores the proposed target, generation, time and context revision. A successful response contains a numeric token and predicted final mass.
2. **确认点火** is available only for a still-valid preview. The panel sends `confirm [token,1]` on the user's explicit action. The simulation remains paused.
3. Run or step to execute. **停止** sends `stop []`. Consumed mass stays consumed.

`_basis`, `_invalidate`, `refresh` and `accepted` show how edits, selection changes, time advancement and stale replies affect a confirmation UI. A body with positive gravitational mass cannot use variable-mass propulsion. The first accepted dry mass is fixed for that generation. OrbitGame maintains its own propulsion ledger and uses its own confirmation flow.

## Breeze and OrbitGame

Follow [Breeze](breeze/README.md) for separate native and UI installation, a readout and an alternative card with request tracking.

For OrbitGame, install both halves of the [game Mod for your platform](https://github.com/DaiYiZhi/The-Orbit-Game/releases/tag/v1.0.3.0) under a clean Viewer root, then run this explicit selection.

```sh
./orbit --engine "$ORBIT_SDK" --application orbit_game \
  --backend attitude --frontend attitude --backend sunlight --frontend sunlight
```

The launcher adds the application front end. `frontend/mods/orbit_game/frontend/mod.json` pairs it with the native application via `application`. The application supplies its own tests and decides which commands are permitted. The planner and two-body constraints are linked into the game library. Neither has a Viewer panel to select by its library name.

See [OrbitGame's content guide](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/orbit_game/README.en.md) for a new level and [the application tutorial](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/application-mods.md) for a new session owner.
