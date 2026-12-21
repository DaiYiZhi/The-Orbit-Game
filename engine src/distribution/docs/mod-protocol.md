# From a mod command to a frame

[English home](../README.en.md) · [Applications](application-mods.md) · [Controller ABI](controller-api.md) · [完整中文协议](../server/README.md)

This page is for authors of applications, custom clients and Viewer panels. A panel normally calls `api.mod_command` or `api.send`. OrbitViewer fills the session and request fields, serializes requests, validates frames and sends frame acknowledgements. The messages below show what happens at the server boundary.

## Connect to a local session

The launcher starts `bin/orbit_server` with trusted `--mod DIR` arguments, at most one `--application DIR` and optionally `--jolt EXE`. The server listens on an assigned port on `127.0.0.1`. Its first stdout line contains `port`, `path`, `protocol` and a secret `key`. Read the line through a private pipe. Do not print it in logs, save it in project files or put the key on a command line.

Connect to `ws://127.0.0.1:<port>/flight` and send this text message within five seconds, replacing the placeholder.

```json
{"auth":"<key>","protocol":"orbit.sandbox.v1"}
```

Expect `init` followed by a binary `TOG_KIN1` frame, even for a paused world with zero bodies. Remember `stream_instance_id` and `metadata_revision` from `init`. A reconnect starts a new world. Use the actual returned values in all examples below.

For each body, `body_id` identifies the object, `generation` distinguishes replacements, `idx` selects its row in this catalog, and `id` is a display name. The catalog's `m` is gravitational mass. Read the current inertial mass from `header.mass_kg[idx]`. On a new catalog invalidate cached row indices and wait for the next valid state.

### The frame that unblocks the next command

Acknowledge every valid kinematic frame, including the first empty one. Use its actual sequence number.

```json
{"type":"kinematic_received","stream_instance_id":"<session>","frame_sequence":1}
```

There is one outstanding state frame per connection and a six-second acknowledgement deadline. The server pauses further simulation work while waiting. A command acknowledgement, a query page and a progress hint do not earn a new frame credit.

## Example with a native controller

Start a fresh sandbox server with `sunlight` enabled. The first example uses a private client without the workbench's automatic demo. Send one request at a time. Wait for `command_ack`, process any `flight.event` and replacement `init`, then acknowledge the new state before sending the next line. If the catalog already contains the target, use its actual generation instead of the example's `1`.

```jsonl
{"type":"command","stream_instance_id":"<session>","request_id":"make","command":"body.spawn","body":{"id":"probe","inertial_mass_kg":2,"radius_m":1}}
{"type":"command","stream_instance_id":"<session>","request_id":"force","command":"mod.command","mod_id":"sunlight","verb":"force","body":{"id":"probe","generation":1},"args":[4,0,0]}
{"type":"command","stream_instance_id":"<session>","request_id":"tick","command":"clock.step","ticks":20}
{"type":"command","stream_instance_id":"<session>","request_id":"release","command":"mod.command","mod_id":"sunlight","verb":"disable","body":{"id":"probe","generation":1},"args":[]}
```

With no other bodies, a probe starting at rest has `x = 1 m` and `vx = 2 m/s` after these 20 ticks. A fixed `sunlight.force` needs no Sun. A pressure-mode `sunlight.enable` does.

A normal command carries a unique `request_id`. Check `ok`, the returned time and any `error`. The same ID and identical bytes replay the stored reply without another state frame. Different bytes under the same ID cause `request_conflict`. Use a new ID after correcting a request. Optional `basis_frame_sequence`, `basis_context_revision` and `metadata_revision` reject stale work. Application sessions require `metadata_revision` for commands.

| Operation | Important fields and behavior |
|---|---|
| `body.spawn` | Supply `body.id`. Optional fields include Cartesian initial state, masses, shape radius and offset, XYZW orientation, angular velocity and six inertia components in xx, yy, zz, xy, xz, yz order. |
| `body.remove` | Supply `body.id` and `body.generation`. A new body reusing the name needs a new handle. |
| `clock.step` | 1–200 integer `ticks` while paused. One tick is 0.05 simulated seconds. Applications may use their own step command. |
| `runtime_timing` | Set `paused`, positive finite `time_scale` or an absolute future `until_s` from a paused, acknowledged state. A seek automatically pauses at its target. Watch the timing message and final state. |
| `mod.command` | Supply `mod_id`, local `verb`, a body handle and at most 64 finite numeric `args`. Successful commands return numeric results. |
| `mod.disable` | Remove the instance using `mod_id` when the server was started with `--allow-disable` and policy allows it. |
| `app.command` | Use application-defined `verb` and `args`. Replacing a world clears subscriptions and increments the catalog revision. |

One request may commit several physics windows. A failed later window leaves the earlier committed time intact. When live advancement fails, `runtime_timing` reports `error="step_failed"` and the server publishes the last committed state. Reconcile with that state before retrying.

## Read status without streaming the whole fleet

A subscription replaces the whole previous list. Each topic calls the registered read-only `status` verb for one body generation. The following request suppresses optional angular metadata. The orientation dynamics and Cartesian state rows continue to be computed.

