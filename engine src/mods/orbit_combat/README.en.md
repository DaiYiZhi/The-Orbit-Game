# OrbitCombat 2.1

[简体中文](README.md) · [Complete desktop game](https://github.com/DaiYiZhi/The-Orbit-Game/releases/tag/v1.0.5.0) · [Mod downloads](https://github.com/DaiYiZhi/OrbitCombat/releases/latest)

OrbitCombat adds orbital combat to a running OrbitGame flight. The complete game includes this extension. To install it separately, use OrbitGame 1.0.5.0, OrbitEngine 1.0.3.0 and OrbitViewer 0.10.0. Close the game and extract the matching platform ZIP into its root. Install only trusted binaries.

## First flight

1. Choose the 1,000-ship sustained burn scenario and start a free flight. Press **5** to open combat controls. For a close encounter, use the 2,000-ship scenario and select the closest pair.
2. Assign the current selection or split the whole fleet into two sides. Choose loadouts and start the exercise. Use **Tab** to inspect the roster, **F** to focus and the ordinary clock to advance. Combat controls currently use Chinese labels.
3. Open **弹舱** to launch missiles or drones. Pick a missile on the map or by ID. Pause and click **预测导弹** to forecast its path. Use **来袭** to select an incoming missile, then **拦截此弹** for a manual interception or **开启自动反导** for automatic defence.
4. **结束演习** clears battle damage and airborne weapons. The flight retains elapsed time, committed maneuvers, consumed fuel and deployed drones.

Gun salvos use a central trajectory and six error trajectories. Overlapping hulls consume only exposed parts of the distribution. Each missile has its own ID and component health while sharing a trajectory with its group until terminal separation. A proximity burst produces an expanding hollow shell. Its centre inherits the missile's orbital motion. Damage depends on the exposed solid angle and relative speed.

## Build and remove

Use the [matching SDK](https://github.com/DaiYiZhi/OrbitEngine/releases/tag/v1.0.3.0) and point `planner` at `mods/orbit_planner` in the corresponding engine source archive. From the root of this repository, build outside the source tree.

```sh
cmake -S . -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$sdk" -DORBIT_COMBAT_PLANNER="$planner"
cmake --build "$build" --target orbit_combat_package
```

The ZIP is under `$build/packages`. See [the schema](assets/ship.schema.json), [example ship](assets/ships/line.json) and [interface reference](interfaces.md). With the game closed, remove both directories below to uninstall the extension.

- `mods/orbit_game/assets/addons/orbit_combat/`
- `frontend/mods/orbit_game/frontend/addons/orbit_combat/`
