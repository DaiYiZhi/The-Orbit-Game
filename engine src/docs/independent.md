# 单独维护 OrbitEngine、OrbitViewer 和 OrbitCombat 源码树

## 仓库边界

游戏仓库保留原有 `engine src/` 调试入口和游戏资源。独立仓库有自己的根提交、提交历史和 CMake 项目，从随仓库一起分发的文件直接编译。构建时不下载项目依赖，不要求存在原游戏仓库、安装、星历、Godot 或 Python 运行环境。C++17 工具链和系统库要求见 [独立版说明](../distribution/README.md)。

[导出工具](../tools/export-engine.ps1)从 Git 对象组装独立目录，默认读取当前 HEAD。它在外部新目录创建临时索引，无须切换分支或复制工作区。引擎源码收录[内置模组](../mods/README.md)，包含供开发者参考的 OrbitGame 应用和示例资源，不包含 OrbitCombat 包。默认原生 SDK 不安装游戏与面板。桌面启动器、通用视口和状态解码由独立 Viewer 提供。旧版对照脚本留在游戏仓库。

| 原始输入 | 独立目录 |
|---|---|
| `third_party/rebound/src`、`third_party/jolt/Jolt` 及各自许可证 | 保留原路径 |
| JoltConsumer、接触扫掠、Rail 和轨迹数值头文件 | `native/support/` |
| `engine src/distribution/` | 独立版根目录和使用说明 |
| `engine src/science/`、`sdk/`、`sdk_check/` | 独立版同名目录 |
| `engine src/mods/` | `mods/`，包含 OrbitGame 应用示例、控制器、约束与规划库，排除独立战斗包 |
| `engine src/viewer/frontend/mods/`、`viewer/examples/breeze/frontend/` | `mods/<id>/frontend/` 和 `sdk/template/frontend/` |
| `flight-day1.trk`、船型清单中 `shared_models` 指向的模型和地月贴图 | `mods/data/`，关卡与船型 JSON 随 `mods/orbit_game/` 源码分发 |

## 审核与导出

在当前 Windows 源根执行，`$out` 为独立的外部验证目录。工作区尚未提交时可以在两个步骤都传 `-WorkingTree`，它只把 `engine src/` 的工作区内容加入临时索引。共享数值源码与第三方依赖使用 HEAD。

```powershell
$preview = Join-Path $out 'candidate'
& '.\engine src\tools\export-engine.ps1' -OutputDirectory $preview
$verified = (Get-Content -Raw -LiteralPath (Join-Path $preview 'export.json') | ConvertFrom-Json).tree
```

将候选源码压缩包解到受管 WSL 临时构建目录，独立执行 [README](../README.md) 中的受管诊断。以全新源码根为 `-S`，不要传入旧游戏安装或源码参数。独立引擎不配置桌面测试。独立 Viewer 配置时加 `-DORBIT_TEST_DESKTOP=ON` 和 `-DORBIT_TEST_ENGINE=<已安装引擎目录>` 验证跨目录启动及连接。完成编译、CTest、安装和消费者验证后，使用同一个目录树哈希导出本地分支与可离线克隆的 Git bundle。

```powershell
& '.\engine src\tools\export-engine.ps1' -OutputDirectory (Join-Path $out 'verified') -PublishVerifiedTree $verified
```

导出脚本不会访问远端。它只更新专用分支 `orbit-engine`。Git bundle 可由外部用户通过 `git clone -b orbit-engine OrbitEngine.bundle OrbitEngine` 读取。后续两仓库都有人修改时，先对照历史并合并，禁止覆盖远端分支。新树不含原游戏历史或本机缓存。原有第三方许可随源码保留，自研代码未自行选定开源许可。

## 从引擎安装编译官方应用

在原仓库中使用受管 WSL 诊断，传入已经独立安装的引擎目录 `$sdk` 和全新的外部游戏构建目录。下面的 `$combined` 是测试用的 Viewer 安装副本，禁止指向正式安装。脚本不覆盖默认启动清单。

