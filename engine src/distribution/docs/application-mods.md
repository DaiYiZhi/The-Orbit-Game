# Develop a session-owning application

[Engine guide](../README.en.md) · [Existing mods](../mods/README.en.md) · [OrbitGame walkthrough](../mods/orbit_game/README.en.md) · [Protocol](mod-protocol.md)

An application can replace the world, choose which client operations are legal and review a proposed maneuver. Pick the [controller interface](controller-api.md) for a force or torque that should run alongside other controllers. Pick a [Viewer panel](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md) for a display or a new set of controls.

## A minimal application

This example creates one probe when a user presses a button in a paused session. It deliberately accepts just one verb and denies other commands. The user can reload the same scene. Add a clock policy before expecting it to run in real time.

Start a project directory containing `CMakeLists.txt`, `application.cpp`, `mod.json` and a `frontend` subdirectory. Use a matching C++17 runtime and [SDK 1.0.3.0](https://github.com/DaiYiZhi/OrbitEngine/releases/tag/v1.0.3.0). The C++ interface exchanges standard-library types. Binary compatibility requires more than matching the numeric API.

### Backend manifest

Save this as `mod.json`. The decimal application API is `0x00060001`. The directory and library names must agree with the ID.

```json
{
  "id": "probe_lab",
  "version": "1.0.0",
  "kind": "application",
  "application_api": 393217,
  "backend": {
    "linux-x86_64": "backend/linux-x86_64/libprobe_lab.so",
    "windows-x86_64": "backend/windows-x86_64/probe_lab.dll"
  }
}
```

### C++ entry point

Save this as `application.cpp`. The [loader](../host/loader.cpp) passes the trusted asset directory, default world settings and selected controller directories. Create the next world and its reply before switching the live host. A failed load should leave the existing session usable.

```cpp
#include <orbit/application.hpp>
#include <orbit/mod.h>
#include <utility>

namespace {
class ProbeLab final : public orbit::Application {
    orbit::AppContext context_;
public:
    explicit ProbeLab(const orbit::AppContext& context) : context_(context) {}

    orbit::AppResult request(orbit::Host& host, const std::string& verb,
                             const std::string&, bool paused) noexcept override {
        try {
            if (verb != "load" || !paused) return {{}, "load_requires_pause"};
            orbit::BodySpec probe;
            probe.id = "probe";
            probe.inertial_mass_kg = 2.;
            probe.radius_m = 1.;
            orbit::Host next(context_.defaults, {probe});
            next.load(context_.controllers);
            orbit::AppResult reply{R"({"pilot":"probe"})", {}, true};
            host = std::move(next);
            return reply;
        } catch (...) {
            return {{}, "load_failed"};
        }
    }

    orbit::Presentation describe(const std::string& id) const override {
        return {id, R"({"dynamic":true})"};
    }

    bool permits(const std::string&, const std::string&,
                 const std::string&, const std::string&) const override {
        return false;
    }

    void destroy() noexcept override { delete this; }
};
}

extern "C" ORBIT_MOD_EXPORT orbit::Application* orbit_create_application(
    unsigned version, const orbit::AppContext& context) noexcept {
    if (version != orbit::application_api) return nullptr;
    try { return new ProbeLab(context); }
    catch (...) { return nullptr; }
}
```

`request` receives the **entire command JSON** as its third argument. This fixed scene needs no arguments. If you accept fields, parse and validate `args` before modifying anything. `AppResult.json` and `Presentation.tags` must be valid JSON fragments. Use a JSON encoder for variable strings. Keep errors free of local paths and secrets.

The dispatcher passes `app.command` to `request` directly. That is why this example checks the verb and paused state inside `request`. A blanket `permits=false` alone cannot protect this path. The server checks `permits` on selected built-in commands, module operations and queries. See [the dispatcher](../server/main.cpp).

### Front end

Save this as `frontend/mod.json`.

```json
{"id":"probe_lab","api":1,"entry":"main.gd","requires":[],"application":"probe_lab"}
```

Save this as `frontend/main.gd`. A matching reply reports whether the request succeeded. A later snapshot provides the new rows.

```gdscript
extends Node

var api
var panel: VBoxContainer
var button: Button
var label: Label
var request := ""

func mount(host) -> void:
	api = host
	panel = VBoxContainer.new()
	api.panels.add_child(panel)
	button = Button.new()
	button.text = "Load probe"
	button.pressed.connect(_load_probe)
	panel.add_child(button)
	label = Label.new()
	panel.add_child(label)
	api.reply.connect(_reply)
	api.snapshot.connect(_refresh)
	_refresh()

func _load_probe() -> void:
	if not request.is_empty() or not api.paused:
		return
	request = api.send("app.command", {"verb":"load", "args":{}})
	button.disabled = not request.is_empty()
	if request.is_empty():
		label.text = "Could not queue load"

func _reply(packet: Dictionary) -> void:
	if request.is_empty() or packet.get("request_id", "") != request:
		return
	request = ""
	if not packet.get("ok", false):
		button.disabled = false
		label.text = str(packet.get("error", "Load failed"))

func _refresh() -> void:
	button.disabled = not request.is_empty() or not api.ready_state or not api.paused
	label.text = "Bodies %d" % api.bodies.size()

func unmount() -> void:
	api.snapshot.disconnect(_refresh)
	api.reply.disconnect(_reply)
	api.panels.remove_child(panel)
	panel.queue_free()
```

### Build and install

For `CMakeLists.txt`, define a module library directly. `orbit_add_mod` is for controllers. CMake sets the Linux library prefix. MinGW needs its prefix cleared. `ORBIT_BUILD_MOD` activates the Windows export macro from `orbit/mod.h`.

```cmake
cmake_minimum_required(VERSION 3.20)
project(probe_lab LANGUAGES CXX)
find_package(orbit_engine 1.0.3.0 EXACT CONFIG REQUIRED COMPONENTS engine host)
add_library(probe_lab MODULE application.cpp)
target_compile_features(probe_lab PRIVATE cxx_std_17)
target_compile_definitions(probe_lab PRIVATE ORBIT_BUILD_MOD)
target_link_libraries(probe_lab PRIVATE orbit::host)
if(WIN32)
    set_target_properties(probe_lab PROPERTIES PREFIX "")
else()
    set_target_properties(probe_lab PROPERTIES
        INSTALL_RPATH "$ORIGIN/../../../../lib"
        INSTALL_REMOVE_ENVIRONMENT_RPATH TRUE)
endif()
set(dest "mods/probe_lab/backend/${orbit_engine_PLATFORM}")
install(TARGETS probe_lab LIBRARY DESTINATION "${dest}" RUNTIME DESTINATION "${dest}")
install(FILES mod.json DESTINATION mods/probe_lab)
install(DIRECTORY frontend DESTINATION frontend/mods/probe_lab)
```

From the project directory, point `ORBIT_SDK` and `VIEWER` to the two extracted roots. Install into a writable development copy of Viewer.

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build
cmake --install build --prefix "$VIEWER"
"$VIEWER/orbit" --engine "$ORBIT_SDK" --application probe_lab
```

The launcher selects the matching front end. The body count begins at zero. Click **Load probe**. Expect one body named `probe`, still paused. Click again and the count stays one. Each load changes the catalog revision, so discard any cached handles and row indices.

## Extending the example

| Feature | Boundary to change | Example |
|---|---|---|
| Real-time stepping | Decide whether to allow `runtime_timing` and `clock.advance`. Implement the internal advance verb if you need application-specific limits. | [Flight clock](../mods/orbit_game/backend/flight_clock.hpp) |
| Read-only pages | Allow specific `app.query` verbs in `permits`. Store a cursor outside the live host. | [Forecast producer](../mods/orbit_game/backend/forecast.cpp) |
| Live controls | Allow eligible `mod.command` verbs only for valid targets. Also opt into `control.stream` and `control.setpoint` for replaceable targets. | [Application policy](../mods/orbit_game/backend/application.cpp) |
| Actions requiring confirmation | Keep a private reviewed proposal and issue a token. On confirmation recheck identity, time, revision and expiry. | [Plan ledger](../mods/orbit_game/backend/plans.cpp) |

### Forecast branches

Call `host.checkpoint()` on the owning thread. Create an independent `Host::fork_forecast(point)` for a worker. A normal branch retains the contact policy. The overload with `ContactQuery{"ship", {"earth","moon"}}` checks only that ship against the two named bodies. An empty `ContactQuery{}` disables contact queries for the branch. All bodies still contribute to the physics according to their gravity settings. If active controllers consume contact events, narrowing the query can change their outputs.

A passive checkpoint can drop the controller instances on a forecast branch. Only an instance-free, contact-free branch can use `sample_window(epoch, limit, rows, masses)`. Request times in ascending order, with a finite limit inside coverage. Retry the same epoch on false, checking cancellation between calls. On true the rows and masses are for the requested time even if the branch has already advanced farther. A sample at a committed impulse uses the post-impulse state. The branch only retains the last accepted window.

[`QueryBlocks`](../include/orbit/application.hpp) allows a standard JSON acknowledgement with opaque bytes. The server passes the sampler to `block_query`, frames the bytes and maintains connection credit. The application owns the payload format and must support progress-only replies. Cancel outstanding work on scene replacement and join workers before releasing their state.

### Live coasting

[`OrbitAdvance`](../include/orbit/application.hpp) lets the host bind the optional method pointer for `coast_orbit_to`. Call it only for an explicitly selected interval. It skips live contact queries and the dense history needed for sweeps while keeping scheduled inputs, inertia, fuel and control periods. Ordinary `coast_to` then begins a fresh overlap check at the current state. There is no replay of missed contacts. A forecast query, a planning contact policy and live contact-free advancement are three separate choices.
