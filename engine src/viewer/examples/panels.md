# Viewer front-end API for mod authors

[First panel](README.md) · [Breeze walkthrough](breeze/README.md) · [Bundled packages](built-in-mods.md) · [Host implementation](../frontend/host.gd)

This is the API 1 contract used by OrbitViewer 0.10.0. Read state through the `api` object passed to `mount`. The Viewer owns the WebSocket, its request queue and frame acknowledgements. A mod owns its controls, visualization resources and any work it starts.

## Manifest and discovery

The launcher loads a front end from `frontend/mods/<id>/frontend/` relative to the Viewer installation. Inside Godot, the path is `res://mods/<id>/frontend/`. A native library may live under either root. The UI is always local to Viewer.

```json
{"id":"attitude","api":1,"entry":"main.gd","requires":["attitude"]}
```

- Match `id` to the folder and the argument of `--frontend`. Use lowercase letters, digits, underscores, dots and hyphens. Start with a letter, avoid a final dot or two consecutive dots, and stay within 96 characters.
- Set `api` to the number 1 and `entry` to `main.gd`. The script must instantiate a Node with `mount(host)` and `unmount()`.
- `requires` is an array of **native controller IDs** that must be active in this session. Use an empty array for a standalone display. Front-end dependencies and service names do not go here.
- A paired application declares `"application":"orbit_game"` or its own application ID. An optional `test_entry` names a local GDScript file such as `test_game.gd`. It is selected when this ID matches the active application.
- Explicit launch selections replace the profile. `--application ID` adds the matching front end automatically. `--backend ID` alone only loads the native controller. Never put paths into ID fields.

## Lifecycle and signals

The host validates the first catalog and frame, sends the frame acknowledgement, emits `snapshot` and then mounts the initial front ends. Draw once during `mount` if data is ready. Connect signals for later changes. Workbench can queue demo creation before another mod mounts, so expect an empty world followed by several catalog changes.

| Signal | Useful response |
|---|---|
| `catalog_changed()` | Invalidate row indices, cached geometry and selections tied to the old generation. Wait for a matching snapshot to read rows. |
| `snapshot()` | Consume one committed frame. Read `api.header`, `api.rows` and `api.time_s` together. |
| `selection_changed(id)` | Clear target-specific displays and wait for a new status reading. An empty string means no selection. |
| `reply(packet)` | Match `request_id`. Check `ok` and read `result` or `error`. A later frame may still be pending. |
| `timing_changed()` | Read `paused`, `time_scale` and `until_s`. |
| `step_failed()` | Show the failure and wait for the last committed state. A partially successful advance can have moved time forward. |
| `event_received(event)` | Show a committed event, for example `contact.begin` from Jolt. |
| `connection_changed(status)` | Handle a transition such as `ready` or `disconnected`. The initial ready signal can precede your mount. |

`api.frontend_choices()` gives the launch-time allowlist. `frontend_ids()` gives the currently mounted subset. `enable_frontend(id)` and `disable_frontend(id)` return a Boolean. When a required native package disappears, Viewer unmounts the dependent front end. It calls `unmount()` and frees the mod node. Disconnect signal handlers, finish or cancel outstanding work, remove nodes added under `api.panels` or `api.viewport_3d`, and clear your paths, models and materials. Do not free the host.

## Localizing a panel

Viewer discovers UTF-8 gettext files in `frontend/i18n/` for the host and
`frontend/mods/<id>/frontend/i18n/` for each selected mod. Copy the
[Breeze catalog](breeze/frontend/i18n/en.po) as a starting point. The file
name and the `Language` header must match. For example, save this as `fr.po`.

```po
msgid ""
msgstr ""
"Language: fr\n"
"Content-Type: text/plain; charset=UTF-8\n"

msgid "施加"
msgstr "Appliquer"
```

Restart Viewer and choose the language in the workbench or in flight settings.
The default is Simplified Chinese. The selector persists its choice in
`user://orbit_viewer_locale.json`. Set `ORBIT_LOCALE` to an installed code
to override the saved choice at startup. Files may use a language, script and
region such as `zh_Hant_TW.po`. If a package lacks that exact catalog, Viewer
tries the language alone. Missing messages use the original source text.

Each mod node inherits its own domain. Ordinary labels and buttons translate
their source text automatically. Attach any separate panel or viewport
overlay with `api.locale.attach("breeze", panel_root)` after creating it.
The shared controller panel does this for you. Use `tr("…")` on the owning
node before formatting dynamic strings or drawing text. Connect
`api.locale.changed` to a method taking one locale code and refresh any
cached captions in place. Read `api.locale.current` for the current code.
To offer a selector in a custom UI, add `api.locale.picker()` to a container.

The loader accepts singular, context-free messages and a maximum of 4 MiB
per file. Keep printf conversions and named placeholders in their original
order. Viewer skips mismatched entries. Keep identifiers, physics values,
user text and ship names separate from display strings. Use
`Node.AUTO_TRANSLATE_MODE_DISABLED` for literal data controls. Never branch
on a translated caption. Use stable IDs or item metadata for commands.

## Reading a state

| Value | Meaning |
|---|---|
| `api.ready_state` | The current roster has a corresponding committed frame. |
| `api.bodies`, `api.body(id)` | Ordered catalog and lookup. A missing ID gives an empty dictionary. Use `body_id` as a key, `id` for display, `generation` for identity and `idx` for row access. |
| `api.selected`, `api.select(id)` | Current body ID and selection setter. Changing selection updates status subscriptions. |
| `api.rows` | `PackedFloat64Array` in `x,y,z,vx,vy,vz` order. Offset is `6 * idx`. Positions use meters and velocities use m/s. |
| `api.header` | Frame metadata. `mass_kg[idx]` is current inertial mass. The catalog's `m` is gravitational mass. Orientation uses XYZW. Optional angular fields can be absent. |
| `api.status(id)` | Numeric status array for a subscribed controller on the selected body, or an empty array while unavailable. |
| `api.mods`, `api.commands` | Active native IDs and qualified command names. Check both before enabling a control. |
| `api.has_app(id)` | Whether this application owns the current session. |
| `api.idle()` | Connection ready with no outstanding request, queue or expected follow-up frame. The simulation may still be running. |

