# Modding OrbitGame 1.0.5.0

[简体中文](README.md) · [Engine mod catalog](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.en.md) · [Viewer front ends](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md)

OrbitGame is a C++ application with a Godot front end. You can add a level or a ship using data files. Changing a planning rule, a command or a physical review requires a backend change. Changing how a command is presented usually only requires the front end.

## Install the application

Use a matching game Mod ZIP for your platform, [OrbitEngine SDK 1.0.3.0](https://github.com/DaiYiZhi/OrbitEngine/releases/tag/v1.0.3.0) and [OrbitViewer 0.10.0](https://github.com/DaiYiZhi/OrbitViewer/releases/tag/v0.10.0). Extract the Mod ZIP into a writable Viewer copy. A complete game download already includes all three.

OrbitGame now supports Flight Add-on v1. With the optional OrbitCombat 2.x package and a server supporting `frame_wait=1`, press 5 in a regular flight to assign teams and engage. The existing map, roster, clock and maneuver history stay in use. The standalone OrbitGame archive remains usable on its own. Selecting ships checks their forecast lines by default. Only manual checks stay pinned after changing the selection. OrbitCombat 2.1 requires OrbitGame 1.0.5.0 with missile API 1. Select a missile in the flight view, press F to focus it, and pause to forecast its path.

The resulting Viewer root should contain `mods/orbit_game/mod.json` and `frontend/mods/orbit_game/frontend/mod.json`. Start from that root.

```sh
./orbit --engine "$ORBIT_SDK" --application orbit_game \
  --backend attitude --frontend attitude --backend sunlight --frontend sunlight
```

```powershell
.\orbit.exe --engine "$SDK" --application orbit_game --backend attitude --frontend attitude --backend sunlight --frontend sunlight
```

The launcher automatically includes the matching application panel. OrbitGame owns the maneuver mass channel. The workbench's variable-mass propulsion controller is separate. Keep the default Jolt worker enabled for maneuver review. For mission design, use the in-game **仅轨道（无碰撞）** option to skip live contact checks. The launcher's `--no-contacts` removes the contact service and prevents operations that require it.

## Add a language

The main menu and the in-flight settings dialog offer Simplified Chinese and English. To add a language, follow the [Viewer catalog format](https://github.com/DaiYiZhi/OrbitViewer/blob/v0.10.0/examples/panels.md#localizing-a-panel). Start from [the English catalog](frontend/i18n/en.po). Save your translation in the same folder and restart the Viewer. Keep ship names, ship type names, IDs, numeric inputs and console commands unchanged. For translated status text and drawings use [the Game domain](frontend/text.gd) before formatting values.

## Add a level with no C++ changes

Choose either the source tree or a disposable installation. Never edit an immutable deployment. The examples below use the two-ship Ferry scenario as a parent so the existing one-day ephemeris is enough.

| Content | Relative to this source folder | Relative to a Viewer installation |
|---|---|---|
| Level list | [levels.json](levels.json) | `mods/orbit_game/assets/levels/index.json` |
| Scenario | [levels/ferry.json](levels/ferry.json) | `mods/orbit_game/assets/levels/ferry.json` |
| Ship list | [ships.json](ships.json) | `mods/orbit_game/assets/ships/index.json` |
| Physical model | [ships/ferry/ship.json](ships/ferry/ship.json) | `mods/orbit_game/assets/ships/ferry/ship.json` |
| Visual model | Ship directory or the shared resource tree | `frontend/mods/orbit_game/frontend/ships/<asset_id>/model.glb` |

1. Next to `ferry.json` create `ferry-lab.json` with the object below.
2. Append `"ferry-lab.json"` to the level index's `scenes` array, leaving the parent entries in place. The array also sets menu order.
3. Reconfigure, build and install if working in source. Restart the application if using a disposable installed copy.
4. Select **Ferry lab**. Expect two ships, `SC-01` and `SC-02`, and a one-hour limit. For a different duration check saved level overrides under **星历与时长** (Ephemeris and duration).

```json
{
  "id": "ferry-lab",
  "extends": "ferry.json",
  "title": "Ferry lab",
  "summary": "Compare two mass distributions over one hour.",
  "duration_s": 3600,
  "pilot": "SC-01",
  "target": "SC-02",
  "focus": "SC-01"
}
```

The ID must equal the file stem and use lowercase ASCII letters, digits and hyphens. Inheritance replaces whole top-level values. Replacing `ship_types` replaces the whole map. Use `"pair": null` to clear an inherited pair. Parent files must be in the catalog. Cycles and excessively deep chains are rejected. The loader reads regular JSON files up to 1 MiB each. See [`level_doc` and `Scenes::deploy`](backend/scenes.cpp).

| Scenario type | Example | Change here |
|---|---|---|
| `source: rail` | [Solar system](levels/solar.json), [2,000 ships](levels/stress.json) | Set a validated ephemeris, primary, seed, orbital distribution, count and optional regions or pair. |
| `source: states` | [Rendezvous tutorial](levels/tutorial.json) | Supply explicit ship states, port offsets and optional gravity bodies. |
| `contact_pair` | [Docking](levels/docking.json) | Two constant-mass ships with compatible ports and a local lock policy. Keep ship selection disabled. |
| `transfer`, `rendezvous`, `benchmark` | [Expedition](levels/expedition.json), [torch](levels/torch.json), [fleet burn](levels/stress-burn.json) | Set defaults for a panel or a specific exercise. A transfer preset does not authorize a maneuver. |

The desktop protocol limits the catalog to **4,096 bodies including ephemeris bodies**. The level parser's larger count limit does not increase that desktop capacity.

### Choose an ephemeris

The one-day `flight-day1.trk` is bundled. Longer scenarios expect external data, such as `journey-730-20260521.trk`, `expedition-2026-05-22.trk` or `jovian-2030.trk`. A per-level file takes priority over defaults. For the named default the loader checks the level directory, then the configured directory or `ORBIT_RAIL_DIR`. A known filename keeps its pinned SHA-256. Give a custom file a distinct name and save the selection to record its digest.

The loader checks Hermite v2, ECLIPJ2000, SSB, `abcorr=NONE`, coverage of T+0, body data and the level's primary. Positions may be cm, m or km, velocities in the matching unit per second and masses in kg. Radius has an optional separate length unit. The engine works in SI. The level duration must fit within coverage. An ephemeris in the docking exercise only supplies background bodies.

## Add a ship

For a personal model place a v2 `ship.json` and a self-contained `model.glb` under `ships/<id>/` next to the launcher, or set `ORBIT_SHIP_DIR` to an absolute folder. Use an ID matching the folder name, 1–64 characters from ASCII letters, digits, underscores and hyphens. Restart and choose the Ferry test flight, **渡舟 · 船型试飞**. The scan considers up to 128 model directories. Symlinks, incomplete packages and incompatible designs can be skipped.

For a built-in ship, copy a complete model definition, change its ID and name, add it to `ships.json` and either supply its GLB or reuse an existing `visual.asset_id`. Preserve the single main drive, spherical collision proxy and valid tank feed order. The mesh is for rendering. Review [the single-tank model](ships/ferry/ship.json), [the two-tank model](ships/ferry-twin/ship.json) and [the shared model list](shared_models.cmake).

- `fixed_inertia.v1` specifies fixed inertia. `endpoints.v1` uses single-tank endpoint data. `tanks.v1` allows multiple tanks with sequential feed.
- Selection priority is the menu's pilot override, a per-ID `ship_types` entry, an explicit-state ship type, the level default and finally the catalog default.
- `allow_ship_selection`, `allow_personal_ships` and `selectable` control availability. Changing the selected pilot model does not rewrite other ship types.

## Build from source

The game source ZIP contains sibling directories for `orbit_game`, `orbit_constraints`, `orbit_planner` and `data`. Keep them together. Start at their parent. In a standalone OrbitEngine source checkout, start these commands from `mods/`. Use a matching SDK and a separate Viewer development copy.

```sh
cmake -S orbit_game -B build/game -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build/game --parallel 4 --target orbit_game_package
cmake --install build/game --prefix "$VIEWER"
```

The distributable Mod goes to `build/game/packages/`. The installation contains one platform backend, the game front end, game assets and `linked-extensions.json`. Both libraries are statically linked. The SDK, server, Viewer launcher and Godot remain separate. See the [build rules](game.cmake), [archive checks](package.cmake) and [SDK lock](sdk.lock.json).

## Trace a change through the application

| Goal | Start here | Follow the change into |
|---|---|---|
| A new level field | [Scene definitions](backend/scenes.hpp) and [loader](backend/scenes.cpp) | [Catalog and load responses](backend/application.cpp), [menu](frontend/classic/menu.gd) and [level settings](frontend/level_settings.gd) |
| A new maneuver | [Editor](frontend/editor.gd) and [application dispatch](backend/application.cpp) | [Plan types](backend/plans.hpp), [review and ledger](backend/plans.cpp), [frozen confirmation record](frontend/plan_receipts.gd) |
| A new destination or window rule | [Journey panel](frontend/journey.gd) or [meeting window](frontend/meeting_window.gd) | [Planner](../orbit_planner/README.en.md), isolated review and selected candidate |
| A forecast channel | [Forecast producer](backend/forecast.cpp) | [Binary reader](frontend/classic/forecast_block.gd), [sampling](frontend/classic/sampling.gd) and [line batches](frontend/classic/forecast_lines.gd) |
| Fleet selection or approvals | [Fleet selection](frontend/classic/fleet_selection.gd) | [Review table](frontend/formation_review.gd), [formation transfer](backend/formation_transfer.hpp) and ledger |
| Clock or live contact behavior | [Flight clock](backend/flight_clock.hpp) | [Game dispatcher](backend/application.cpp) and [constraints](../orbit_constraints/README.en.md) |

### Example of a reviewed maneuver

Place the following objects inside the **`args`** field of each request. Use `app.command` with the indicated verb and current catalog revision. Begin paused, load `{"level":"ferry"}` using `load`, then use the actual generation of `SC-01`. This `preview` example assumes the initial generation and T+0.

```json
{
  "body_id":"SC-01", "generation":1, "mode":"manual",
  "effective_s":1, "horizon_s":3,
  "nodes":[{"kind":"impulse","id":"M0001","frame":"inertial",
            "at_s":0,"duration_s":0,"vector":[0.1,0,0]}]
}
```

`effective_s` is a simulation epoch. A manual node's `at_s` is an offset from that boundary. This pulse therefore applies at T+1 s. Impulses use inertial m/s. Finite burns use newtons, a positive duration and a frame of `inertial`, `body`, `RTN` or `VNB`. A body-fixed forward vector points along −Z. An optional `end_thrust_n` specifies the end magnitude of a linear ramp.

Show the predicted fuel consumption, trajectory and relevant errors. Only after explicit approval send `commit` with `{"token":"<reviewed token>","confirmed":true}`. Confirmation does not advance time. On a disposable session, `step` with `{"duration_s":3}` advances through the pulse. Read `status` with the ship ID and generation to inspect the accepted plan and consumption. See [the application cases](tests/application.cpp) and [the wire examples](tests/protocol.inc).

A manual proposal has at most 128 nodes. The replacement boundary must be at least 0.05 s in the future. Treat the preview token as single-use, valid for at most 120 seconds and tied to the reviewed session state. Changes to the craft, time, controls or draft require a fresh preview. A revision replaces the future suffix. Executed history and fuel already spent are immutable. Use an explicit `abort` preview and confirmation to terminate future input. A saved draft has no execution authority.

### Interactive impulse editing

Pause, press **M** and select an impulse. Drag the clock to move it in time. R is radial, T transverse and N normal to the orbital plane. The handles project into inertial XYZ before saving. Hold Shift to fine-tune, double-click a handle to zero its component, or press Escape to cancel a drag. Use **Find node** to reframe the camera.

The [overlay](frontend/classic/node_sketch.gd) immediately draws a gold two-body estimate or a short relative tangent. A separate [IAS15 branch](backend/sketch.cpp) returns the cyan trial path. Submit an `app.query` with verb `sketch`, the manual draft arguments above, the selected node ID in `selected` and the map reference ID in `reference`. Use the returned `serial` in `sketch.poll`. A successful result contains `ready` and rows of time, ship, primary and reference states. An empty path means that the current edit could not be propagated. Discard responses from older edits. Neither display path has execution authority. **Review on release** requests the regular review. Explicit confirmation is still required.

### Search, prediction and live advancement

- `forecast` is a read-only branch. With `paged=true` request further results using `forecast.next` and the cursor, or release the branch with `forecast.cancel`. Preserve gaps and both velocity limits at impulses. See the [packed format](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-protocol.md).
- Background `preview` returns `search_id`. Use `search.poll`, `search.stop` and `search.select` with a zero-based index. `search.cell` sends a selected rendezvous grid cell through physical review. Selecting a candidate still requires confirmation.
- `formation.detail` returns a member's data. `formation.review` returns the group review. Submit the reviewed search ID, token, explicit approval flag and approved ship IDs through `formation.commit`. Individual members can have different launch and arrival times.
- `contact_mode` can be `surfaces`, `all` or `off` during journey and rendezvous review. A paused `orbit_only` command takes `{"enabled":true}` or `{"enabled":false}` and controls live contact checks separately. It invalidates a pending preview. Docking always uses Jolt.
- For a large Rail level the per-level `rail_threads` values are 0 (automatic), 1, 2, 3, 4 and 6. The calling thread counts. The planner's `workers` option controls independent search attempts. Active controllers still run at their own periods.

### Checks for your change

In a disposable Viewer install, append `--headless --self-test` to the launch command for the official scenario suite. Custom applications should own their own test entry. For a new scenario, verify a paused load, a valid preview that leaves live rows unchanged, a stale confirmation rejection, a confirmed step and return to menu. For a new front-end component, check that reopening it does not duplicate handlers or apply a command on its own.

The native application and controller callbacks execute in-process. Forecasts have separate physics state. A native crash can still terminate the whole process. Use trusted packages. The Earth and Moon textures are by [Solar System Scope](https://www.solarsystemscope.com/textures/) under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
