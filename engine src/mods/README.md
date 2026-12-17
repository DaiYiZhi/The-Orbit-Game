# OrbitEngine Mod 指南

[English mod catalog](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.en.md) · [Build a controller](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-development.md) · [Build a panel](https://github.com/DaiYiZhi/OrbitViewer/blob/main/examples/README.md)

本目录收录三种内置控制器、物理实验台、轨道飞行应用及其两个静态库。第六个可加载 Mod 是 [Breeze](../sdk/template/)，它同时也是开发者模板。引擎可独立运行，带界面的示例需要 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer)。

## 选择模块

| ID | 类型 | 作用 | 源码入口 |
|---|---|---|---|
| `attitude` | 原生控制器与面板 | 每 0.05 秒更新姿态，按当前惯量和船型额定值输出体轴力矩 | [控制器](attitude/mod.cpp) · [清单](attitude/mod.json) |
| `propulsion` | 原生控制器与面板 | 预算预览、确认点火、变质量推进及提前停止 | [控制器](propulsion/mod.cpp) · [清单](propulsion/mod.json) |
| `sunlight` | 原生控制器与面板 | 光压、固定方向的惯性系外力 | [控制器](sunlight/mod.cpp) · [清单](sunlight/mod.json) |
| `workbench` | 纯前端 | 创建三体示例、选择和管理物体、步进与观察 | `mods/workbench/frontend/main.gd` |
| `breeze` | 外部控制器与面板示例 | 通过公开 SDK 施加恒力，测试停止与检查点分支 | [模板](../sdk/template/mod.cpp) · [冒烟测试](../sdk/template/smoke.cpp) |
| `orbit_game` | 应用与前端 | 管理世界、关卡、船型、预测、机动、交会与对接 | [后端](orbit_game/backend/application.cpp) · [前端](orbit_game/frontend/main.gd) · [说明](orbit_game/README.md) |
| `orbit_constraints` | C++ 静态扩展 | 局部双体的接触、锁定、分离 | [接口与示例](orbit_constraints/README.md) |
| `orbit_planner` | C++ 静态扩展 | 轨道转移、途经站搜索和引力借力规划 | [接口与示例](orbit_planner/README.md) |

最后两个库由 OrbitGame 在构建时链接，无需传给 `--backend`。游戏管理自己的推进剂账本，变质量推进控制器适用于实验台。每个物体的质量历史只允许一个写入来源。

## 目录和依赖

以下 Linux 命令从独立的 OrbitEngine 仓库根目录运行。先按[根目录说明](../README.md)把原生 SDK 安装到 `install`，再把匹配的 OrbitViewer 桌面包解压到一个新的可写目录。Viewer 源码安装如未附带 Godot，请在启动时增加 `--godot` 和 Godot 4.6 可执行文件的绝对路径。Windows 使用 `orbit.exe` 和对应平台的动态库。

```sh
export ORBIT_SDK="$PWD/install"
export VIEWER="/path/to/OrbitViewer"
"$VIEWER/orbit" --engine "$ORBIT_SDK" --empty
"$VIEWER/orbit" --engine "$ORBIT_SDK" --sandbox
```

实验台默认带有光压、变质量推进和姿态控制面板。也可显式选择要加载的组合，例如只对实验台启用姿态控制。

```sh
"$VIEWER/orbit" --engine "$ORBIT_SDK" --frontend workbench --backend attitude --frontend attitude
```

原生控制器从 `mods/<id>/mod.json` 读取清单。Viewer 优先使用自身目录的本地包，再到引擎根目录查找。界面只从 Viewer 的 `frontend/mods/<id>/frontend/` 加载。官方 Viewer 自带实验台和三个控制面板。需要使用仓库里的界面源码时，将对应的 `mods/<id>/frontend/` 目录安装到一个新的 Viewer 测试副本中。

## 构建轨道飞行

使用本仓库同一次构建的 SDK。请保留应用、两个静态库和资源目录之间的相对路径，构建过程会读取 `mods/data/` 下的关卡、船型与贴图。默认引擎构建不会安装游戏。

```sh
cmake -S mods/orbit_game -B build/game -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build/game --target orbit_game_package --parallel 4
cmake --install build/game --prefix "$VIEWER"
"$VIEWER/orbit" --engine "$ORBIT_SDK" --application orbit_game \
  --backend attitude --frontend attitude --backend sunlight --frontend sunlight
```

可分发的游戏 Mod 位于 `build/game/packages/`。直接安装与解压游戏包任选一种即可。启动参数末尾加 `--headless --self-test` 可在一次性会话中检查任务菜单、转向、机动预览、确认与执行。

选择「渡舟 · 船型试飞」，按 **2** 在天球上指定目标，步进观察转向。按 **Tab** 接管另一艘飞船，在「本船性能」比较单舱与双舱的惯量。按 **M** 添加持续推力，选「船体系」时 −Z 朝船头。先预览，再明确确认。更多操作见[飞行指南](../docs/game.md)。

## 用 Breeze 做第一个 Mod

```sh
cmake -S sdk/template -B build/breeze -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build/breeze --parallel 4
ctest --test-dir build/breeze --output-on-failure
cmake --install build/breeze --prefix "$VIEWER"
cmake -E copy_directory sdk/template/frontend "$VIEWER/frontend/mods/breeze/frontend"
"$ORBIT_SDK/bin/orbit_mod_check" --json "$VIEWER/mods/breeze"
"$VIEWER/orbit" --engine "$ORBIT_SDK" --frontend workbench --backend breeze --frontend breeze
```

后端示例实现 [C ABI v1](../include/orbit/mod.h)，面板实现 `mount(api)` 和 `unmount()`。自定义控制器需在清单声明服务、权限、命令与控制周期。读取实时张量需声明 `state.rotation.v1` 并申请 `world.read`。接口见[宿主说明](../docs/host.md)与 [SDK 指南](../docs/sdk.md)。

## 常见问题

- **菜单可用但不能定向**　检查是否启用了 `--backend attitude`、是否接管了支持力矩的飞船，以及是否已经离开预测回看。分舱船需要配套的引擎和新版姿态控制器。
- **面板加载失败**　检查前端清单的 `requires`，再确认所需后端也在本次启动列表中。显式选择模块会替代默认组合。
- **远航关卡不可用**　仓库附有单日示例轨迹。长时段任务请在主菜单“星历与时长”选择匹配的文件或目录。文件名和覆盖时间见[关卡数据](../docs/game.md#关卡数据)。
- **程序找不到动态库**　确认使用同一平台、编译器、C++ 运行库和 [SDK 版本锁](orbit_game/sdk.lock.json)。只加载可信的本地原生库和前端脚本。

在 The Orbit Game 的组合源码树中，控制面板和实验台位于 `engine src/viewer/frontend/mods/`，Breeze 面板位于 `engine src/viewer/examples/breeze/frontend/`。导出到 OrbitEngine 时按上述独立仓库目录放置。
