# The Orbit Game Runtime and Protocol Guide

This document defines runtime ownership, component orchestration, persistent
configuration, and wire-data behavior. The supported daily entry is the root
Windows runner; component commands in this page are diagnostic interfaces, not
an alternative startup workflow.

For installation, use [windows-wsl-install.md](windows-wsl-install.md). For
build/test policy, use [build-test.md](build-test.md).

## Running the launcher

Build first, then start from the Windows source root:

```powershell
.\the-orbit-game.ps1 build
.\the-orbit-game.ps1 start
```

`start` verifies the selected immutable installation and its Windows launcher. It stays in the foreground so `Ctrl+C` can stop components created by
this run. To suppress browser launch:

```powershell
.\the-orbit-game.ps1 start -NoBrowser
```

From another PowerShell, an idempotent owned-process shutdown is:

```powershell
.\the-orbit-game.ps1 stop
```

Closing a browser tab does not stop the runtime. Runtime-input, toolchain, or
configuration changes require a new `build`; changes limited to documentation
or tests update source provenance but may reuse the same immutable payload.
`start` never runs mutable source or silently rebuilds a stale payload.

Operator ownership follows its persistent state directory across immutable
builds. If `start` finds an older build owned by that directory, it authenticates
the exact instance, requests a graceful shutdown, waits for it to release its
state, and then starts the selected build. `stop` can likewise stop that owned
older build. A current compatible instance is still reused without restarting.
Legacy instance records additionally require proof from the recorded process
start time and its actual WSL state/configuration paths when the build path has
changed. A different state directory, mismatched instance or unverified port
owner is rejected; deleting the ownership record is not an upgrade procedure.

The Linux Operator journals each child launch under `child-runs/` in its state
directory before spawning it. The record binds the run ID to the boot ID,
Operator PID and birth time, and the child's PID, birth time and process group
once available. Startup and stop reconcile launches of a dead Operator.
Recovery verifies each process's inherited launch marker and signals it through
a PID file descriptor, including descendants left in the recorded group.

## Installed runtime model

A build produces three deliberately separate locations:

```text
Windows source checkout
  editable source + Windows Git authority only

WSL XDG data
  immutable Python/frontend/Jolt runtime payload, keyed by runtime digest

Windows sibling The Orbit Game Runtime
  current selection, launcher records, persistent user data, mutable cache,
  and local source packages
```

On the current workstation, the default Windows root is
`..\The Orbit Game Runtime` relative to the source checkout. The installed dispatcher is
`<InstallRoot>\the-orbit-game-runtime.ps1`; root `the-orbit-game.ps1` validates source/build
freshness before delegating to it. Mutable Operator state remains in native WSL
per-checkout state, not inside the immutable payload. Installed-runtime
ephemeris cache is also outside the payload, physically under
`<InstallRoot>\temp\ephemeris` by default or `<TempRoot>\ephemeris` when
explicitly overridden; `DataRoot` remains reserved for user-owned persistent
data, including formally adopted Rail inputs under logical `data/rails/`.

## Startup sequence and readiness

The installed Operator binds only 127.0.0.1:8787 on startup. It checks the launcher page and authenticated bootstrap identity before printing its readiness marker. Windows opens the authenticated Operator URL unless `-NoBrowser` is set. A browser launch failure leaves the service running. Repeated starts attach read-only to the same instance and preserve idle, partial and running workloads.

`workflow.startRealtime` starts the gateway and producer on demand. It requires the JSONL listener, a `200` response with the body `The Orbit Game live` from `/health`, the configured control listener and a fresh producer catalog. The gateway exposes `/ws` without serving HTML or loading web assets. The Operator returns only the ready gateway port or null at loopback `GET /flight/live`. Closing a client leaves the producer running. `workflow.stopRealtime` and `workflow.stopPhysicsDemo` accept `params.runs` keyed by slot and verify the observed workflow run IDs. Independent flight and processing tasks keep running.

The optional Jolt physics demo `workflow.startPhysicsDemo` checks fixed ports and starts the following components in order.

1. Start the `JoltConsumer` binary listener on `127.0.0.1:7780`.
2. Wait for the gateway JSONL listener on `127.0.0.1:7777` and its `/health` response.
3. Start `the_orbit_game.streams.rebound` on the installed `examples/inputs/many_body_100.bin`.
   It connects to both listeners and accepts timing and seek commands on `127.0.0.1:7778`.

Readiness requires the control listener's bind confirmation, a fresh body catalog
received by the gateway, and Jolt's first successful physics update on a full live snapshot.
Choose **连接实况** in Godot. The response identifies the single REBOUND producer
with `runId`, the gateway with `gatewayRunId`, and Jolt with `joltRunId`.

For independent listen, connect or replay sessions, use `process.startGateway`
and `process.stopGateway`. The ready gateway is discoverable even if the data
source is external. The source controls when telemetry becomes available.

If any step fails, only processes created by that workflow are rolled back, in
reverse order. An unknown fixed-port owner is reported and left untouched. Do
not change listeners to `0.0.0.0` or force-kill a process to bypass ownership
checks.

## Default endpoints

| Address | Role | Protocol |
|---|---|---|
| `127.0.0.1:7777` | Gateway stream listener | TCP JSONL |
| `127.0.0.1:7778` | live REBOUND runtime control | request/response JSON |
| `127.0.0.1:7780` | JoltConsumer stream listener | The Orbit Game binary frames |
| `http://127.0.0.1:8787` | Operator UI/API | HTTP/WebSocket |
| `ws://127.0.0.1:8788/ws` | On-demand live or replay data | WebSocket and HTTP `/health` |

Every endpoint is loopback-only.

## Live demo state and collision authority

```text
the_orbit_game.streams.rebound (one simulation, control :7778)
  ├─ display states / maneuver commands ↔ gateway :7777 → Godot :8788/ws
  └─ physical body catalog and samples → JoltConsumer :7780 → contact logs
```

REBOUND owns orbital integration and trajectory generation. A body added in
Godot enters Jolt's catalog at the same simulation time, including
while paused. Confirmed maneuvers affect subsequent live samples. A preview
runs in isolation. Jolt owns physical contact/collision detection.

With IAS15 and basic gravity, both full REBOUND producers treat a trailing block
of zero-mass particles as test particles when every preceding particle has
positive mass. The stream sets `N_active` after loading the scene or after the
first massless spawn into an all-massive scene. These particles still feel every
massive body and keep their original stream indices. An explicit archive
partition, a mixed mass ordering, or custom test-particle, variational, collision
or boundary settings retain their original behavior.

### Godot flight viewer

Operator action `workflow.startFlight` stages the installed Godot project in disposable storage and waits for the window's readiness message. `process.stopFlight` requires its run ID. Choosing shared live mode discovers the current WebSocket port from the Operator. The private local flight listener remains separate.

The menu reads [scene summaries](../examples/levels/README.md) before world creation. The launcher supplies a random loopback port and per-launch key to its child. The first message on `/flight` authenticates and selects a local scene. Each new connection owns a fresh Rail/IAS15 world, Jolt session, command permissions and prediction workers. Ending the connection releases them. A scene restart keeps the seed and changes the session ID. Local connection loss returns to the menu without automatic command replay.

The local `init` maps stable IDs to versioned body slots. Both `init` and each KIN1 header carry `origin_revision` and the entire `inertial_origin` with `kind=linear-v1`, `revision`, `body_id`, `epoch_s`, `position_ssb_m` and `velocity_ssb_m_s`. The ID labels the body whose tangent defined this frame. Its axes stay parallel to ECLIPJ2000. For SSB export add `position_ssb_m + velocity_ssb_m_s * (t - epoch_s)` to each local position and add `velocity_ssb_m_s` to each local velocity, using the descriptor for that sample. Maneuver nodes preserve their own descriptor. A change in physical origin retains the same body slots, simulation clock, committed plans and fuel ledger.

Local KIN1 can carry `pair_delta={ids:[follower,anchor],state:[x,y,z,vx,vy,vz]}` in SI units. This is the direct follower-minus-anchor state, including fixed offsets after docking. Local FT2 can append a block of seven FP64 columns per sample (time and six state components) described by `pair_delta={ids,offset,count}` in row units, outside the list of renderable trails. A reviewed preview publishing both members uses `pair_delta={ids,states}` aligned with `times_s`. On trajectory events the optional `pair_delta.left` and `pair_delta.right` each contain a position triple and a velocity triple. An exact event on the sample grid carries a zero-based `sample_index`. Clients reverse the sign for the opposite reference.

A local KIN1 frame carries FP64 position and velocity, relative time, frame sequence, context revision, attitude and fuel maps, roles and the applicable proximity reading. The client returns `kinematic_received` after decoding a frame. Only one display frame can be outstanding, with a six-second acknowledgement deadline. Commands and sequenced `flight.event` records are sent independently. KIN1 and `maneuver_state` share a per-session `motion_revision`. A confirmed plan, maneuver boundary or successful docking lock updates this revision, invalidates pending forecasts and breaks presentation interpolation. The new `maneuver_state` precedes the replacement FT2 even when KIN1 is awaiting credit.

For each newly touching body pair, Jolt supplies the hit within the sweep. A local `flight.event` with `event.kind=contact` carries `sequence`, `time_s`, `source=Jolt`, `bodies`, `shapes`, `attitudes` and `reason`. A celestial surface is identified by the shape `surface`. The hit time can fall between KIN1 frames. Sustained overlap produces one notification until separation. The session delivers the entire committed batch independently of the 512-record history. Ordinary contact leaves timing, trajectory, fuel, maneuver execution and interpolation unchanged. A separately authorized docking lock still changes the physical world.