```powershell
Invoke-OrbitEngineDiagnostic @('cmake','-S','engine src/mods/orbit_game','-B',$gameBuild,'-G','Ninja',
    '-DCMAKE_BUILD_TYPE=Release',('-DCMAKE_PREFIX_PATH=' + $sdk))
Invoke-OrbitEngineDiagnostic @('cmake','--build',$gameBuild,'--parallel','6')
Invoke-OrbitEngineDiagnostic @('cmake','--install',$gameBuild,'--prefix',$combined)
Invoke-OrbitEngineDiagnostic @(($combined + '/orbit'),'--engine',$sdk,'--godot',$godot,'--application','orbit_game','--headless','--self-test')
```

这条路径使用 `find_package(orbit_engine 1.0.3.0 EXACT CONFIG REQUIRED)`，只从 SDK 取得头文件、推进扩展与库，从原仓库取得官方游戏源码和资源。自有应用不要求链接官方游戏。

## 生成 SDK 压缩包

对干净的独立安装运行 `tools/sdk_bundle.py --target linux|windows --sdk <安装目录> --toolroot <工具链根> --output <新外部目录>`。使用与桌面打包相同的受管 Python 3.11 和工具链许可文件。Linux 打包需要 patchelf。SDK 含头文件、共享库、CMake 导入目标、检查器、原生模板和科学工具。分别复核归档内的 SHA256SUMS、重定位构建和样例控制器。

## 生成独立 OrbitGame 包

先用前述受管入口执行 `cmake --build <游戏构建目录> --target orbit_game_source`。生成的 ZIP 位于构建目录的 packages 下。解到全新临时位置后，用独立 SDK 执行[游戏构建说明](../mods/orbit_game/README.md)中的配置和 `orbit_game_package` 目标。运行库不含游戏，游戏包不含运行库。游戏前后端一起发布，解压后核对 OrbitGame-SHA256SUMS。在独立 Viewer 中执行 `--engine <SDK> --application orbit_game`，另外验证不加载应用的 `--empty` 和 `--sandbox`。

开发者可以在验证专用进程中设置 `ORBIT_GAME_TEST_TOUR=1` 并提供 `ORBIT_RAIL_DIR`，再执行 `--headless --self-test`。额外检查木卫巡游设置读写、有限推力、选择途经站、确认和分段实况推进。此选项仅在自检中有效。日常无需外部星历即可运行默认测试。


## OrbitCombat 分发

在游戏仓库中维护 [OrbitCombat](../mods/orbit_combat/)。使用相同的两阶段导出命令，两次均传 `-Project OrbitCombat`。导出树必须与游戏提交的 `engine src/mods/orbit_combat` 子树逐字节一致。独立分支 `orbit-combat` 只继承本包历史。构建时用匹配的 SDK 和引擎源码中的 `mods/orbit_planner`。独立编译、解压安装并运行千船和双船自检，确认撤包后仍可普通飞行，再发布已验证的树。

完整游戏 Release 随附战斗包。独立 OrbitGame 模组 ZIP 和引擎 SDK 分别继续单独分发。OrbitCombat 的源码与平台模组 ZIP 发布在 [OrbitCombat 仓库](https://github.com/DaiYiZhi/OrbitCombat)。

## OrbitViewer 分发

同一导出脚本加 `-Project OrbitViewer`，分别使用全新的候选目录和验证目录，按上面的流程核对目录树，再传该项目自己的哈希给 `-PublishVerifiedTree`。Viewer 使用单独的 `orbit-viewer` 分支与 bundle，只有客户端、界面示例、测试及通用打包脚本。引擎使用 `orbit-engine` 分支，界面资源只允许出现在指定 Mod 或 Breeze 模板的前端目录中。两边都无需切换源工作区。

将客户端候选包解压，在受管 WSL 中使用独立 CMake 项目编译。安装后的客户端只需知道引擎根目录。使用 `tools/viewer_bundle.py --target linux|windows --viewer <独立客户端安装> --resources <已校验的 Godot 压缩包和许可目录> --output <外部目录>` 打包。完整桌面端可用游戏仓库的 `tools/desktop_bundle.py`，传组合安装目录，或分别传 `--sdk` 和 `--viewer`，提前装好同一个游戏包的两端。

应用 API 0x00060001 和控制器 ABI v1 未变。新版本的官方游戏构建锁定 1.0.3.0 SDK。与 Viewer 协商的是 `orbit.sandbox.v1`，不会把游戏逻辑装入引擎。独立启动、已有服务接入、两平台解压验证和移除游戏后的回归均使用临时安装。