```json
{
  "type":"command", "command":"subscribe", "request_id":"watch",
  "stream_instance_id":"<session>", "version":1, "angular":false,
  "topics":[{"topic":"mod.status","mod_id":"sunlight","body":{"id":"probe","generation":1}}]
}
```

Read `subscription.topics` in the next state header. A successful topic includes a numeric `result`. A failed reading carries `ok=false` and `status_unavailable`. Up to 16 distinct topics can be active. Removing a body or disabling a controller drops matching topics. Use `topics: []` to clear all. Omit `angular` to restore angular metadata.

A Viewer panel can usually use `api.status("sunlight")`. Viewer already manages subscriptions for the selected body. A second independent subscription writer would replace its list.

## Choose the right request path

| Path | Use for | Retry behavior |
|---|---|---|
| Ordinary command | Spawn, confirmation, revision and other durable actions | Replay identical bytes with the same ID for the original receipt. |
| `app.query` | Approved read-only pages, status or search progress | Increment `query_sequence` and use `request_id="query-N"`. Old sequences are rejected. A query replies without a new state frame. |
| `control_stream=1` | Timing and high-rate setpoints explicitly permitted by the application | Increment `control_sequence` and use `request_id="control-N"`. Only the most recent identical request can replay its receipt. |
| `seek_reports=1` | Progress during a long `runtime_timing` seek | Include `seek_reports: 1` with `until_s`. Use `seek_progress.t` only for a progress indicator. |

Both sequence spaces start at positive integers. The prefixes `control-` and `query-` are reserved. A setpoint can wait behind a pending state frame. A second pending setpoint may be rejected with `control_pending`. Coalesce replaceable targets at the client. Keep explicit confirmation on the ordinary command path.

Ordinary receipts are bounded by 4,096 entries or 64 MiB. A pause-only timing command remains available at saturation. A state frame is normally sent after roughly 400 ms of seek work and on pause, failure or completion. The exact cadence depends on the cost of an application batch.

## Binary layout

All sizes and offsets are in bytes. Integers and FP64 values use little-endian order. The JSON is UTF-8. Check lengths and offsets before allocating or consuming payloads. The limit is 8 MiB per server frame, 256 KiB per client text message and 4,096 bodies in the desktop catalog.

| Field | Kinematic frame | Query reply |
|---|---|---|
| First 8 bytes | `TOG_KIN1` | `TOG_QRY1` |
| Following uint32 values | Catalog revision, body count, JSON byte length, data offset | JSON byte length, data offset |
| JSON starts at | 24 | 16 |
| Data starts at | Round `24 + JSON length` up to a multiple of 8 | Round `16 + JSON length` up to a multiple of 8 |
| Payload | 48 bytes per body in catalog order, `x,y,z,vx,vy,vz` in m and m/s | Application-defined bytes attached to a successful `command_ack` |

For KIN1, validate the session, revision, increasing frame sequence, row count and finite values. The JSON header includes `t`, `mass_kg` and optional orientation, center, angular velocity and angular momentum arrays. Staged rotors can supply a body-ID map of current `inertia_kg_m2`. A `contact.begin` event comes from Jolt. Interpolated positions are for drawing only.

The optional boolean `trajectory_break` marks the first state frame after one or more velocity impulses. Seek progress does not consume this flag. Discard interpolation history at a break or catalog change. For a same-time state with identical motion, acknowledge the new frame but keep the presentation clock. Older servers may omit the flag.

### OrbitGame forecast example

With the ferry level loaded and paused, replace the example session, revision, ID and generation. Check that `init.query_blocks` is 1 before requesting packed results.

```json
{
  "type":"command", "command":"app.query", "verb":"forecast",
  "stream_instance_id":"<session>", "metadata_revision":2,
  "request_id":"query-1", "query_sequence":1, "accept_block":true,
  "args":{"body_id":"SC-01","generation":1,"horizon_s":3600,
          "intervals":96,"paged":true,"adaptive":false,"all":true}
}
```

The first result supplies `columns` with the anchor first. Retain it even if the first page only reports progress. While `more` is true, send `forecast.next` as a new query with `args.cursor` from the reply. Repeat `accept_block=true` for packed continuations. Use `forecast.cancel` with the cursor to discard the branch. An empty page can be a JSON progress acknowledgement.

For `packed=1` let `n = count`, `w = columns.length` and `g = gaps`. The payload size is `8 × n × (1 + 8 × w) + 4 × g`.

1. Read `n` FP64 timestamps.
2. For each column in order, read `n` consecutive FP64 rows of `t,x,y,z,vx,vy,vz` followed by `n` FP64 masses.
3. Read `g` uint32 indices. Divide each by `w` for the page-local time index and take the remainder for the column. It marks the right endpoint of an interval where interpolation must stop. Row zero can refer back to the previous page.
4. Apply impulse metadata separately. A complete valid result can replace the prior display. A canceled or stale result cannot.

The server frames the reply, the Viewer validates the envelope and the game checks its own columns and gaps. Follow the data through [server/main.cpp](../server/main.cpp), [the Viewer decoder](https://github.com/DaiYiZhi/OrbitViewer/blob/main/frontend/kinematics.gd), [the producer](../mods/orbit_game/backend/forecast.cpp) and [the game reader](../mods/orbit_game/frontend/classic/forecast_block.gd).