Local FT2 and previews carry the producing snapshot's `origin_revision`, `context_revision` and `motion_revision`. A rebase changes all three. The viewer discards older forecasts, defers a forecast ahead of KIN1 and starts a new history at the first frame in the new origin. The empty display reference remains the initial inertial frame.

Local timing schedules each 50 ms step from an epoch and an integer tick count. At 2×, 5× and 10× several ticks can share one IAS15 transaction. Jolt still checks the 50 ms tick edges, accepted integrator steps, Rail knots, maneuver boundaries and port rotation subdivisions. Local `runtime_timing` carries the requested `time_scale`, scheduled `effective_time_scale` and `throttled` flag. Under sustained load the clock slows the accrual of new ticks, preserving prior debt. Only actual Rail exhaustion reports `coverage_end`. The benchmark keeps its original fixed 1× timing and backlog check.

The client retains up to eight received samples for presentation. At 1× it targets a delay of about 67 ms and samples positions and velocities with cubic Hermite interpolation and attitudes with quaternion SLERP. It never extrapolates. Pause, time-scale changes, discontinuities and session changes reset the buffer. Telemetry, command validation and history use the authoritative frame. Jolt determines physical contact at the event boundary using [versioned shape sweeps](../examples/levels/README.md).

**Forward steps and local replay**

After local authentication the host can send `flight.preparing` with the selected `scene` and integer `elapsed_s` while verifying or generating a long Rail. A matching message renews only that local session's pre-initialization timeout. Readiness still requires a physical frame. Shared streams and established sessions do not use this message.

Godot defaults to selecting the live stop time after previewing a paused step. `flight.step_preview` accepts the same pause, frame, context, origin and duration inputs as `flight.step`. It advances a disposable world initialized from the paused checkpoint, with its own IAS15 state, maneuver and fuel ledgers, attitude state, Rail reader and Jolt client. It sends only step-tagged KIN1 samples including the endpoint, with `preview_only=true`. The viewer acknowledges each sample without installing it as live state. The terminal `flight.step_preview_done` reports the preview time and reason. Cancellation or disconnect discards the preview. Its events never enter the live stream.

Selecting a time in this preview changes only the display. Explicit confirmation sends a new `flight.step` with the original paused basis and the selected positive duration. A changed basis invalidates the selection. The live world advances to the requested time under the ordinary contact and coverage rules. No preview sample or interpolated position is promoted into the simulation.

During paused free flight, `flight.step` accepts a positive `duration_s` within remaining Rail coverage and the current `basis_frame_sequence`, `basis_context_revision` and `origin_revision`. The local pause notification includes `runtime_timing.frame_sequence`. The step dialog waits for KIN1 to reach that frame before enabling submission. Admission revokes old previews. Already committed actions run on the authoritative session. While advancing, the server suspends forecasts, accepts frame acknowledgements and allows `flight.cancel_step` with the original request ID in `step_id`. Cancellation retains the last completed physics window. Ordinary flight windows span at most 30 simulation seconds and keep the offline contact grid with a maximum one-second chord and additional integration, rotation, maneuver and Rail boundaries.

