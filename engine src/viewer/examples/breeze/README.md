# Pair a Breeze panel with a native controller

[Start with a display-only mod](../README.md) · [Panel API](../panels.md) · [Built-in packages](../built-in-mods.md) · [Build the native controller](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-development.md)

Breeze applies a constant signed force along inertial X to one target. The native module validates commands and emits the force. This panel sends user intent and reads the result back from the server.

## Install both halves

Use a writable Viewer development directory. Set `VIEWER` to that root and `ORBIT_SDK` to the matching SDK root. The [engine tutorial](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-development.md) shows both Windows and Linux setup. If you already installed the paired example there, skip to **Launch**.

From an empty working directory on Linux, copy the backend and the matching front end.

```sh
cp -R "$ORBIT_SDK/share/orbit_engine/sdk/template" breeze
cp -R "$VIEWER/share/orbit_viewer/examples/breeze/frontend" breeze/frontend
```

From a source checkout, the panel lives in [examples/breeze/frontend](frontend/). In `breeze/CMakeLists.txt` replace the existing `orbit_add_mod` call with this line.

```cmake
orbit_add_mod(breeze MANIFEST mod.json SOURCES mod.cpp FRONTEND frontend)
```

```sh
cmake -S breeze -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build --parallel 4
cmake --install build --prefix "$VIEWER"
"$ORBIT_SDK/bin/orbit_mod_check" --json "$VIEWER/mods/breeze"
```

The checker takes the **native** package path. The launcher looks for the two halves separately.

```text
Viewer/
  mods/breeze/mod.json
  mods/breeze/backend/linux-x86_64/libbreeze.so
  frontend/mods/breeze/frontend/mod.json
  frontend/mods/breeze/frontend/main.gd
```

On Windows the binary path ends in `backend/windows-x86_64/breeze.dll`. Install the platform you use. The [front-end manifest](frontend/mod.json) names the native ID in `requires`.

```json
{"id":"breeze","api":1,"entry":"main.gd","requires":["breeze"]}
```

## Launch

```sh
"$VIEWER/orbit" --engine "$ORBIT_SDK" --frontend workbench --backend breeze --frontend breeze
```

From the Windows Viewer directory with `$SDK` set to the extracted SDK root, use the same module IDs.

```powershell
.\orbit.exe --engine "$SDK" --frontend workbench --backend breeze --frontend breeze
```

The [bundled panel](frontend/main.gd) shows the current force for the selected body.

1. Select `probe`. Enter `4` and click **施加** (Apply). Once the next state arrives the panel should report 4 N.
2. Click **步进 1 s** (Step 1 s) in the workbench. The native controller renews the force every 0.25 simulated seconds.
3. Select `moon`. The reading for this body is zero. Select `probe` again to see its active force. Merely changing selection leaves the previous target active.
4. Click **停止** (Stop) on the bound target. Applying a new force to a different body instead transfers Breeze's single binding to that body.

The controller also accepts a negative force. The optional `reverse` example from the engine tutorial adds a new verb. Check `api.commands` before offering it to users of an unmodified controller.

## A panel that waits for replies

The following is a complete alternative `main.gd` for the same front-end manifest. Put it in the development copy of `frontend/mods/breeze/frontend/` and restart. It uses the [shared panel](../../frontend/styles/panel.gd) for request tracking, target generation checks, selection changes and cleanup.

```gdscript
extends "res://styles/panel.gd"

var amount: LineEdit
var reading: Label
var stop_button: Button
var reverse_button: Button

func mount(host) -> void:
	setup(host, "breeze", "Constant X force", Ui.CYAN)
	amount = Ui.edit(controls, "4", "Inertial X force in newtons")
	var line := Ui.row(controls)
	action(line, "Apply", _apply_force, true)
	stop_button = action(line, "Stop", func(): submit("stop", []))
	if api.commands.has("breeze.reverse"):
		reverse_button = action(line, "Reverse", func(): submit("reverse", []))
	reading = Ui.label(controls, "", Ui.MUTED, 13)
	_sync()

func _apply_force() -> void:
	var numbers := Ui.values([amount])
	if numbers.is_empty():
		message("Enter a finite force in N.", true)
		return
	submit("set", numbers)

func refresh() -> void:
	if not is_instance_valid(reading):
		return
	var values: Array = api.status("breeze")
	var available: bool = api.ready_state and values.size() >= 2
	reading.text = "%.3f N" % float(values[1]) if available else "Waiting for data"
	var active: bool = available and float(values[0]) > 0.5
	stop_button.disabled = not pending.is_empty() or not active
	if is_instance_valid(reverse_button):
		reverse_button.disabled = stop_button.disabled

func accepted(verb: String, _result: Array) -> void:
	message("Accepted %s. The next snapshot supplies the reading." % verb)
```

Open **设置** (Settings) on the card to see the controls. `setup` calls `_sync` immediately and `_sync` calls `refresh`. The guard at the top of `refresh` handles this first call before the labels exist. The final `_sync()` initializes the finished card.

`submit` asks the host to queue a request, remembers the selected ID and generation and temporarily disables actions. A matching positive `reply` calls `accepted` if the target is still current. A rejection produces a message. The following `snapshot` updates `api.status("breeze")` with `[active, force_n]`. Re-enabling Stop or Reverse from that reading avoids treating a queued request as a physical change.

## Extend this example safely

- To change the force direction, change the backend writer and its unit tests. Label the frame and units in the panel. Keep native validation even when the panel validates input.
- To control more than one target, key native state by body ID and generation. Serialize every target. The [three included controllers](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/example.hpp) share a multi-body example.
- Give your own controller and panel a new package ID. Update the native command prefix, both manifests, library names, exported table, UI calls and launcher arguments together.
- Avoid sending `set` repeatedly in `_process`. The controller already has a simulation clock. Closing the panel leaves native control running. Send Stop first if the user wants to end the physical effect.
