# Build a native mod and give it a panel

[English home](../README.en.md) · [Mod catalog](../mods/README.en.md) · [C ABI reference](controller-api.md) · [简体中文 SDK 指南](sdk.md)

Start with a controller that applies a constant force. Build it, run a headless experiment, add a `reverse` command, then connect a button in OrbitViewer. The controller has one target so it is easy to check what changes after a command or a checkpoint.

If you only need to read simulation data, try [a Viewer-only panel](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md) first.

## 1. Prepare a working copy

Download the [SDK](https://github.com/DaiYiZhi/OrbitEngine/releases/tag/v1.0.3.0) and an optional [Viewer](https://github.com/DaiYiZhi/OrbitViewer/releases/tag/v0.10.0) for the same platform. Use a fresh, writable Viewer installation for development. You need a matching C++17 compiler, CMake 3.20+ and Ninja. You only need Godot for the panel.

The Linux examples start in the directory containing both extracted releases. Keep the same shell open as you work. If you built the SDK from source, set `ORBIT_SDK` to your installation prefix.

```sh
export ORBIT_SDK="$PWD/OrbitEngine-SDK-1.0.3.0-linux-x86_64"
export VIEWER="$PWD/OrbitViewer-0.10.0-linux-x86_64"
mkdir breeze-lab
cd breeze-lab
cp -R "$ORBIT_SDK/share/orbit_engine/sdk/template" breeze
```

| File in `breeze/` | What to change |
|---|---|
| [mod.json](../sdk/template/mod.json) | Package ID, capabilities, commands, control period and library paths |
| [mod.cpp](../sdk/template/mod.cpp) | Command validation, control output, serialization and the exported API table |
| [smoke.cpp](../sdk/template/smoke.cpp) | A small host program with quantitative checks |
| [CMakeLists.txt](../sdk/template/CMakeLists.txt) | SDK import, module target and optional panel directory |

## 2. Build the unchanged controller

```sh
cmake -S breeze -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
"$ORBIT_SDK/bin/orbit_mod_check" --manifest-only build/mods/breeze
cmake --build build --parallel 4
ctest --test-dir build -R '^breeze_host$' --output-on-failure --no-tests=error
cmake --install build --prefix "$PWD/staged"
"$ORBIT_SDK/bin/orbit_mod_check" --json "$PWD/staged/mods/breeze"
./build/breeze_smoke "$PWD/staged/mods/breeze"
```

Expect `BREEZE_OK x=0.75 m  branch_x=1 m`. With a 4 N force on 2 kg, acceleration is 2 m/s². At 0.5 s the body has moved 0.25 m and reached 1 m/s. The host forks here. Stopping the force in the original world leaves another 0.5 m of uniform motion. The branch keeps accelerating to 2 m/s.

If the checker succeeds but the host fails, inspect the exported function, the runtime search path and the checkpoint code. The checker reads the library as bytes. Only the host loads it.

### Windows quick start

In PowerShell, use a matching MinGW-w64 x64 POSIX compiler and Ninja. Start from the directory containing the extracted packages.

```powershell
$SDK = (Resolve-Path '.\OrbitEngine-SDK-1.0.3.0-windows-x86_64').Path
$Viewer = (Resolve-Path '.\OrbitViewer-0.10.0-windows-x86_64').Path
New-Item -ItemType Directory -Path breeze-lab
Set-Location breeze-lab
Copy-Item -Recurse -LiteralPath "$SDK\share\orbit_engine\sdk\template" -Destination breeze
cmake -S breeze -B build -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_PREFIX_PATH=$SDK"
cmake --build build --parallel 4
ctest --test-dir build -R '^breeze_host$' --output-on-failure --no-tests=error
cmake --install build --prefix "$PWD\staged"
& "$SDK\bin\orbit_mod_check.exe" --json "$PWD\staged\mods\breeze"
```

The template sets the DLL search path for its CTest. For a separate C++ consumer, add the SDK's `bin` to that process's `PATH`. Cross-compiles produce target binaries. Run them on a matching target.

## 3. Add a command

Breeze stores one body ID, generation and signed X force. Reversing the force needs no additional serialized field.

Replace the `commands` array in `breeze/mod.json` with this array.

```json
["breeze.set", "breeze.stop", "breeze.status", "breeze.reverse"]
```

In `command` in `breeze/mod.cpp`, replace the existing `stop` branch with these two branches. Keep the following `set` branch in place.

```cpp
    } else if (!std::strcmp(cmd->verb, "reverse") && !cmd->arg_count &&
               same && state.force != 0.) {
        state.force = -state.force;
    } else if (!std::strcmp(cmd->verb, "stop") && !cmd->arg_count && same) {
        state = {};
```

The manifest uses `breeze.reverse`. The callback receives the local verb `reverse`. The existing `same` check rejects a different body or a new body that reused the old ID. The command changes the stored force. The controller still schedules it through `writer->emit` in `on_control`.

Inside `exercise` in `breeze/smoke.cpp`, add these lines after the original branch status check, before the success message.

```cpp
    const auto other = branch.handle("sample");
    branch.command("breeze", "reverse", other);
    near(branch.command("breeze", "status", other).at(1), -4.);
    branch.advance_to(1.5);
    near(branch.state().rows.at(0)[0], 1.75);
    near(branch.state().rows.at(0)[3], 1.);
    near(host.time_s(), 1.);
    near(host.state().rows.at(0)[0], .75);
```

The branch starts at 1 m with velocity 2 m/s. After 0.5 s at −2 m/s² it reaches 1.75 m and 1 m/s. The original world stays at the same time and position. Notice that the example reacquires the handle from the branch. Rebuild and rerun `breeze_host`.

## 4. Attach a Viewer panel

Copy the panel from your Viewer installation into the lab. The SDK installation only ships the backend. If you started with the [source template](../sdk/template/) and already have `breeze/frontend`, skip the copy.

```sh
cp -R "$VIEWER/share/orbit_viewer/examples/breeze/frontend" breeze/frontend
```

```powershell
Copy-Item -Recurse -LiteralPath "$Viewer\share\orbit_viewer\examples\breeze\frontend" -Destination breeze\frontend
```

Replace the existing `orbit_add_mod` call in `breeze/CMakeLists.txt`.

```cmake
orbit_add_mod(breeze MANIFEST mod.json SOURCES mod.cpp FRONTEND frontend)
```

In `frontend/main.gd` add a button after the Stop button inside `mount`. Use the same indentation as the surrounding calls.

```gdscript
	Ui.button(controls, "Reverse", func():
		if api.commands.has("breeze.reverse") and not api.body(api.selected).is_empty():
			api.mod_command("breeze", "reverse", api.selected, []))
```

This example relies on the selected body's status subscription to show the accepted force. The [full panel walkthrough](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/breeze/README.md) shows how to track a request and handle rejection.

Reconfigure, build and install to the writable Viewer root. Close the launcher before replacing a loaded module.

```sh
cmake -S breeze -B build -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build --parallel 4
cmake --install build --prefix "$VIEWER"
"$VIEWER/orbit" --engine "$ORBIT_SDK" \
  --frontend workbench --backend breeze --frontend breeze
```

```powershell
cmake -S breeze -B build "-DCMAKE_PREFIX_PATH=$SDK"
cmake --build build --parallel 4
cmake --install build --prefix "$Viewer"
& "$Viewer\orbit.exe" --engine "$SDK" --frontend workbench --backend breeze --frontend breeze
```

Select `probe`, apply 4 N with **施加** (Apply), press **Reverse** and click **步进 1 s** (Step 1 s). The panel should display −4 N. **停止** (Stop) clears the force. The workbench includes gravity and uses a different mass. Use the signed force to check the panel and the isolated experiment to check the position.

## 5. Give your mod its own identity

Before distributing a fork, choose a new ID. If you choose `crosswind`, change these together.

1. In `mod.json` set `id`, prefix every command with `crosswind.` and change both binary entry names. Update the ID in the `OrbitModApi` table.
2. Update the CMake target, dependencies and test package path. Update the IDs in the consumer and its assertions.
3. In `frontend/mod.json` set `"id": "crosswind"` and `"requires": ["crosswind"]`. Change the panel's command and status calls and both launcher arguments.
4. Install to a fresh prefix. Distribute the library for each target platform with its manifest and any matching panel. Preserve resource credits.

```text
mods/crosswind/mod.json
mods/crosswind/backend/linux-x86_64/libcrosswind.so
mods/crosswind/backend/windows-x86_64/crosswind.dll
frontend/mods/crosswind/frontend/mod.json
frontend/mods/crosswind/frontend/main.gd
```

To uninstall, close the launcher and move the two `crosswind` directories out of that installation.

## If something fails

| Symptom | First check |
|---|---|
| CMake cannot find `orbit_engine` | The SDK prefix contains `lib/cmake/orbit_engine/orbit_engineConfig.cmake`. Set `orbit_engine_DIR` to that directory if needed. |
| Manifest inspection fails on the template | Run it on `build/mods/breeze` after configuration. The folder name must match `id`. |
| The panel fails to mount | Check both manifests, selected backends, the API number and the case of `main.gd`. |
| The new button has no effect | Apply a nonzero force first. Check the selection, its generation and the matching reply. |
| A force survives hiding a panel | Send the controller's stop command. Hiding a panel leaves its physical inputs active. |
| Two branches change together | Move mutable state into the per-world instance and include it in `save` and `restore`. |

Continue with [controller state and rollback](controller-api.md), [the six included mods](../mods/README.en.md) or [application-level ownership](application-mods.md).
