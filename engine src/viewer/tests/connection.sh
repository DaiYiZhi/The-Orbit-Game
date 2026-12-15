#!/usr/bin/env bash
# Linux integration check. The input pipe and readiness record are private.
set -euo pipefail
build=$1 engine=$2 godot=$3
stage=$(mktemp -d "$build/Viewer 连接.XXXXXXXX")
cmake --install "$build" --prefix "$stage" --component Viewer >/dev/null
export XDG_DATA_HOME="$stage/user" GODOT_SILENCE_ROOT_WARNING=1
unset ORBIT_ENGINE_ROOT ORBIT_PORT ORBIT_KEY ORBIT_FRONTEND
run_client() {
    "$stage/orbit" --godot "$godot" --headless --self-test "$@" >"$stage/log" 2>&1 || {
        cat "$stage/log"
        return 1
    }
    grep -q 'ORBIT_TEST .*"ok":true' "$stage/log"
    if grep -E 'SCRIPT ERROR|ERROR:|instances leaked|RID .*leaked' "$stage/log"; then return 1; fi
}
run_client --engine "$engine" --sandbox
run_client --engine "$engine" --frontend workbench
ORBIT_ENGINE_ROOT="$engine" run_client --empty
if [ -d "$engine/share/orbit_engine/sdk/template" ]; then
    # Bring the SDK's native example and this client's panel together only
    # in the test project. The packaged engine must not contain the panel.
    project="$stage/breeze test"
    cp -R "$engine/share/orbit_engine/sdk/template" "$project"
    test ! -e "$project/frontend"
    cp -R "$stage/share/orbit_viewer/examples/breeze/frontend" "$project/frontend"
    sed -i 's/SOURCES mod.cpp)/SOURCES mod.cpp FRONTEND frontend)/' "$project/CMakeLists.txt"
    cmake -S "$project" -B "$stage/test build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        "-Dorbit_engine_DIR=$engine/lib/cmake/orbit_engine"
    cmake --build "$stage/test build" --target breeze
    cmake --install "$stage/test build" --prefix "$stage"
    run_client --engine "$engine" --frontend workbench --backend breeze --frontend breeze
    sed -i 's|main.gd|../main.gd|' "$project/frontend/mod.json"
    if cmake -S "$project" -B "$stage/test build" >"$stage/rejected" 2>&1; then exit 1; fi
    grep -q 'frontend must match' "$stage/rejected"
fi
if "$stage/orbit" --engine "$engine" --connect --headless </dev/null; then exit 1; fi
if printf '%s\n' '{"protocol":"wrong"}' | "$stage/orbit" --connect --headless; then exit 1; fi
coproc SERVICE { exec "$engine/bin/orbit_server"; }
pid=$SERVICE_PID
trap 'kill -TERM "$pid" 2>/dev/null || true; wait "$pid" || true' EXIT
# Duplicate this FD instead of exposing a token in the command arguments.
exec 9<&"${SERVICE[0]}"
run_client --connect --empty <&9
kill -0 "$pid"
echo "PASS viewer opened independent engine, detached from external server"