Use `body_id` plus generation and the current catalog when matching replies. A replacement scene can reuse both the ID and generation. Clear pending application-specific UI state on replacement. Treat shared arrays and dictionaries as read-only. Copy the values a background task needs, then publish results on the scene thread after checking the current identity again.

The host requests up to 16 `<mod_id>.status` readings for the selection. Mounted IDs with a registered status command are eligible. The readings are delivered in the state header. Empty data differs from an explicit disabled reading. Let the host own `subscribe` because each subscription request replaces every topic.

## Command panels

For a native controller with the same ID as the panel, [`styles/panel.gd`](../frontend/styles/panel.gd) implements the request lifecycle. See [Breeze](breeze/README.md) for a complete example.

| Method or field | Use |
|---|---|
| `setup(host, key, title, tint)` | Build a card under the side panel, connect host signals and call `_sync`. You can override `refresh`, which may run before your fields exist. |
| `controls`, `action(parent, title, handler, primary)` | Add controls and register buttons for automatic disabling when selection is missing or a request is pending. |
| `submit(verb, args)` | Queue one controller command for the current body. The base class stores the verb, target, generation and request ID. |
| `accepted(verb, result)` | Process a matching successful reply. Examples include displaying estimated final mass or a preview token. |
| `pending`, `refresh()` | Enforce any extra UI constraints. Keep action buttons disabled while `pending` is nonempty. |
| `message(text, error)` and `unmount()` | Show feedback and release the shared card. If you override cleanup, call `super.unmount()` as well. |

[`styles/widgets.gd`](../frontend/styles/widgets.gd) offers optional controls. `Ui.card` returns the inner column. Its parent is the surrounding panel container. `Ui.values` returns finite numbers or an empty array and focuses the invalid field.

### Direct requests

Use `api.mod_command("sunlight", "force", api.selected, [80.0, 0.0, 0.0])` from a user action. The host looks up the current generation. Use `api.send("clock.step", {"ticks":20})` for a one-second step in a paused sandbox. Both return an ID or an empty string. An ID means the request entered the queue. Only the matching `reply` indicates acceptance. The actual motion belongs to `snapshot`.

The local queue rejects new requests when it is full at 128 waiting entries. Never submit a command every render frame to maintain a persistent effect. Let the controller's clock schedule that effect.

- `api.control_stream` enables `api.setpoint` for approved high-rate targets. OrbitGame permits attitude `hold` and `stop` on valid ships. Preserve normal acknowledgements for confirmations.
- `api.seek_reports` allows `seek_reports: 1` when requesting an absolute future `until_s`. Display `api.seek_progress` separately from `api.time_s`. Never advance objects using the progress hint.
- `api.query_blocks` allows `accept_block: true` on `app.query`. A binary reply is delivered as `packet.result._block` after validation of its envelope. Handle progress-only JSON replies too. The application must validate the payload format.

See [request types and wire layout](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-protocol.md) and the [Viewer decoder](../frontend/kinematics.gd).

## Drawing at astronomical scales

The [viewport](../frontend/view/viewport.gd) works in a moving frame. Subtract absolute positions and velocities **in FP64** before constructing a `Vector3`. See the [range meter](README.md) for scalar subtraction. Display interpolation does not advance the simulation.

- `api.viewport_3d.fit_all()` frames the scene. `focus(id)` centers a body. `pick(pixel)` resolves a viewport-local position. `screen_position(id)` can return `Vector2.INF` for an object without a projected point. Check `is_finite()` before drawing.
- `api.viewport_3d.set_paths(layer, curves)` takes one independently replaceable layer. Give it a unique name such as `range_meter.guide`. Each curve has a named body `origin`, a `PackedVector3Array` of local offsets in meters and a `Color`. Clear only your own layer by passing an empty array.
- `bind_model(kind, path)` registers a local, self-contained `res://…glb` asset selected by a model key. Check the Boolean return value. An empty path removes the binding. `bind_surface(id, material, color, source_id)` associates a shader with a body and optional light source. Pass `null` to clear it.
- `api.set_panels_visible(enabled)` changes the shared sidebar and viewport margins. Reserve it for an application that owns the whole layout.

For example, to draw a 10 m guide from the currently selected body along local display X, use the following inside a method when the selection is valid.

```gdscript
api.viewport_3d.set_paths("range_meter.guide", [{
	"origin": api.selected,
	"points_m": PackedVector3Array([Vector3.ZERO, Vector3(10.0, 0.0, 0.0)]),
	"color": Color.CYAN
}])
```

These offsets follow the named origin in the reference axes. They do not rotate with the ship. Remove the layer on deselection and in `unmount`. Small and distant bodies may be rendered as dots. Mesh visibility, screen-space distance and decorative guides cannot establish physical contact.

## External hosts

The launcher normally owns the local physics process. With `--connect` the caller starts the server and delivers one JSON readiness line through private standard input. The record specifies the loopback port, `/flight`, `orbit.sandbox.v1` and the private key. Pass only front-end selections in this mode. The caller remains responsible for stopping the server. Never expose the readiness record in arguments or logs. The [connection example](../tests/connection.sh) demonstrates the private pipe.