The single-ship [long-range levels](native-maneuvers.md#自动借力和巡游) can batch three hours of paused stepping. During confirmed encounter chains the solver, preview and paused step share a four-day integration grid interrupted at every physical event and encounter. Replay frames observe accepted endpoints. Within 0.1 milliseconds of a scheduled encounter a requested stop snaps to its exact time. A conservative polynomial separation bound on each accepted step and Rail knot permits skipping intermediate one-second chords on clear single-sphere coasts. Uncertain passages retain the ordinary chord grid and Jolt authority. Continuous real-time stepping or other user-selected stop times can produce different numerical histories. Recompute the remaining trajectory before continuing if it drifts. The optional KIN1 field `journey_primary` updates the displayed orbital reference after confirmed capture.

For paused windows longer than one second and multi-chord real-time windows with scheduled or running maneuvers, native code bounds all original chord endpoints in each sampler chunk. This includes turns before ignition. Body envelopes cover the hull, rotating ports and every fuel-stage centre of mass. A separated relative chord box clears prior overlap just like an empty query. Remaining intervals use [bounded Jolt batches](../examples/levels/README.md#本机-jolt-查询协议) in time order. Each batch keeps the original coordinate anchor and the complete shapes of all candidate bodies in roster order. Only Jolt supplies hits. A capture discards the suffix after checking the reply footer, and an incomplete batch rolls back the entire physics window. Single chords, ordinary real-time coasts and fixed-step benchmark ticks keep the single-frame protocol.

On an idle coast the server can review up to 16 ordinary windows per native call. It checks a 6 ms wall budget after each committed window and yields for an origin check or a replay sample. Each window keeps its own IAS15 endpoint, checkpoint and sweep grid. A possible contact restores just that window for the normal Jolt transaction. Active maneuvers, turns, existing overlaps and rigid assemblies take the ordinary path. One pending WebSocket receive spans successive advances. Outstanding KIN1 credit still blocks further advancement and disconnection drains the reader.

Intermediate KIN1 samples have `step_id`, full FP64 state rows and metadata deltas relative to the previous step sample or initial paused state. They use ordinary KIN1 credit. The viewer keeps them separate from command state and live history. Progress messages use `flight.step_progress` and `time_s`. A full unmarked KIN1 with a history break precedes `flight.step_done` with the original request ID, final `time_s`, `ok` and reason `completed`, `canceled`, `contact` (successful docking lock only), `coverage_end` or `error`. Playback uses at most 240 intervals with a separate 48 MiB budget for sampled state rows. It skips interpolation across motion and origin revisions. Moving the playback cursor never advances, rewinds or arms the simulation.

Commands carry a request ID and stream instance ID. The routing field `target` remains `streamer`. `flight.roles` uses `pilot` and `target_id`. `flight.point` carries the piloted `body_id`, a monotone sequence and one of `direction`, `align_to`, `tracking` or `roll_delta_deg`. `flight.lock` requires the current pair and a Boolean `allowed`. Authority validates the pilot and session for each physical action. See [window and preview semantics](native-maneuvers.md).

`roll_delta_deg` is a nonzero signed angle up to 180° in magnitude. A positive value rotates clockwise as viewed from the stern along body −Z. The server applies the increment to the latest commanded attitude and retains its nose and tracking target. When tracking a port, the returned tracking record includes the accumulated `roll_deg` offset from port alignment. A fresh alignment command clears it. Drag previews remain local until release.

The optional `tracking` object has a `kind` and a string `id`. For `body` the ID identifies another ship or a celestial body. For `align` it identifies the current compatible partner. For `rtn` or `xyz` the IDs `"0"` through `"5"` denote the three positive axes followed by the three negative axes. KIN1 returns the active object in the ship's attitude. The simulation updates the goal at accepted boundaries without issuing more player commands. The ship respects its turn limits and finishes an active torque-limited slew before correcting it. Manual nose burns space corrections to preserve already flown keys within the curve budget. A new pointing command, automatic steering or docking lock replaces tracking.

**Local ship performance and steering**

Local Rail sessions advertise [read-only component feedback](godot-flight/ships/feedback.md)
in `init.ship_feedback`. A `flight.feedback` command reads one ship's current snapshot.
Send the previous `catalog_revision` and integer `after` together for ordered changes.
The reply is a separate `command_ack.feedback`. Its sequence belongs to the ship in the
current session. Physical frame sequencing and KIN1 credit are independent.

In a [laser range](../examples/levels/README.md#双船靶场与激光结算), the optional
`init.scene.combat.ships[body_id].default_target` holds the initial `body_id` and
`part_id` for that participant. It is independent of `flight.roles`. Resolve
`init.bodies[].tags.ship_type` to `init.ship_types[ship_type]`. Read health limits
from `combat.parts` and [per-turret settings](../resources/ships/README.md#逐炮塔激光输入)
from `extensions["orbit.turret_lasers"]`. This optional v1 object contains a
shared `half_distance_m` and a `turrets` map keyed by full component ID.
Only enabled entries can contribute. An absent extension gives an empty set.
The file's legacy `combat.laser` total is omitted from the session catalogue.
Current integrity and offline status come from `flight.feedback`. The session owner applies damage
only for confirmed intervals. The client has no command to set HP or report hits.

The local v2 owner compiles the ordered tank layout once per type. The
[flight_core ship API](../src/native/jolt_consumer/flight_core/flight_core.h)
borrows the numeric stage table and immutable plan handles for one call.
Coasting hulls reuse their last offset. A batch may mix types, per-ship
thrust curves, steering arcs and pending revisions. Every hull uses its
own plan balance at each end of the Jolt chord. The left limit is used at
the end of a nonzero chord, including a replacement exactly at that time.
Only the maneuver ledger commits fuel. Worker requests contain values and
rebuild process-local views on restore. This adds no wire fields.

For `the_orbit_game.ship-type.v2`, the local catalogue includes dimensions, optional installed mesh transform,
display radius, three-axis rate and torque limits. The instantaneous readout adds `tank_mass_kg`,
`com_body_m`, `inertia_body_kg_m2` (3×3), `max_angular_acceleration_rad_s2` (XYZ) and `pitch_90_s`.
The scalar inertia and acceleration refer to pitch. Missing propulsion or control gives null readings.
Local position rows follow the mass centre. Subtract the body-frame COM from fixed mesh and port coordinates
before applying the attitude. Contact and pointing records retain the COM when available.

Full v2 attitude records carry `com_body_m`. A local KIN1 metadata delta can additionally send
`com_updates` as groups of `{slots,com_body_m}` for fuel changes without a pose update. Use the current
init slot order. A new attitude replaces any previous COM override for that ship. Discard all overrides
on full frames and on session changes. Step samples carry changed centres directly in attitude records.

The local `init.ship_types` map carries one hardware summary per deployed [ship type](../resources/ships/README.md). Each dynamic body's `tags.ship_type` selects its entry. Each KIN1 frame with a pilot includes a complete `pilot_performance`, including on metadata deltas. The read-only `flight.performance` command accepts a dynamic `body_id` or defaults to the current pilot. Its `command_ack` contains `frame_sequence`, relative `t` and `performance`. It does not change the pilot, plan or simulation time.

The local authentication message for the built-in `ferry` trial alone accepts an optional `trial_ship` of the form `personal:<id>`. It replaces SC-01's type before deployment. Personal levels may also select such types. The host resolves the whole package from `<DataRoot>/ships/<id>/ship.json`. Hardware stays fixed until redeployment. The window's private `THE_ORBIT_GAME_FLIGHT_ASSETS` directory holds an atomically replaced index and content-addressed visual snapshots. It is disposable and carries no simulation authority. The Godot client never takes arbitrary filesystem paths from a stream. See [ship models](../resources/ships/README.md) and [celestial appearances](../resources/bodies/README.md).

Each local type supplies `display_radius_m` for rendering and framing. Legacy hulls use the type's axial nose distance when a port is defined, otherwise the type's radius. Body `r` and `tags.port` describe the deployed collision geometry and fitted port. Ships of the same type keep the same mesh scale with or without a fitted port.

Performance uses the individual craft's current dry and fuel masses in kg. Fields include `mass_kg`, `max_acceleration_m_s2`, `mass_flow_kg_s`, `full_thrust_duration_s`, `remaining_delta_v_m_s` and `turn_deg_s`. Empty tanks give zero propulsion capacity. The nullable `inertia_kg_m2` and `angular_acceleration_rad_s2` require torque and inertia inputs. `can_maneuver` reflects world state and docking eligibility. Check fuel separately.

An automatic main-engine preview includes `burn_fit.steering` with the ship's turn and nozzle limits and per-burn slew time, tracking rate and nozzle deflection. It remains provisional through Jolt review and requires explicit confirmation. Attitude samples can include `automatic` and `nozzle_deg`. A change in the frame used for steering invalidates the preview. During an automatic maneuver the pilot must abort or let it finish before changing the pointing command.

The shared live source subscribes directly to the gateway loopback WebSocket, including JSON, POS1, KIN1 and FT1/FT2/FT3. Conversion to meters requires metadata. The shared Godot creation dialog accepts a circular orbit or a relative Cartesian state (km and m/s). It serializes position, velocity and radius in stream units. Dry mass and fuel stay in kg, independent of the REBOUND particle mass. Maneuvers require a paused capable stream, fresh preview and explicit confirmation in Godot. Center distance cannot produce contact events. Missing attitude is unknown. The separate lunar tutorial uses a static DE440 background and an analytic local exercise. It does not send physical commands.

**Impulse handles and powered execution**

IAS15 services advertise `maneuver_capabilities.burn_fit` with `auto` and, for the local attitude service, `nose`. For a complete non-streamed preview of nonzero impulse handles, Godot defaults to `burn_fit={"mode":"auto","thrust_n":120000}` using the configured thrust. Omitting this field preserves explicit node semantics. The powered trajectory occupies the ordinary preview fields. `preview.burn_fit.ideal` supplies the separate impulsive overlay with its own event sides. `preview.burn_fit.plan` preserves the plan and node IDs and contains only burns. The result gives target and delivered Δv, `comparison_s`, position and velocity errors against the ideal trajectory and the accepted iteration count. The token authorizes only the reviewed powered plan. A local `nose` preview binds the attitude frame. Steering after confirmation changes the remaining thrust direction and invalidates stale forecasts.

#### Local stress scene

The launcher resolves the [built-in index](../examples/levels/index.json) and optional `<DataRoot>/levels/index.json` once per window. It passes the same validated catalog to the menu and to the server. Catalogs of at least 96 KiB use a file in the launcher's private temporary directory. Personal files cannot replace a built-in ID or point to an external Rail. The client sends only the chosen ID when opening a session.

The [stress level](../examples/levels/stress.json) supplies a `benchmark` object. Its roles, inertial impulses, terminal constraint, capture authorization boundary, stop time and camera sequence come from that definition. Four regions each contain 500 simulated spacecraft. SC-01 and SC-02 begin 200 m apart in low Earth orbit. Free flight and the scripted benchmark share the same local session protocol. The [managed diagnostics](build-test.md#godot-2000-船压力基准) cover both a rendered rendezvous and a separate server coast.

**State and forecast subscriptions**

The server derives `scene.fleet=true` for levels with more than 128 ships or a benchmark definition. This flag enables the following bounded delivery policy in either mode.

- Every KIN1 carries all position and velocity rows in the slot order from `init`. The first frame supplies complete `attitudes` and `fuel` maps. Subsequent stress frames set `metadata_delta=true`. Merge each map by stable body ID, replacing the whole record for each supplied key. Missing keys retain their previous values. Empty maps leave the baseline intact. Reject a delta without a full baseline in the same session. Preserve older attitude records for interpolation. A new connection starts with fresh maps.
- The stress session's `maneuver_state.crafts` lists craft with execution records, including completed plans. Use `init` for the full roster and the merged KIN1 maps for fuel and attitude.
- `flight.tracks` replaces the display subscription. `ids` is an array of up to 16 valid spacecraft IDs. An empty array clears optional selections. The server acknowledges each request with `command_ack`, deduplicates and sorts IDs, and requests a new forecast when the set or roles change. The pilot and a dynamic target take priority within the 16 slots. FT2 also includes the deployment pair and the Rail bodies. Godot prioritizes current roles, reference, selection and camera focus, then the most recently watched ships. These choices affect display columns only. The prediction still restores all particles, scheduled maneuvers and their references.
- Formal previews retain all participants through propagation. The 262,144-point allowance covers the regular grid, both sides of exact maneuver boundaries and the pair difference. A 30 s preview with two impulses retains all 61 requested samples. Large requests reduce the regular sample count while preserving the horizon and exact events. Too many required boundaries can still fail the request. Before worker delivery, a conservative bound on each relative Hermite segment eliminates separated candidates. Isolated Jolt queries decide contact for the remaining candidates. `review.reviewed_bodies` counts scene participants including Rail bodies, excluding the internal pair column. An unselected craft can prevent confirmation.

**Sustained fleet burn**

The [fleet level](../examples/levels/stress-burn.json) uses `benchmark.kind=fleet_burn`. At the initial paused frame, `flight.benchmark_preview` takes the same basis fields as the rendezvous trial. A disposable prediction process restores the entire world and runs the scheduled fleet through cutoff and coast with IAS15 and Jolt. The reviewed reply includes coverage, participant count, completed ships and fuel. Its single-use token is valid for 120 seconds on the same scene digest, session, initial frame, clock and revisions. Only `flight.benchmark_start` with this token and `confirmed=true` schedules the fleet. There is no lock authorization.

Every ship applies 12000 N along its own RTN transverse axis from T+2 to T+302 s. KIN1 carries `fleet_burn.active_ships` and cumulative `fleet_burn.fuel_kg`. The 1× run ends at T+304 s or on failure. The report adds `min_active_ships`, `peak_active_ships`, `completed_ships`, `expected_fuel_kg`, `max_fuel_error_kg` and powered-only `burn_step_ms` to the common measurements. The 6000 powered intervals include the step ending at cutoff. Every interval must have all 1000 engines active, every ship must complete its burn, fuel must reconcile and there must be no contact.

The fleet preview includes every 50 ms live tick in the Jolt sweep grid, plus accepted IAS15 boundaries and Rail knots. The predictor uses bounded IAS15 windows and evaluates the extra sweep endpoints from its accepted trajectory. The live run still performs its own authoritative contact queries.

**Scripted rendezvous**

1. Use the level's `pilot` and `target`. At the initial paused epoch, send `flight.benchmark_preview` with `basis_frame_sequence`, `basis_context_revision` and `origin_revision` from the current KIN1. The session must have no prior executions, flight events or lock authorizations. The server builds the [draft from the selected level](../src/the_orbit_game/game/flight_benchmark.py) and returns the ordinary `maneuver.preview` response sequence correlated by request ID. Wait for the reviewed result containing `preview_token`. A queued response grants no execution authority.
2. After explicit player confirmation, send `flight.benchmark_start` with the token and both `confirmed=true` and `allow_lock=true`. The server checks the recorded preview request, frame, current fixed command, plan ID and predicted A1-to-A1 contact before committing. A stale token or an unrelated manual preview cannot start the trial.
3. On success the server acknowledges the start and resumes at 1× with the configured forecast horizon. In the bundled stress run this is 120 s. SC-01 executes `approach` at T+3 s and `brake` at T+19 s. The session arms the approved lock only after the final burn completes. During the run the player can change the track subscription or exit. KIN1 acknowledgements continue normally. Jolt supplies the authoritative contact, and the local capture checks decide whether the ports lock.
4. The trial pauses at `stop_s` (28 s in the bundled trial) or on failure. The KIN1 header carries `benchmark_result` with `ok`, `error`, the scene ID, resolved scene digest, event and executed nodes, predicted contact time, absolute contact-time error in milliseconds, fuel consumed and server measurements. Success requires all ordered impulses and a Jolt lock of the deployment pair through the endpoint. The client adds rendered intervals and device information to its `the_orbit_game.flight-benchmark.v1` report. The arrays `intervals_ms` and `server.step_samples_ms` hold individual draw intervals and physics step costs, respectively. Starting another trial requires a fresh session.

#### Local flight observation and terminal protocol

The local Rail session includes a [command dispatcher](../src/the_orbit_game/game/flight_commands.py) and a [same-frame observation service](../src/the_orbit_game/game/flight_observation.py). The Godot WebSocket carries a `console` command with a nested `request` and receives `type=console` replies. The local player can select a role or set the piloted ship's pointing. Explicit review in Godot is required before committing a terminal maneuver. This API is unavailable in the lunar tutorial and shared live mode.

External access starts disabled. Enabling access creates a session-scoped descriptor with owner-only permissions, containing the random loopback TCP port, session ID and secret. The WSL command copied from F2 passes only the path to the [attach-only client](../src/the_orbit_game/game/flight_cli.py). The client sends the authentication record on a separate line before any requests. Closing access drops clients, removes the descriptor, revokes grants and invalidates pending external proposals. Changing sessions creates a new authority. No listening port or credential is shared with the Operator, gateway or game WebSocket.

Each UTF-8 JSONL request has `v=1`, `request_id`, `session_id`, `op` and `args`. The installed client fills in a missing session ID from its descriptor. Replies echo the operation and request ID with `ok`, `status` and either `data` or `error`. The `observe` and `watch` data follow [observation v1](godot-flight/observation.schema.json). Positions and velocities use the requested moving origin, while instantaneous elements and energies use the selected primary's gravitational parameter. Unknown fields are null with a reason. Each watch is a separate subscription with a 0.1–10 Hz wall-clock limit. It sends one initial frame and then only changed frame, context or pause states. The `skipped` count covers intervening frame sequence numbers.

External connections share one read scope, with separate pointing-suggestion and maneuver-preview grants per ship. Suggestions must reference the current pilot, frame and context. The independent preview service reserves the execution token on the server. `result` retrieves the correlated outcome without resubmission. External clients have no role, clock, point, grant, approval or commit operations. See [terminal usage, constraints and examples](godot-flight/cli.md).

The local fleet review filter reads FP64 rows on the outgoing and incoming sides of each continuous interval. It retains tangent candidates, requested tracks and the raw pair difference. Only Jolt can establish contact. Flight keeps the same IAS15 control boundaries during Rail coasts and burns. Owned Rail gravity, inertial burns and fixed target points require only positions and time. RTN/VNB directions, external force callbacks and burns under the GLOBAL adaptive policy retain intermediate velocity prediction. During a stable all-ship burn the owner copies accepted balances in slot order. Sparse changes and transitions still carry their individual node, fuel and revision records.

### Gateway delivery under load

#### sim_core orbital constellation

In Operator, choose **共享实况 → 实时数据链 → 轨道来源 → sim_core 轨道星座** and start the realtime workflow. If the physics demo is running, use **停止物理演示** first. The default constellation has 10,000 maneuverable spacecraft orbiting Earth. The 512-row display limit includes Earth. The Physics step setting controls the integration interval in simulation seconds. The display clock initially publishes at 30 Hz. The component's Realtime option enables wall-clock pacing.

Select **加载标准 Rail 星历（太阳系）** to use an adopted TOG_TRK1 or TOG_TRK2 file. Both Operator configuration pages accept the logical path `data/rails/solar_system_de440.trk`. With zero initial spacecraft the catalog contains the Rail bodies. Positive counts start on orbital shells around the moving Earth. The native Rail world uses DOP853, inherits the file epoch and ends at coverage expiry. With realtime pacing and at most 64 spacecraft the outer tick can cover up to 60 simulation seconds.

Use the Godot body editor to send `add_body` to the active streamer. A successful command returns the generation-qualified entity ID and publishes the new catalog and state immediately, including while paused. User-created spacecraft retain display slots and participate in future prediction and maneuver planning. The display limit counts both Rail bodies and spacecraft.

The streamer owns one native world. It packs a bounded roster into FP64 `TOG_KIN1` and sends a `create_bodies` on a roster change or a new TCP connection. Body IDs include their generation. The selection prioritizes the focus and flagship, then spacecraft in the camera interest sphere, then formation representatives. The frame header includes `tick`, `frame_sequence`, `total_sim_entities`, `displayed_entities` and the last event sequence. The gateway negotiates `the_orbit_game.kinematics.v1` and acknowledges each complete snapshot with `kinematic_received`. One frame can be outstanding and one newer frame can await delivery. The owner keeps stepping while a client is stalled or disconnected.

The catalog advertises `sim_core_protocol=the_orbit_game.sim-core.v1` and a per-run `stream_instance_id`. The gateway sends commands to the configured sim_core control endpoint when it matches the catalog, otherwise it uses the reverse TCP channel. The independent loopback control socket accepts the same newline-delimited requests with a 1 MiB limit, 32 outstanding clients and a two-second deadline. Each command carries `type=command`, a `command_id` and the stream instance. Editor `request_id` is also accepted. Entity mutations carry a generation-qualified `entity_id` and `expected_revision`. The owner applies them at a boundary and replies with the command ID, entity ID, revision and success or error. A repeated mutation with identical contents returns its recorded reply. Reusing an ID with different contents fails. The WebSocket's immediate `command_ack` acknowledges dispatch. The owner sends `sim_core_ack`, `maneuver_result` or `runtime_timing` after processing.

The editor uses `maneuver.preview` and an explicit `maneuver.commit` or `maneuver.update`. Reference and interactive queries preserve the confirmable preview. Pause, prediction, orbital coast, timed thrust and relative-velocity matching use the same owner. `sim_core.predict` accepts up to 32 entity IDs and 4,096 result rows. Godot requests forecast tracks for its selected bodies. Ordered `sim_core_events` carry contact, impulse, completion and fuel-depletion records. A client can resume with `sim_core.events` and its last applied sequence. The producer keeps receipts and events in a process-private temporary database for the duration of the run. Operator's complete REBOUND/Jolt demo continues to use its own contact authority.

The sim_core owner stages a candidate while validating the observation references,
sample budget and node projections. Dynamic observation tracks share one prediction
batch. Only a successful final validation publishes the new credential. A failed
candidate leaves the previous credential usable. Entity revisions and plan revisions
are checked separately. An update requires the active plan ID and its next revision.
The owner still handles these requests synchronously.

The `future_settings` command selects `adaptive_turns` (default 1.25 revolutions), `adaptive_horizon`, or `uniform`. `future_horizon` caps each forecast at seven days. `future_min_horizon` sets the earliest turns-based stop, and `future_turns=0` uses the full horizon. `future_max_angle_deg` accepts 0.5 to 45 degrees. The owner budgets up to 16,384 nodes across the selected spacecraft and their reference body. Each track has its own times and ends at its own turn, time, or node limit. The selected gravity reference covers the latest actual spacecraft endpoint.

Adaptive sim_core, Rail and REBOUND binary forecasts with velocity use `TOG_FT2\0`. The little-endian prefix `<8sII` contains the magic, JSON byte count and aligned payload offset. Each track's `offset` and `count` address rows of seven little-endian doubles ordered as `t,x,y,z,vx,vy,vz`. Position and velocity share the stream's position scale. Impulse limits arrive as equal-time knots or as separate `trajectory_events`. Godot aligns moving references in FP64 before rendering. The four-double `TOG_FT1\0` layout supports position-only producers and the explicit sim_core uniform forecast.

A legacy JSON subscriber to the compact kinematics stream uses a catalog prepared on first use and rebuilt after catalog or appearance changes. In the native backend the display library consumes the FP64 rows, computes orbit and gravity together, and writes the dynamic JSON fields. Modern subscribers receive the existing binary payload.

Each client has one WebSocket sender and a bounded outbox, including the
feed-thread handoff. Unsent `state`, `maneuver_state`, and text/binary
`future_trails` snapshots are replaced by the latest of the same kind between
ordering barriers. A slow client therefore may omit intermediate visual
samples; simulation integration, fuel accounting and executed maneuver history
are unaffected. Init, seek, maneuver events, command results and acknowledgments
retain their ordering and are never silently coalesced.

The outbox permits at most 256 messages and 64 MiB of encoded payload per
client; the single in-flight message counts against the same byte budget. A
send stalled for 10 seconds or an outbox overflow closes that client with
WebSocket code 1013; reconnect obtains the latest cached snapshot. Clients have
independent senders. Init clears old state/prediction caches so reconnect
cannot combine two stream generations, and a lost streamer connection clears
them as well.

### Streamer TCP delivery

The REBOUND and Rail streamers write TCP JSONL through one bounded writer
thread (`the_orbit_game.runtime.delivery.TCPSink`). The simulation thread hands over a
detached copy of each packet and never waits on encoding or a socket; the
writer owns JSON/`TOG_BIN1` encoding, sending and the command reader. Pending
data, including the frame being sent, is limited to 256 packets and 64 MiB of
charged size, one encoded frame to 16 MiB, and one frame's send to 2 seconds.
Incoming commands are limited to 256 lines and 1 MiB.

`--tcp-delivery` selects the consumer contract:

- `reliable` (default) never coalesces or drops a packet. Exceeding a budget,
  a send deadline or a lost peer fails the stream explicitly on its next
  write; it never blocks integration.
- `display` is for the gateway. Operator-managed streamers use it whenever
  they target the gateway listener. Unsent `snapshot`, `maneuver_state` and
  `future_trails` are replaced by the latest of the same kind before encoding,
  but never across a reliable packet. Overflow, a stalled send or a lost peer
  closes that consumer session instead: its unsent packets are discarded, the
  run keeps integrating, and the writer reconnects in the background.

After a display reconnect, the next simulation boundary emits a fresh baseline
before any later packet: `create_bodies` (with `stream_instance_id`,
`context_revision`, `event_sequence` and a new `metadata_revision`), the
current `snapshot`, `maneuver_state` and `runtime_timing`. Nothing queued for
the previous consumer crosses that cut. Display snapshots omit per-body radius,
visual, tag and display-name metadata; each carries the `metadata_revision` of
the `create_bodies` it depends on, and the gateway rejects a snapshot whose
baseline it has not received. The live producer writes every physical sample
to a separate reliable Jolt connection, including during a display disconnect.

A display TCP writer marks its `create_bodies` baseline with
`tcp_delivery: "display"`. For that revision, the gateway reader checks for
already-readable data before converting, deriving fields and encoding for the
client. It keeps the latest ordinary snapshot and maneuver status in wire
order, flushing when the socket has no more data ready or after an 8 ms drain
window. Exact-event samples, topology changes, predictions, binary frames and
control messages flush pending telemetry before delivery. Streams without the
marker and file replay retain per-packet processing. Velocity-derived display
acceleration uses the interval between delivered states.

The gateway WebSocket accepts a connection-local `display_subscribe` message
with `state_format` set to `the_orbit_game.live-state.v1`. On this connection an ordinary
enriched state can use binary FP64 rows. Other clients continue receiving JSON.
A reliable JSON `state_layout` precedes the first frame for a new layout. It
contains the format, a positive revision and each row's static metadata in wire
order, including its public index, identity, mass, radius and display fields.
A membership, ordering or metadata change publishes a new layout. A late
subscriber can bootstrap from a complete JSON snapshot before opting in.

A display producer can advertise `kinematic_format: the_orbit_game.kinematics.v1` in
`create_bodies`. The gateway opts in for that TCP session with a
`display_subscribe` reply naming the same format. A WebSocket subscriber can
also include this field. Ordinary kinematic frames pass through unchanged.
Each `TOG_KIN1` frame has a 24-byte prefix with four little-endian uint32s
(metadata revision, body count, JSON header length, aligned data offset).
The header contains the state time, authority and sampling metadata, including
a sparse `thrust_acceleration` map keyed by body ID in scaled stream units.
The payload has six little-endian FP64 values per body in the current topology's
wire order (position followed by velocity). TCP uses the existing `TOG_BIN1`
length envelope. A new session needs its own baseline and subscription. Exact
two-sided events remain ordered JSON. A successful time jump carries
`trajectory_break: true` on its destination snapshot. The snapshot is an
ordering barrier even when its seek acknowledgement follows it. Streams without
thrust telemetry report unknown non-gravitational acceleration. REBOUND supplies its system
energy in source units at `energy_time_s`, at most once per wall-clock second.

Each binary frame starts with the eight ASCII bytes `TOG_POS1`, then four
little-endian uint32 values for layout revision, row count, UTF-8 JSON header
length and data offset. The header is the original state object without its
bodies. Its end is padded to the next eight-byte boundary. Each row contains
`x y z vx vy vz ax ay az gax gay gaz ngax ngay ngaz` and the fourteen
orbit fields `a e inc Omega omega f P n h d v rhill r_peri r_apo`, all
little-endian doubles. Nonfinite slots decode to the JSON value null.
The entire frame uses one immutable layout and can replace older ordinary
frames within the same ordering boundary. Exact-event samples and frames
whose fields do not fit this schema travel as full JSON. Future-trail
binary messages keep their own magic and delivery rules.

For equatorial orbits the ascending node is set to zero. The argument of
periapsis is measured from inertial +X in the direction of motion. Circular
orbits use zero argument of periapsis and measure phase from the node or +X.
The periapsis distance uses angular momentum for every conic. Unbound orbits
have a null apoapsis and period. A numerically parabolic orbit also has a null
semimajor axis. The viewer subtracts its camera target in double precision
before transferring body and trajectory positions as Float32 GPU vertices.

A subscriber can request `state_protocol: "the_orbit_game.maneuver-state-delta.v1"`
on `maneuver.status`. A display TCP peer that accepts the request publishes a
full `maneuver_state` with a `state_revision`. Each subsequent
`maneuver_state_delta` carries the stream instance, context, event sequence,
authoritative `time_s`, previous `base_state_revision`, next `state_revision`,
and complete status rows for the changed craft IDs. A change to the context or
event sequence can have an empty row list. Coasting with unchanged status
needs no status packet. Position telemetry carries the advancing clock.

Deltas are ordering barriers in the bounded TCP and WebSocket queues.
Topology announcements and successful seeks publish fresh baselines. After a
TCP reconnect the producer resumes full packets until the new peer subscribes.
WebSocket subscribers joining mid-burn receive a materialized full baseline
with the time of its last authoritative maneuver sample. A newer position
sample can arrive before the next fuel update. Clients can resynchronize with
another `maneuver.status` request. On a negotiated feed, legacy WebSocket
clients receive a full state for each maneuver status change. Reliable TCP,
file output and command results retain the full-state schema.

The gateway feed bounds a JSONL line or binary payload to 16 MiB. It emits
`{"type": "stream_delivery", "connected": true, "stream_instance_id": ...}`
after the first baseline of each streamer connection and `connected: false`
when that connection ends. Commands whose response may have been lost in
between are reported as delivery-unknown; see
[native-maneuvers.md](native-maneuvers.md#分块交付与结果查询).

Trajectory geometry reuses GPU buffer capacity. Growing a trail disposes the
old geometry before allocating the replacement; clearing/removing a trail
disposes its current geometry. Updating a BufferAttribute must not abandon an
older allocation on every frame.

Regression coverage is in `tests/unit/test_gateway_delivery.py` (blocked
client, high-rate feed, ordering, binary predictions, reconnect and queue/send
limits) and `tests/sim_core/test_streamer.py` (real production gateway and headless Godot).
The managed-WSL diagnostic `tools/benchmarks/gateway_soak.py` accepts explicit
`--rail`, `--flight-core` and `--output` paths and reports separate windows of
Rail/enrichment/JSON timings and RSS. It reads the selected Rail without
adopting it or changing runtime configuration; it does not model a live dynamic
spacecraft, GPU, or client queues.

Read authoritative contact events in the Jolt/Operator log. Forwarding those
events to the gateway event feed is future work.

## Operator configuration and path semantics

The active schema is v4. Its mutable default is:

```text
<per-checkout WSL state>/installed-runtime/operator/config-v4.wsl.json
```

The Operator persists configuration atomically. The saved `gateway` section
uses `port` for the Godot WebSocket and `listenPort` for producer TCP.
The file reader upgrades old `dashboard.webPort` values and the bundled replay
path in memory. The next save writes the current fields only. Existing v1/v2/v3 files may be
read once as migration sources; they are retained and never modified or
deleted. Browser local storage contains UI preferences, not process commands or
runtime authority.

Portable relative paths resolve by prefix:

- `examples/...` resolves inside the immutable payload's tracked examples;
- `resources/...` resolves inside the immutable payload's tracked first-party
  resources;
- `third_party/ephemeris/kernels/...` resolves to the manifest-verified,
  machine-local upstream kernel store under the selected EphemerisRoot
  (default `<SourceRoot>\third_party\ephemeris`) and is exposed read-only to
  ephemeris tooling;
- `temp/ephemeris/...` resolves to disposable ephemeris cache: direct
  source-maintainer commands use `<SourceRoot>\temp\ephemeris`, while the
  installed runtime defaults to `<InstallRoot>\temp\ephemeris` and honors an
  explicit `<TempRoot>\ephemeris` mapping. Ephemeris conversion writes its JSON
  snapshot, REBOUND input, and candidate Rail here;
- `data/...` resolves inside the configured external persistent-data root and
  must not be used as the automatic ephemeris cache. A Rail explicitly adopted
  for long-term streamer/Jolt use lives under logical `data/rails/`;
- `bin/...` resolves inside the immutable artifact root;
- other relative component paths resolve inside the immutable app root.

Do not edit files inside the payload to change a command. Use Operator config
or rebuild the source that defines a default. Do not point a runtime component
at an unverified kernel, a download `.part`, or an arbitrary file outside these
roots.

## Runtime controls and maneuvers

Godot sends tagged commands through `flight/stream.gd`. The demo uses
one REBOUND control target for timing and seek. Runtime commands include

- time scale;
- output FPS;
- pause/resume;
- seek where the selected stream supports it;
- create-body, appearance and maneuver commands;
- future-trail parameters.

A committed maneuver reaches the runtime that owns the dynamic entity. It
updates authoritative state and velocity and returns in the live stream.
A draft or a preview has no effect on live execution.

Save sends `set_visual` with the stable `body_id`, a `request_id` and the complete
`visual` object. REBOUND and Rail apply the edit even while paused and send a
reliable `body_visuals` packet with `ok`, the same `request_id`, and a `bodies`
array of `{idx, body_id, visual}` entries. A rejected edit carries an empty array
and an `error`. New Godot clients receive the latest edits after their
initial state. A new streamer connection includes the current visuals in its
`create_bodies` baseline. Appearance edits preserve trajectory samples and
maneuver revisions.

`add_body`, `set_visual` and the stream catalog accept these optional visual fields.
`icon_size_px` controls the icon diameter (4 to 96 pixels).
`geometry_color` and `orbit_color` use sRGB `#RRGGBB` strings. Collision
radius and dynamics come from the body's physical properties.

Native maneuvers execute in vendored REBOUND IAS15 for both physical REBOUND
scenes and dynamic Rail overlays. Kinematic SPICE/Rail bodies cannot maneuver.
Physical units come from input metadata or explicit `streamer.inputUnits`;
display scaling never determines force or propellant units.

Plans contain stable segment/node IDs, impulses and finite burns, linear
thrust curves, and spherical direction curves. Direction modes include RTN/VNB
relative to a selected body, an inertial vector, and a fixed inertial target
point. The native module owns event boundaries and physical dry/fuel mass.
Each IAS15 world binds its own maneuver session. Simultaneous impulses read
the same pre-impulse state across spacecraft and then apply the velocity changes
in stable ID order. A burn immediately following an impulse on the same craft
observes the post-impulse velocity. Fixed targets retain their original inertial
frame across a change in the translating origin, including its velocity.

A preview runs in an isolated, bounded process using an authoritative
snapshot. Confirmation refers to its opaque token and exact plan revision.
Running revisions specify a future effective time; the previous plan keeps
executing until that boundary. Expired or stale confirmations are rejected.
Already spent fuel and executed history cannot be rewritten.

On disconnect, Godot discards local previews and pending requests.
A client must never automatically resubmit a commit. The owner can look up
a commit, update or abort whose response was lost by
`request_id` with `maneuver.result`. Saving/loading a plan never arms it. Operator v4 migrates v1–v3 files
read-only and translates an explicit old `future.gmatUnits` to `inputUnits`.

The protocol, persistence and renderer-independent KSP-style node interface
are specified in [native-maneuvers.md](native-maneuvers.md).

## Adopted orbital policies (P6)

Native IAS15 uses accepted-step display sampling and `single-v1` grouping.
The [P6 adoption record](orbital-mechanics-p6.md) used linear Rail data.
New candidates now default to Hermite for accuracy. Existing rails retain their
file policy. The P4 and P5 performance results still stand. Dependency grouping
and packed grouping remain opt-in diagnostics.

Internal prediction requests may explicitly select `exact-output-stops` for
compatibility; physical reference queries always use isolated exact propagation.
Unknown request or snapshot numerical policies fail explicitly. Prefix caches
include sampling policy and backend; a native failure never silently switches
to Python, another interpolator, or another grouping policy. Numerical context
changes invalidate old previews and require fresh confirmation. Existing JSON,
`TOG_BIN1/TOG_FT1`, legacy Rail reads and C ABI v1 remain supported.

Editing or cancelling a prediction invalidates its worker generation. The
resident worker checks the generation at integration and delivery boundaries.
Its mailbox drops stale results. A timeout or crash retires the worker. Dragging
a node can reuse a checkpoint strictly before its new boundary when the base
snapshot, preceding plan segments, backend and sampling policy match.

## JSONL stream protocol

The visualization protocol contains one JSON object per line.

### `init`

An `init` packet defines the gravity constant, body metadata, and optional
absolute-time basis:

```json
{
  "type": "init",
  "G": 6.6743e-11,
  "bodies": [
    {
      "idx": 0,
      "id": "Earth",
      "m": 5.97219e24,
      "r": 6378137.0,
      "tags": {"group": "planet"}
    }
  ],
  "time_basis": {
    "type": "seconds_since_epoch",
    "unit": "s",
    "epoch_utcgregorian": "21 May 2026 00:00:00.000",
    "epoch_et_seconds_tdb": 832723269.183,
    "source": "spice"
  }
}
```

### `state`

High-rate frames retain relative time:

```json
{
  "type": "state",
  "t": 12.5,
  "bodies": [
    {"idx": 0, "x": 0, "y": 0, "z": 0, "vx": 0, "vy": 0, "vz": 0}
  ]
}
```

Do not replace `t`/`time` with Unix timestamps or ISO 8601 strings. Absolute
time is optional, low-frequency stream metadata in `time_basis`; project-defined
epochs use `UTCGregorian` in `epoch_utcgregorian`.

### Future trails

Physical `future_trails` use the same native IAS15 snapshot model as maneuver
preview and include confirmed future burns and revisions. Prediction runs
asynchronously in a separate supervised persistent worker, bounded by `future_max_points`.
Unitless demonstration scenes retain ordinary copied-REBOUND future trails.
Large planetary and satellite Rail bodies remain kinematic and are sampled
from their validated rail instead of receiving maneuvers.

Operator-managed streamers use `--future-wire-format auto`. TCP future trails
use the existing `TOG_BIN1 <byte-count>\n` envelope with the supported FT1 or FT2 payload.
Both layouts store Float64 relative seconds and positions. FT2 adds velocity in the
same distance units per second. Gateway forwards these bytes through grouping and WebSocket
without decoding/re-encoding the point tree. File/stdout output and explicitly
selected `--future-wire-format json` retain JSON compatibility.

Physical future-trail scaling and packet construction run in the prediction
worker before its result is delivered. The flight loop only consumes the completed
packet after checking the context revision. This prevents dense prediction
serialization from blocking live integration; sample budgets and physics are
unchanged. `tools/benchmarks/rail_delivery.py` measures isolated Rail → Gateway
→ WebSocket arrival gaps with real dynamic-body creation, while `rail_epoch.py`
separates integration cost from elapsed simulation time. Run these diagnostics
through the managed WSL execution path; they are not substitutes for release gates.

#### Rolling Rail display forecasts

The gateway advertises `future_format="the_orbit_game.rail-window.v1"` with its TCP
`display_subscribe`. Clients opt in independently on their WebSocket. The
default Rail display path keeps the visible Horizon separate from coverage.
For a fixed grid anchored at simulation second zero, the producer aims for
one refresh interval of additional coverage plus the larger of two output
steps or two wall seconds at the current rate. It clamps the final knot
to the actual coverage limit. The grid spacing is at most Horizon divided
by Samples minus one, snapping to the source spacing when one more knot
suffices. Admission accounts for the whole window within the point limits.
Insufficient room for a window falls back to the full prediction. Caps can
shorten the margin. The display never extrapolates beyond the last knot.

`TOG_FT3\0` uses the FT2 prefix and seven-double rows. The header adds
`rail_window` with a generation ID, integer `first`, `append`, `stop`,
`capacity` and the last legal time `limit`. Grid index i denotes
`min(i * dt, limit)`. The receiver retains the half-open range
`[first, append)` and appends `[append, stop)` for each `kind="rail"`
track. The header's `t0` is the live prediction epoch. A baseline has
`append == first`. The next delta requires the same generation, roster,
spacing, limit and capacity, and the preceding stop must equal append.
Moving spacecraft use complete, independently timed native tracks in each
packet. Active plans and pending revisions use the full native FT2 path
with exact event sides. The optimization does not change integration,
physical contacts, preview or the sim_core turns-based stopping rule.

The bounded TCP writer keeps dependent updates in order. New TCP sessions,
seeks, topology changes and settings revisions reset the chain. The gateway
keeps one FP64 circular buffer per fixed track and materializes an FT2
baseline for late joins, legacy clients, explicit WebSocket
`{"type":"rail_window_resync"}` requests, or when a pending update would be
coalesced. A client missing a dependency discards that cut and requests
the latest complete window. The Godot client retains the fixed rail grid separately
from the displayed tracks so that inserted event samples do not alter delta offsets.

### Replay fixtures

Synthetic collision packets are allowed in explicitly documented
`examples/replays/` or tests. They are fixtures, never production collision
authority.

## Binary Jolt protocol

The demo enables the live output of `the_orbit_game.streams.rebound` with
`--jolt-port 7780 --jolt-dt <simulation-seconds>`. The Operator takes this
interval from `jolt.physics_dt`. It is independent of display FPS and
Gateway connectivity. Sampling includes the full simulation, even when the
Gateway hides the central body. Positions, velocities and sphere radii use
metres and seconds for a physical input with declared units. An unlabelled
archive keeps its native units. Both positions and radii are independent of the
Gateway's display scale settings.

All fields are little-endian with no padding.

| Frame | Contents |
|---|---|
| Live catalog `0x4A4F4C54` | uint32 count, then one entry per slot. Each entry is uint16 ID byte length, float32 positive sphere radius, then the UTF-8 ID bytes. IDs must be nonempty, unique and free of ASCII control characters below 0x20. Maximum 65,536 bodies and 16 MiB of ID bytes per catalog. |
| Live snapshot `0x4A4F4C44` | float64 simulation time, uint32 count, then one 52-byte row per slot in order. Each row holds a uint32 slot and six float64 values in `x y z vx vy vz` order. Live times are nondecreasing. Commands can publish a new state at the same time. |
| Discontinuity `0x4A4F4C52` | No payload. The immediately following snapshot supplies the destination poses of a seek. A missing or invalid snapshot terminates the stream with an error. |
| End `0x4A4F4C45` | float64 final simulation time. |

The first catalog and each replacement take effect with the next complete,
validated snapshot. Omitted IDs leave the world. Surviving IDs keep their
Jolt bodies and contact history even if the slot changes. Jolt uses
double-precision world positions and reports the two stable IDs in
`body_a.body_id` and `body_b.body_id` of a `the_orbit_game.jolt.collision_begin.v1`
event. Its `simulation_time_s` and `step` identify the completed sample. For
streamed contacts, `contact_time_s` gives the first contact along the sampled
segment. An endpoint-only contact uses the sample time. Begins within a sample
are emitted in contact-time order, with slot indices breaking ties.

In stream mode the default worker pool starts with one background worker.
At catalog boundaries Jolt sizes the pool to one worker per 512 bodies,
rounded up and limited by available hardware threads. An explicit
`--threads` value fixes the worker count for the run.

Native IAS15 supplies physical samples from each accepted trajectory window.
Without native dense output, REBOUND advances to each physical sampling time.
Between consecutive samples Jolt sweeps the two spheres using their relative
linear motion. The consumer computes relative positions in double precision
and clips long casts into the target's local frame. Curved paths are represented
by the sequence of sampled chords. A continuous pass produces one begin, including
when the bodies are already separated at the end of the interval. First poses,
radius changes and same-time updates are evaluated at their endpoint. Seek sends
the discontinuity marker, publishes its destination and restarts the sampling grid there.

The standalone `the_orbit_game.streams.binary` producer and existing recordings use
the fixed create frame `0x4A4F4C42`, followed by f64 snapshots or legacy
`0x4A4F4C53` snapshots with six float32 values per row, and the same end
frame. `--snapshot-format f32` writes the legacy snapshot format.
Both snapshot formats support the discontinuity marker. Older recordings
without the marker treat increasing sample times as continuous motion. Omitted
slots in a partial fixed-catalog snapshot hold their last supplied pose.

## SPICE rails and dynamic overlays

Large solar-system bodies should be converted to `TOG_TRK1` candidates,
explicitly adopted as durable Rail inputs, and sampled as kinematic bodies or
trigger volumes. Dynamically created spacecraft, probes, debris, and player
entities remain runtime-propagated.

Rail gameplay detects contact between two spacecraft and between a spacecraft
and the surface of a celestial body. The flight-object groups are `ship`,
`spacecraft` and `probe`. Other Rail entries with
a positive physical radius provide prescribed surfaces. A zero-radius entry
remains available as an origin or trajectory reference. A pure celestial
catalog skips contact queries. All celestial trajectories follow the original
ephemeris through an encounter. When a Rail contains both a planetary system
barycenter and a positive-radius track for the planet itself, only the planet
supplies that surface. A barycenter with a radius can stand in for a planet
whose track is absent. This uses the `spice_target` codes or standard planet
and barycenter names in the catalog. [NAIF body IDs](https://naif.jpl.nasa.gov/pub/naif/toolkit_docs/C/req/naif_ids.html)

The ratio of `--radius-scale` to `--position-scale`
converts stored radii to Rail position units. Both scales must be positive
and finite. The radius scale defaults to the position scale, so applying a
common scale preserves physical contact. Jolt checks candidate contacts
against double-precision sphere centres and radii with zero speculative
distance. A Rail `collision_begin` includes `penetration_depth` in the
file's position units. It is the penetration at the reporting substep for a
contact still in progress, and zero for a completed passage or tangency.

Standalone Rail also checks continuous motion between collision substeps,
including the final partial physics step. Each traversed pair of Rail knots
is checked once. Swept sphere bounds filter candidate pairs. Linear tracks
use their relative line segment, and cubic Hermite tracks use the extrema
of the squared relative distance to find every entry, including grazing
contact. Jolt confirms contact at a point on that same trajectory. The
consumer releases cached entries as simulation time advances.

The live Rail streamer starts one local `JoltConsumer --rail-flight-contacts`
child when the first flight object with a physical radius is present. The
streamer supplies the same spacecraft states used for the gateway, together
with the contemporaneous ephemeris. The sampler splits at accepted IAS15 step
ends, Rail knots and maneuver boundaries. A spacecraft follows the cubic
Hermite reconstruction of its endpoint positions and velocities in each
interval. The Rail retains its stored linear or Hermite policy. The
compatibility integrators supply output endpoint states. Display size, FPS
and trajectory decimation do not scale physical geometry.

The local stdin protocol uses little-endian fields. `C` carries a uint32
UTF-8 JSON byte count and a catalog array in stable source-index order.
Each entry contains `body_id`, `radius`, `group`, `interpolation`, and
optionally `spice_target`. `S` and `R` carry a float64 simulation time
and one contiguous `(body_count, 6)` float64 position/velocity array in
Rail units. A catalog append takes effect with a complete same-time pose.
A same-time velocity update starts the outgoing arc of an impulse. `R`
establishes the destination pose of a seek. Native collision records with
both source IDs go to the streamer's diagnostic log. EOF closes the child.

`simulation_time_s` and `step` identify the reporting substep time and its
enclosing physics step. `contact_time_s` gives the first touch for that
contact episode. Multiple entries within one substep are emitted in contact
time order, with source indices breaking ties. An initial overlap is reported
at the initial pose.

Upstream BSP/TLS inputs are not caches: their local authority is the ignored,
read-only `third_party/ephemeris/kernels/` directory and every accepted file
must match the tracked kernel manifest. First-party body constants remain in
`resources/ephemeris/body_constants.json`. Partial downloads, conversion JSON
snapshots, REBOUND outputs, candidate Rail files, and tests use logical
`temp/ephemeris/{downloads,outputs,rails,tests}` and may be deleted and rebuilt.
They never enter the immutable payload, Git, or a source ZIP.

Conversion and adoption are separate transactions. `ephemeris.convert` writes
only disposable candidates under `temp/ephemeris/`; it never overwrites a Rail
that components already consume. The explicit "adopt generated Rail" action
must validate the complete candidate, stage a copy inside the selected
DataRoot, and atomically replace the canonical durable target under
`data/rails/`. Only after promotion succeeds may the Operator update both
streamer and Jolt to the durable path. A missing, invalid, interrupted, or
failed promotion leaves the previous durable Rail and configuration unchanged.
The adopted Rail remains external user/machine data and is excluded from Git,
the immutable payload, and source releases.

For rail streams, `--dynamic-backend rebound` is the normal overlay backend.
Rail bodies provide external gravity but remain kinematic. `rk4` and `constant`
are explicitly selected debug modes; native failures never select them automatically. See
[resources/ephemeris/README.md](../resources/ephemeris/README.md) for data
preparation.

## Prediction process boundary

Only the authoritative streamer accepts a committed maneuver. Prediction
processes receive immutable snapshots, have bounded sampling and a timeout,
and cannot mutate live spacecraft or plan storage. A failed or crashed preview
returns a structured error; its owned process is reaped and the streamer
continues. See [native-maneuvers.md](native-maneuvers.md).

Editor predictions return from the persistent worker as ordered binary chunks
of at most about 256 KiB of states, each written within 2 seconds, followed by
a terminal manifest. The service's reader thread validates and assembles one
generation at a time within 32 MiB and 262144 body states. A worker that cannot
complete a frame stops rather than appending to a partial frame, and the
service reports it as a crash and replaces the worker. Rejected, duplicated,
reordered, stale-generation or incomplete chunks never publish a complete
result.

The IAS15 service advertises `maneuver_capabilities.progress_protocol` as
`the_orbit_game.prediction-chunks.v2`. A client requests this exact value in
`progress_protocol` to receive new rows with placeholder arrays for nodes,
events and craft records and an empty final-state map. The terminal manifest
carries the applicable complete metadata once. The descriptor schema stays
fixed for the request. A v1 request retains its previous progress metadata.
Clients without a negotiated chunk protocol receive a single complete reply.
The request stays cancellable until the last chunk and the final reply.
Only successful terminal publication can expose a token or a successful
receipt. Local Flight also requires an isolated Jolt review before publication.
Its shared review queue admits up to four jobs and 128 MiB of charged packets.

Single-group Rail FT2 and rolling FT3 predictions retain bounded read-only
IAS15 windows for up to six refinement rounds. New timestamps query those
windows. If coverage runs out, replay starts at a complete checkpoint or
the original snapshot. Display refinement never changes exact reference stops.

### Accepted IAS15 trajectory sampling (P3)

Native IAS15 JSONL display streams advance to deterministic simulation-time
control windows, truncated at physical events. Real-time windows span
`0.05 * time_scale` simulation seconds. A sealed trajectory can end earlier at
its storage limit or a maneuver boundary. Non-real-time and formal prediction windows
span at most 300 seconds. Interactive prediction retains 30-second advancement
checks and its cooperative work budget. Output counts, display FPS and camera
changes do not select integration endpoints. Exact isolated reference queries
and the explicitly labelled `exact-output-stops` compatibility policy retain
their previous behavior. Compatibility mode is not P3 structural acceptance.

`sampling_kind: ias15-accepted-trajectory-v1` identifies the accepted-step
polynomial policy. Predictions carry a `trajectory_id` derived from their full
physical snapshot, plan, interval and numerical policy. Live block identities
are scoped to the stream instance, context revision and accepted-step sequence.
`sample_kinds` identifies each prediction-grid row: 0 = exact accepted state,
1 = display polynomial query, 2 = exact event, 3 = isolated exact/reference or
compatibility query. Live snapshots use the singular `sample_kind` field.
`authoritative_time_s` identifies committed physics time; JSONL `time` and
Gateway `t` remain the requested display time. Maneuver freshness uses the
authoritative time.

`trajectory_events` contains ordered `{time_s, kind: "exact-event", continuous,
left, right}` records. Each side maps body IDs to `[position, velocity]` vectors,
in SI for maneuver predictions and stream-scaled units for snapshot/future
packets. Both sides are mandatory and count against point/byte budgets separately
from the requested display grid. Insufficient budget fails the request. Native
sampling does not extrapolate outside its sealed coverage. Event snapshots are
reliable ordering barriers through both TCP and WebSocket delivery; historical
and predicted geometry split at the two sides, including continuous force or
revision boundaries. History compaction preserves retained event-side points.

Gateway and Operator timing commands add `output_scope: "display"`. The live
producer applies `output_fps` to its display stream. Its Jolt samples stay on
the configured simulation-time grid across FPS changes, time-scale changes and
pause/resume. Standalone binary producers ignore display-scoped FPS and retain
their direct unscoped controls. Responses with `output_role: "physical"` do not overwrite Gateway
display FPS. `TOG_BIN1`, `TOG_FT1`, P2 generation/sequence/coverage validation,
preview confirmation, fuel commitment, revision boundaries and Jolt contact
authority remain unchanged. Partial prediction chunks never acquire a token.

Implementation and measured acceptance are recorded in
[orbital-mechanics-p3.md](orbital-mechanics-p3.md).

### Independent Rail groups (P5, opt-in)

The default is `single-v1`. Maintainer Rail-stream diagnostics can explicitly
select `--rail-grouping rail-dependencies-v1 --rail-group-workers 1` (or 2/4
workers); the corresponding WSL process environment overrides are
`THE_ORBIT_GAME_RAIL_GROUPING` and `THE_ORBIT_GAME_RAIL_GROUP_WORKERS`. These are numerical diagnostic
settings, not new root runner commands or an Operator adoption action. A
Windows-shell environment variable is not implicitly forwarded into WSL.

Only native IAS15 Rail sessions with zero internal gravitational mass and no
foreign force callback qualify. Stable-ID dependency components include active
and pending-plan dynamic references; shared kinematic Rail sources create no
edge. Unknown dependencies and pairwise distance termination conservatively
join the bodies. Ordinary coupled REBOUND sessions retain their shared solver.
Each group owns a full integrator, force workspace and Rail query cache.
Only read-only file pages are shared. With `rail-dependencies-v1`, more than
256 components coalesce into one group. The experimental
`--rail-grouping rail-packed-v2` assigns whole components, largest first,
to at most eight workspaces. Stable IDs break ties independently of worker
count. This changes the shared IAS15 step choice and the snapshot identity.
Both group policies reject more than 4096 particles, differential pairs
and rigid member aliases. Local Flight keeps `single-v1`.

All components checkpoint and commit at the same existing control/event boundary.
Any failure restores every complete integrator; the parent accepted-state mirror,
fuel ledger, history and previously sealed trajectory remain unchanged. Reaching
a per-group trajectory resource bound before the common endpoint fails the
transaction instead of publishing mixed epochs. Staged trajectory quotas sum
to at most 16 MiB, with another 16 MiB for the previous sealed window. Each group
also retains at most 4096 accepted steps. Snapshots carry `rail_grouping` and
complete `group_states`, stable particle mappings and force signatures. Policy
changes invalidate preview context; topology changes happen only at accepted
boundaries and preserve unaffected complete workspaces. Queries require all
groups' accepted coverage and never advance a group for a display timestamp.

An opt-in process reuses at most three native background threads plus its caller.
Workers own distinct simulations; invocations of that pool serialize. The
existing isolated preview and future processes each stay on one numerical lane,
so a runtime reserves at most four live plus two prediction lanes. This is a
fixed concurrency reservation, not OS scheduler priority or a global budget for
multiple runtime instances. Prediction process supervision remains responsible
for cancellation/crash isolation. Parallel correctness is tested, but parallel
performance promotion requires a demonstrated sequential grouping benefit.
The optional sealed-trajectory and single-world Rail force diagnostics use
the same pool. Production leaves these lanes disabled. See the
[migration results](maneuver-cpp-migration-results.md) and
[P5 implementation and acceptance](orbital-mechanics-p5.md).

## Maintainer diagnostics

The root commands remain preferred. When isolating a stream module, run it in
the managed WSL shadow with an explicit source import path. For example, this
prints JSONL to the terminal without starting the gateway:

```powershell
.\tools\wsl\run.ps1 -WorkspaceRoot $PWD.Path -DevArguments @(
  "exec", "--", "bash", "-lc",
  'export PYTHONPATH="$PWD/src"; exec python -m the_orbit_game.streams.rebound --input examples/inputs/many_body_100.bin --include-static-source --t-end 1 --dt-out 0.2 --mode stdout'
)
```

To isolate the verified Jolt listener after a build:

```powershell
.\tools\wsl\run.ps1 -WorkspaceRoot $PWD.Path -DevArguments @(
  "run-jolt", "--config", "Release", "--", "--port", "7780"
)
```

These commands operate in the development shadow and do not represent the
installed full-demo lifecycle. Do not use Linux Git or modify their working
directory.

## Frontend state boundaries

The installed web build contains only `operator.html` and its assets. The Vue
launcher owns editable configuration, process status, command previews and logs.
Its authenticated control API runs on 8787. The stream gateway serves no pages.

Godot owns the flight menu, session state, map, selection, history and maneuver
editor. Local flight sessions and shared streams use different connection
lifetimes. Closing a local session releases its world. Disconnecting from shared
data leaves the gateway, the producer and confirmed maneuvers running.
The flight decoder keeps FP64 coordinates until reference-frame subtraction.

## Versioned Rail ephemeris (P4)

Interpolation is part of the file's physical identity. `TOG_TRK1` retains each
legacy consumer's linear interpolation and boundary behavior. Missing policy,
`linear_or_hermite_runtime`, and `linear-v1` mean the same legacy policy; other
policy names fail explicitly. There is no per-consumer interpolation override.

Hermite files use `TOG_TRK2`, JSON `schema: the_orbit_game.trajectory_rails.v2`, `version: 2`,
and `interpolation: hermite-v1`. Old readers reject the distinct magic. Both
formats have eight magic bytes, a little-endian uint32 JSON byte length, UTF-8
JSON, and little-endian Float64 data in `[frame][body][x,y,z,vx,vy,vz]` order.
The header is bounded to 4 MiB. V2 requires two or more knots, positive finite
representable intervals, finite states, consistent counts/coverage, unique body
IDs, explicit position/velocity/time/mass units, frame/observer/aberration mode,
absolute epoch and ET/TDB epoch, and source provenance. The last knot is exactly
`t_end_seconds`; the preceding knots are `t_start_seconds + i*sample_dt_seconds`.
`duration_seconds` equals end minus start. Outside-coverage queries fail, and
runtime startup and complete predictions validate their requested coverage first.

The opt-in SPICE generator records the **actual representable ET offsets** for
the interval and final time; `requested_sample_dt_seconds` and
`requested_duration_seconds` retain the requested values. A shortened final
interval uses its actual endpoint difference. If uniform knot offsets cease to
be representable at that absolute ET, generation fails explicitly. The legacy
generator's timing and linear interpretation remain unchanged.

For an interval of length `h`, use `u=(t-t0)/h`, `d=p1-p0`, `c1=h*v0`,
`c2=3*d-2*c1-h*v1`, and `c3=-2*d+c1+h*v1`. Then
`p=p0+u*(c1+u*(c2+u*c3))` and `v=(c1+u*(2*c2+3*u*c3))/h`.
Exact knots return the stored state. Local time and position differences reduce
cancellation; velocity is the derivative of the same position polynomial.
The result is C1, with no claim of C2 continuity. See the
[NAIF Hermite definition](https://naif.jpl.nasa.gov/pub/naif/toolkit_docs/C/cspice/hrmint_c.html)
and [CSPICE ET/state conventions](https://naif.jpl.nasa.gov/pub/naif/toolkit_docs/C/cspice/spkezr_c.html).

`streams/rail_table.py` owns Python parsing, validation and reference evaluation.
Jolt and flight core share `rail_interpolation.h` and strict v2 metadata parsing.
The struct layout is unchanged. Rebuild with the renamed C symbols. `the_orbit_game_fc_rail_v2` adds the versioned coverage contract,
and the old entry rejects new magic. Every simulation owns its writable state
and current-interval coefficient cache; read-only file mappings share OS pages.
Selected-body display/reference reads do not alter the force callback cache.
Reverse, repeated and non-monotonic IAS15 trial queries have the same semantics.

One opened descriptor supplies the header, full content SHA-256, validated data
and native mapping. A sealed descriptor includes digest, format/policy, coverage,
time basis, units and frame. Workers compare the expected descriptor after
opening a file; snapshots and force calls do not repeatedly hash a live Rail.
Private frozen-snapshot transport carries the access path outside the physical
identity, with a `CDR4` length-prefixed UTF-8 access envelope. Changing a path to
identical bytes does not change the physics identity. Content or policy changes
invalidate prefix/preview/future/trajectory generations; confirmation of a token
from an old physical context fails.

New candidates default to `--rail-interpolation hermite-v1`. Operator persists
the choice as `ephemeris.railInterpolation`. Existing ephemeris settings
without an interpolation field retain `linear-v1`.
The choice applies only when generating a candidate in logical `temp/ephemeris/`.

Adoption and managed starts share the command lock. An active streamer or Jolt
using the target Rail, or active generation, causes a stop-before-adoption error.
Adoption validates the whole candidate and derives time/units from its header,
stages and verifies it inside DataRoot, and commits the Rail plus configuration.
The adjacent `*.rail-transaction.json` journal retains the old configuration and
a checked backup of the old Rail. Pending transactions roll both files back;
committed transactions finish cleanup. Rollback completion is journaled before
removing its backup, so recovery itself is repeatable. Cancellation waits for
filesystem work and rollback before releasing startup/config locks. Startup
recovers the journal before loading configuration. No running hot switch or
automatic adoption is provided. P4 measurements and limitations are recorded in
[orbital-mechanics-p4.md](orbital-mechanics-p4.md).

## Troubleshooting

### `start` says the build is stale

Run the exact command it prints, normally:

```powershell
.\the-orbit-game.ps1 build -Config Release
```

Do not edit manifests or switch `current.json` manually.

### A fixed port is occupied

Run `the-orbit-game.ps1 stop`. If `doctor` still reports an owner, inspect that PID; The Orbit Game
will not stop it without ownership evidence.

### Godot cannot connect to a live stream

Check the `gateway` and `streamer` logs in the Operator. Start shared data
or an independent gateway before choosing **连接实况**. The live workflow waits
for the first body catalog. Independent sources must provide their own data.

### Jolt is ready but the stream has no collision event

Use the Jolt log for authoritative contact events in the physics demo.

### `import rebound` fails

Follow the two sequential vendored installation steps in
[windows-wsl-install.md](windows-wsl-install.md). Do not install PyPI
`rebound`.

### Native maneuver requests fail

Check `maneuver_capabilities.reason`, physical input units, IAS15 selection,
the dynamic target, scene frame, available fuel and time coverage. An expired
preview needs a later effective time or paused planning. A crashed/timed-out
preview can be requested again; it does not require restarting the streamer.
