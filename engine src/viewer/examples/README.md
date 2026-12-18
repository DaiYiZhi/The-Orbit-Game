# Write a mod for OrbitViewer 0.10.0

[简体中文](../README.md) · [Panel and viewport API](panels.md) · [Pair a controller with Breeze](breeze/README.md) · [Built-in mods](built-in-mods.md) · [Native SDK tutorial](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-development.md)

A front-end mod is a Godot node loaded from a directory. You can add a panel or overlay without recompiling the launcher, changing the physics service or installing a Godot editor. This guide uses the released Viewer, which includes Godot 4.6.1.

| I want to… | Starting point |
|---|---|
| Display a distance, relative speed or graph | Build the two-file mod below. |
| Send an existing controller a command | Start with [the shared command panel](panels.md#command-panels). |
| Add a new physical effect and controls | Build [Breeze](breeze/README.md) against the SDK, then attach the panel. |
| Change a level, a ship or a maneuver | Follow the [OrbitGame application guide](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/orbit_game/README.en.md). |
| Implement my own transport client | Use the [local protocol reference](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-protocol.md). |

## 1. Launch the workbench

Download [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer/releases/tag/v0.10.0) and [OrbitEngine SDK](https://github.com/DaiYiZhi/OrbitEngine/releases/tag/v1.0.2.0) for the same platform. Extract them into separate directories. Use a writable copy of Viewer for your mod. Run these commands **inside the Viewer root**, with the two extracted directories next to each other.

**Windows PowerShell**

```powershell
$SDK = (Resolve-Path '..\OrbitEngine-SDK-1.0.2.0-windows-x86_64').Path
.\orbit.exe --engine "$SDK" --sandbox
```

**Linux**

```sh
export ORBIT_SDK="$(cd ../OrbitEngine-SDK-1.0.2.0-linux-x86_64 && pwd)"
./orbit --engine "$ORBIT_SDK" --sandbox
```

The workbench creates `sun`, `moon` and `probe` in an empty session. It selects `probe`. Left-drag rotates the view, right-drag pans, the wheel zooms and a double-click follows a body. Close Viewer before the next step. These commands start a fresh session on each launch.

## 2. Add a distance readout

Create this directory structure under **Viewer**, alongside the bundled front ends.

```text
frontend/
  mods/
    range_meter/
      frontend/
        mod.json
        main.gd
```

The two `frontend` components have different meanings. The outer one is Godot's project root, `res://`. The inner one holds this module's client resources. An extra archive wrapper directory prevents discovery.

Save `frontend/mods/range_meter/frontend/mod.json` as UTF-8.

```json
{"id":"range_meter","api":1,"entry":"main.gd","requires":[]}
```

Save the following as `frontend/mods/range_meter/frontend/main.gd`. It reads the current selection and reports the distance and relative speed with respect to the demo Sun. It issues no commands.

```gdscript
extends Node

var api
var readout: Label

func mount(host) -> void:
	api = host
	readout = Label.new()
	readout.name = "range_meter"
	readout.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	api.panels.add_child(readout)
	api.snapshot.connect(_refresh)
	api.selection_changed.connect(_selected)
	api.catalog_changed.connect(_refresh)
	_refresh()

func _selected(_id: String) -> void:
	_refresh()

func _refresh() -> void:
	if not api.ready_state or api.rows.size() != api.bodies.size() * 6:
		readout.text = "Waiting for a snapshot"
		return
	var body: Dictionary = api.body(api.selected)
	var sun: Dictionary = api.body("sun")
	if body.is_empty() or sun.is_empty() or api.selected == "sun":
		readout.text = "Select a body other than the Sun"
		return
	var a := int(body.idx) * 6
	var b := int(sun.idx) * 6
	var rows: PackedFloat64Array = api.rows
	var r2 := 0.0
	var v2 := 0.0
	for axis in 3:
		var dr := rows[a + axis] - rows[b + axis]
		var dv := rows[a + 3 + axis] - rows[b + 3 + axis]
		r2 += dr * dr
		v2 += dv * dv
	readout.text = "%s to sun\n%.3f m\n%.3f m/s relative speed" % [
		api.selected, sqrt(r2), sqrt(v2)]

func unmount() -> void:
	api.snapshot.disconnect(_refresh)
	api.selection_changed.disconnect(_selected)
	api.catalog_changed.disconnect(_refresh)
	api.panels.remove_child(readout)
	readout.queue_free()
```

`snapshot` can arrive before the launcher mounts a panel. The explicit `_refresh()` handles a session already paused on that first frame. A new catalog can arrive before its corresponding rows. The size and readiness checks prevent a new index from reading the old state.

All six subtractions use FP64. Converting both absolute positions to `Vector3` first can erase a meter-scale separation at astronomical distances. The example displays the magnitude of the relative velocity. For radial closing speed, project the relative velocity onto the line of sight and negate it, guarding against zero separation.

## 3. Select the new module explicitly

Use the same shell and SDK variable as in step 1.

```powershell
.\orbit.exe --engine "$SDK" --frontend workbench --frontend range_meter
```

```sh
./orbit --engine "$ORBIT_SDK" --frontend workbench --frontend range_meter
```

**Leave out `--sandbox` when naming modules.** Explicit selection replaces the profile. Request `workbench` to populate the scene. Request `range_meter` to mount the new panel. A front end with `requires: []` needs no corresponding native library.

| Action | Expected result before the first step |
|---|---|
| Select `probe` | About 240 m from `sun` and 21.094 m/s relative speed. |
| Select `moon` | About 360 m from `sun`. |
| Select `sun` | The panel asks for another body. |
| Open **面板** (Panels), hide `range_meter`, then enable it again | Exactly one readout, showing the current selection. |

Click **步进 1 s** (Step 1 s) to get another committed state. If you start the panel by itself the world is empty. A missing reference or selection is a normal situation that a panel should handle.

## 4. Make the selection persistent

For a dedicated development copy, create a `profile.json` beside `orbit` or `orbit.exe` if the directory does not already contain one. Preserve any existing profile. This example chooses the two front ends from step 3.

```json
{"backend":[],"frontend":["workbench","range_meter"]}
```

Launch with `--engine` and no selection flags. The launcher first looks for `profile.json`, then falls back to [sandbox.json](../sandbox.json). To get the original workbench and three panels, specify `--sandbox`. To skip all packages, specify `--empty`.

## 5. Distribute it

Package the project-relative path `frontend/mods/range_meter/frontend/` with both files. A user unpacks it into a writable Viewer directory and selects the two IDs from step 3. Keep native packages, scripts, levels and license notices separate according to the [module catalog](built-in-mods.md). Never include local saves, logs, credentials or Godot's import cache.

### Troubleshooting

- **A blank view**. Check that you selected `workbench` or connected to a populated application. A display-only mod never creates bodies.
- **A front end cannot mount**. Compare the ID, folder, entry filename, API number and `requires` with [the host checks](../frontend/host.gd). The host loads only packages selected at launch.
- **A command appears to do nothing**. Inspect the returned request ID, the matching `reply` and the next `snapshot`. See [the example with actions](breeze/README.md).
- **The generic self-test rejects a display-only ID**. The bundled [sandbox test](../frontend/test_session.gd) assumes every custom front end other than `workbench` has a matching backend. Use the checks above or an isolated fixture for this example. This assumption belongs to that test. The loader accepts `requires: []`.

## Working from source

Run these commands from the standalone Viewer source root. Install to a fresh prefix. Panels load from the installed `frontend` tree, so reinstall changed resources or edit your development copy. The source release needs a separate Godot executable.

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build
cmake --install build --prefix "$PWD/install"
./install/orbit --engine "$ORBIT_SDK" --godot "$HOME/.local/bin/godot" --sandbox
```

For the built-in Linux integration checks, configure with `-DORBIT_TEST_DESKTOP=ON`, `-DORBIT_TEST_GODOT=/absolute/path/to/godot` and `-DORBIT_TEST_ENGINE=/absolute/path/to/sdk`. Then run `ctest --test-dir build --output-on-failure`. The [connection fixture](../tests/connection.sh) demonstrates independent installs and an external server. The [codec checks](../tests/codec.gd) exercise the wire format and relative precision.
