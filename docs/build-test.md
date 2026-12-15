# The Orbit Game 构建与测试合同

本文定义 `build`、`test`、产物安装和 manifest 的严格合同。机器依赖安装见
[windows-wsl-install.md](windows-wsl-install.md)，日常使用见
[QUICKSTART_zh-CN.md](../QUICKSTART_zh-CN.md)，源码发布见
[source-release.md](source-release.md)。

## 公共入口

在 Windows checkout 根目录执行：

```powershell
.\the-orbit-game.ps1 doctor
.\the-orbit-game.ps1 build
.\the-orbit-game.ps1 test
```

默认配置是 `Release`。可选配置为 `Debug`、`Release` 和 `Distribution`：

```powershell
.\the-orbit-game.ps1 build -Config Release
.\the-orbit-game.ps1 test -Config Release
```

`the-orbit-game.ps1` 是协作者唯一公共入口。`tools/build/dev.py` 和
`tools/wsl/run.ps1` 是安装、诊断和维护所需的内部执行层，不应包装成另一套
公共流程。

## Build 合同

一次 `build` 只进行一次 source identity 读取和一次 Windows source → WSL
native shadow 同步；随后在同一个已准备的 shadow 中完成：

1. 编译检查 `src/the_orbit_game/` 以及 `tools/build`、`tools/runtime`、
   `tools/release` 中的 first-party Python；
2. 在 `src/frontend/` 执行 strict Vue/TypeScript 检查；
3. 构建隔离的 production frontend；
4. 以选定配置构建 `src/native/jolt_consumer/` 与 vendored Jolt，独立配置/构建其
   `flight_core/` C++ 数值库，避免继承 Jolt 的浮点优化选项；
5. 独立使用 CMake/Ninja 编译 `src/native/sim_core/` 共享库与 CTest 可执行文件。对 frontend、Jolt、flight core、sim_core、toolchain 与 runtime inputs 计算 SHA-256；
6. 把 first-party runtime、frontend、Jolt、examples、resources 以及按顺序
   安装的 vendored REBOUND/REBOUNDx 及 flight core 组装为只读 WSL payload；
7. 安装 Windows launcher/selection records，并写 WSL 与 Windows manifests。

组装 Python 层时，两次本地 pip 构建均使用 Linux 锁文件中的 setuptools 和 wheel。
安装器把 sim_core 放在 `python/the_orbit_game/sim_core/libthe_orbit_game_sim_core.so`，从暂存的 payload 加载并验证 C ABI v1。
REBOUNDx 从本次暂存的 REBOUND 读取头文件，两步都可以离线运行。

`build` 不执行测试、不 bootstrap 缺失依赖、不修改 tracked source，也不生成
或读取 tracked `static/`。仓库没有 `build -UpdateStatic`；production frontend
是 immutable runtime 的组成部分。

tracked ephemeris kernel manifest、上游 attribution 和第一方 body metadata
属于 source/runtime provenance；机器本地
`third_party/ephemeris/kernels/` raw 与任何 `temp/ephemeris/` cache 不进入
source sync、runtime digest 或 immutable payload。它们也不会因为一次普通
`build` 被下载、复制或改写。

缺少 Conda、vendored Python package、frontend dependency、Chromium
时，回到 [windows-wsl-install.md](windows-wsl-install.md) 修复安装，而不是在
build 中临时安装替代版本。

## 身份与摘要

The Orbit Game 区分三个摘要：

| 名称 | 用途 |
|---|---|
| source content digest | 完整 source/release provenance；涵盖当前 checkout 的受控 source 内容 |
| runtime input digest | 只涵盖会改变 runnable payload 的源码、配置、vendored runtime 与构建工具 |
| runtime digest | runtime input digest + build configuration + toolchain fingerprint；作为 immutable payload/launcher 的内容地址 |

因此，仅修改不参与运行的说明文档会改变 source provenance，但不应迫使完全
相同的 runtime payload 获得新地址；任何 runtime input、lock、配置、构建工具
或 toolchain 变化都会生成新的 runtime digest。

运行输入身份使用 `the_orbit_game.runtime-input-identity.v2`，只记录运行文件内容摘要、
文件数，以及需要时返回的仓库相对文件清单。Git commit、tag、clean/dirty、
完整 source digest 与源码绝对路径保留在 source provenance 中，不参与运行
输入是否过期的判断。因此构建后提交相同内容，仍可直接 `test/start`。

本机 raw kernel 不以绝对路径或 mtime 进入上述摘要。需要消费 kernel 的
ephemeris 动作必须先按 tracked manifest 验证文件，并为派生 cache 记录实际
kernel SHA-256、`body_constants.json` SHA-256、转换参数、tool version 与输出
SHA-256；因此同名但不同内容的 kernel 不能静默复用旧 rail。

摘要算法按 repo-relative POSIX path 的 UTF-8 字节顺序排列文件，并依次输入：

```text
path UTF-8 + NUL + lowercase file SHA-256 ASCII + NUL
```

mtime、clone 盘符和绝对路径不进入内容摘要。Git checkout 由 Windows
`git.exe` 发现受控文件；无 Git 的 source release 由 `THE_ORBIT_GAME_RELEASE.json`
提供只读 release identity，并额外计算当前内容状态。

## 产物与状态位置

### WSL per-checkout state

下列路径用于新安装。升级时沿用 Windows 数据，并从同一 checkout 的旧 WSL 状态导入 Operator 配置，
详见[旧版升级](../QUICKSTART_zh-CN.md#旧版升级)。

默认 state root：

```text
${XDG_STATE_HOME:-$HOME/.local/state}/the-orbit-game/<source-path-hash>/
  workspace/                         managed ext4 shadow
    temp/artifacts/
      <Config>/<runtime-prefix>/
        frontend/                    isolated production frontend
        jolt/JoltConsumer            verified native executable
        flight/libthe_orbit_game_flight_core.so verified numerical shared library
        build-manifest.json          WSL artifact manifest
  source-manifest.json               sync identity and file metadata
  sync.lock                          synchronization lock
  playwright/                        Chromium cache
  installed-runtime/
    operator/config-v4.wsl.json      mutable Operator configuration
    runs/ and logs/                  owned runtime state
```

可用 `-StateRoot` 或 `THE_ORBIT_GAME_WSL_STATE_ROOT` 覆盖，但目标必须是绝对的 WSL
native 路径，并与 Windows source 互不包含。

### WSL immutable installation

默认 payload root：

```text
${XDG_DATA_HOME:-$HOME/.local/share}/the-orbit-game/installations/
  <Config>/<runtime-digest>/
    python/                           first-party + vendored Python layer
    frontend/                         production web assets
    bin/JoltConsumer
    examples/
    resources/
    tools/runtime.sh
    runtime-manifest.json
```

`THE_ORBIT_GAME_WSL_INSTALL_ROOT` 可供隔离验证覆盖此根。已存在的同 digest payload 只会
在完整 manifest/hash 验证后复用，绝不会就地覆盖。

### Windows installation

默认 Windows install root 相对于源码根目录为 `..\The Orbit Game Runtime`：

```text
..\The Orbit Game Runtime\
  the-orbit-game-runtime.ps1
  current.json
  installations\<Config>\<runtime-digest>\<host-binding-digest>\
  temp\ephemeris\
    downloads\ outputs\ rails\ tests\
  data\
    rails\
  packages\
```

可使用 `-InstallRoot`/`THE_ORBIT_GAME_INSTALL_ROOT`、`-DataRoot`/`THE_ORBIT_GAME_DATA_ROOT`、
`-TempRoot`/`THE_ORBIT_GAME_TEMP_ROOT` 与
`-EphemerisRoot`/`THE_ORBIT_GAME_EPHEMERIS_ROOT` 覆盖。install/data/temp root 与 source
checkout 不得互相包含；ephemeris root 默认是 source 内受控的
`third_party/ephemeris/`，也可选择包含同结构 manifest/kernels 的其他本地
Windows 目录。Windows install record 引用 verified WSL payload，不复制 Linux
native binary 回 source checkout。同一 runtime digest 在不同 distro、用户、
Conda prefix、state root、外部 roots 或 source provenance 下使用独立
host-binding digest，不会静默复用另一套主机绑定。

`data\` 是用户持久数据根；`-DataRoot` 只覆盖这一位置。正式采用的 Rail 使用
逻辑 `data/rails/...`，物理映射到 `<DataRoot>\rails\...`。逻辑
`temp/ephemeris/...` 只保存下载、生成的 JSON/REBOUND、候选 Rail 和测试 cache，
在 installed runtime 中默认映射到
`<InstallRoot>\temp\ephemeris\...`；显式 `TempRoot` 时映射到
`<TempRoot>\ephemeris\...`，始终不随 `DataRoot` 改变。Windows source 维护工具
则把相同逻辑 cache 写到 ignored `<SourceRoot>\temp\ephemeris\...`。

Windows 构建记录位于
`%LOCALAPPDATA%\The Orbit Game\builds\<runtime-digest>\<host-binding-digest>\build-manifest.json`。
主机绑定与安装 manifest 使用 `the_orbit_game.windows-host-binding.v2` 和
`the_orbit_game.windows-installation.v2`，跨平台构建记录使用
`the_orbit_game.orchestrator-build.v3`。旧记录保留，重新 build 产生新的兼容安装。

WSL/Windows manifests 记录 runtime/source identity、配置、工具版本、artifact
路径及 SHA-256、immutable installation 和 Windows launcher manifest。任何缺失、
额外或被修改的 payload 文件都会使验证失败。

WSL build manifest 使用 schemaVersion 3：artifact 路径相对于 shadow 根，
`runtime.installation` 为相对于所选 WSL install root 的 `<Config>/<digest>`，
`runtime.manifest` 为安装内的 `runtime-manifest.json`。校验拒绝绝对 artifact
路径和逃逸安装根的路径。Windows 根入口的相对路径参数统一以源码根解析。
跨 Windows/WSL 进程启动所需的主机记录和日志会显示解析后的绝对位置；这些
位置由参数、环境变量和系统目录发现，不是源码中的固定机器路径。

ephemeris raw/cache 不属于 immutable installation 文件集合。raw kernel 的
校验结果与 cache provenance 属于对应 ephemeris 操作记录，不能伪装成 build
artifact，也不能通过手工编辑 build manifest 绕过。

## Test 合同

### 扩展轨道验证档位

`test -OrbitalValidation Standard|Nightly` 在完整 gate 成功后继续运行版本化
轨道验证，不能和 `-Quick` 合用。`-ValidationBudgetMinutes` 只在指定扩展档位时
有效；默认分别为 30/360 分钟，接受有限正值至 480 分钟。扩展预算不缩减完整
Release gate，也不把完整 gate 放进夜间预算。每个场景有独立进程组、截止时间、
资源上限和持久部分证据；只清理此次创建的进程。

一次公共命令仍只有一次初始源码同步。扩展测试使用已验证 immutable 安装，
记录运行时加载路径、安装身份、profile/测试源码摘要和参考依赖版本；不修改
产品默认或采用任何 Rail。报告目录遵守 `-TempRoot`，输入发现遵守 `-DataRoot`
与 `-EphemerisRoot`。完整定义见[轨道验证程序](orbital-validation.md)。

完整 gate 新增验证程序的短回归；高精度参考依赖按安装文档的
`bootstrap-validation` 精确 wheel lock 安装。小时级测试仅由显式扩展档位启动。
扩展程序内部退出码：0 表示所选完整档位执行完成且无失败/不可信参考，1 表示
检查或执行失败，2 表示不完整。公共 PowerShell 层保证非零失败传播，但不承诺
保留内部数值退出码。完成执行不等于全部场景取得精度认证，更不等于性能采用。

### 完整 gate

```powershell
.\the-orbit-game.ps1 test -Config Release
```

`test` 不隐式重建。它先计算当前 runtime inputs，检查 `current.json`、Windows
orchestrator manifest、WSL build manifest、immutable installation、Windows launcher 和各 artifact hash。stale、mixed、不同配置或被篡改的产物都会失败，
统一修复命令是：

```powershell
.\the-orbit-game.ps1 build -Config Release
```

完整 gate 包括：

- Python unit/integration/contract/protocol tests；
- Vue/TypeScript strict check；
- Playwright 启动页交互测试；
- 与当前构建版本匹配的 sim_core CTest、Python ABI、慢读/重连/并发控制，以及10,000 艘航天器、512 行实况数据经生产网关到无头 Godot 的解码、预测和机动确认验收；
- 真实 Release `JoltConsumer` TCP e2e；
- 原生机动 REBOUND/Rail 真实 TCP 预览、确认、执行和运行中修改；
- 地球轨道一小时预览/执行误差 < 0.1 m、< 1e-4 m/s，解析燃料核算；
- 预览进程崩溃隔离、过期确认拒绝、100 次重复预览/提交/执行；
- Godot 无窗口场景、计划库、飞行终端、实况连接和机动修订；
- Operator 启动页、实况与飞行窗口独立启停、按需 Jolt 联动物理演示与启动失败回滚。

Jolt executable 缺失、native e2e 或机动验收被 skip、runtime identity
不匹配或 Playwright 缺失均是 gate 失败。

### Quick edit-loop check

```powershell
.\the-orbit-game.ps1 test -Quick
```

Quick 仍要求当前 matching build，但只执行 Python compile、协议、选定的
portable tests 和 frontend typecheck。它不替代
Jolt TCP e2e、完整 Playwright 或 release gate。

### Godot 客户端验收

完整测试需要 WSL 中可用的 [Godot 4.6](../QUICKSTART_zh-CN.md#godot-运行环境)。无窗口客户端覆盖实况连接、本机场景、计划编辑器和终端。缺失或跳过这些用例会使门禁失败。带窗口的渲染基准另行运行。

### Godot 2000 船压力基准

在 Windows 源根用 PowerShell 运行。先完成当前 Release 的构建与校验。以下受管 WSL 诊断可测量带渲染的交会、千船持续燃烧和无机动的服务端开销，完整测试门禁仍按上文执行。[本机关卡协议](runtime-protocol.md#local-stress-scene)说明了订阅范围和授权条件。

带窗口的诊断沿用所选安装的 [Godot 渲染设备选择](../QUICKSTART_zh-CN.md#godot-运行环境)。跨版本对照时先核对 `client.log` 中的 `Using Device`，旧安装可能默认使用 CPU。无窗口测试不要求 GPU。

先读取当前 Windows 安装记录中的 WSL 路径和运行环境。若构建时单独传了 `-InstallRoot`，请将 `$installRoot` 设为该 Windows 目录。两个脚本的 `--installation` 指向含 `runtime-manifest.json` 的已校验 WSL 安装根，`--output` 接受外部 Windows 或 Linux 绝对目录。每轮使用新的报告目录。

```powershell
$installRoot = $env:THE_ORBIT_GAME_INSTALL_ROOT
if (-not $installRoot) { $installRoot = Join-Path (Split-Path -Parent $PWD.Path) 'The Orbit Game Runtime' }
$current = Get-Content -LiteralPath (Join-Path $installRoot 'current.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$record = Get-Content -LiteralPath (Join-Path $installRoot $current.installationRecord) -Raw -Encoding UTF8 | ConvertFrom-Json
if ($record.config -ne 'Release' -or $record.runtimeDigest -ne $current.runtimeDigest) {
    throw '请先选择已校验的 Release 安装'
}
$installation = $record.wsl.payloadRoot
$reports = Join-Path $record.tempRoot ('reports\flight-' + [guid]::NewGuid().ToString('N'))
$runner = @{
    Config = 'Release'
    Distro = $record.wsl.distro
    WslUser = $record.wsl.user
    CondaBase = $record.wsl.condaBase
    CondaPrefix = $record.wsl.condaPrefix
}
```

**带渲染的交会与锁定**需要 WSLg 和 [Godot 4.6](../QUICKSTART_zh-CN.md#godot-运行环境)。脚本在临时副本中打开真实窗口和本机 WebSocket，等待 2000 艘船的暂停首帧及通过审查的预览，随后在诊断窗口中模拟确认机动与授权锁定。

```powershell
$renderArgs = @('exec', '--', 'python', 'tools/benchmarks/godot_flight.py',
    '--installation', $installation, '--output', (Join-Path $reports 'render'),
    '--stress', '--no-captures')
.\tools\wsl\run.ps1 @runner -DevArguments $renderArgs
```

- `--stress` 固定以 1× 推进 28 仿真秒，前 10 秒巡览地球、月球、金星和火星系统质心，随后切换到近距交会。全程保留双船遥测侧栏。脚本核对每个天区各 500 条参考轨道、近距隐藏背景线、两次点火、Jolt 锁定和最终结果。成功要求进程正常退出、日志无 `ERROR:` 且恰有一条 `ok=true` 的 `CASE`。外层超时为 240 秒。`--seconds` 仅用于普通镜头回放。
- `--no-captures` 跳过截图回读，仍保留窗口渲染。需要截图时去掉该参数，单独记录这一轮结果。查看 `render/client.log` 和 `render/frames.json`，游戏还会尝试写入 `stress-*.json`。比较前核对 `gpu`、`window`、`vsync`、`max_fps` 和 Godot 版本。
- 客户端 `load_ms` 从进入基准到暂停首帧和双船角色就绪，`preview_ms` 记录发出预览到收到结果的等待。`render_ms`、`orbit_ms`、`near_ms` 统计运行期间两次绘制完成之间的间隔，首次绘制作为计时起点。`over_33ms` 统计超过 33.333333 ms 的次数。截图模式输出 10 张 PNG，在采样结束后还会检查重测、取消预览、列表翻页、搜索、切换火星航天器、点选与接管船的预测线拾取、参考轨道筛选和自由驾驶暂停。
- 服务端 `server.step_ms` 计每次实况推进，`windows_ms` 按物理窗口分列检查点、IAS15、采样与 Jolt，`encode_ms` 和 `kin_bytes` 仅统计运行期间实际编码的 KIN1。`realtime` 是仿真时长与提交后实耗时间之比。客户端按最近秩求分位数，服务端使用 NumPy 默认插值。成功判定不设 FPS 门槛。

#### Godot 1000 船持续燃烧

复用上面的安装变量、WSLg 和 Godot 4.6。诊断在临时副本中模拟确认，按 1× 运行 304 仿真秒，外层超时为 540 秒。去掉 `--no-captures` 可保留菜单、预览、四个天区、关机前后以及结果页的截图。

```powershell
$burnArgs = @('exec', '--', 'python', 'tools/benchmarks/godot_flight.py',
    '--installation', $installation, '--output', (Join-Path $reports 'burn'),
    '--fleet-burn', '--no-captures')
.\tools\wsl\run.ps1 @runner -DevArguments $burnArgs
```

查看 `burn/client.log`、`burn/frames.json` 和 `burn/stress-burn-*.json`。脚本核对每区 250 条参考轨道、实际燃烧数量和关机帧。服务端逐步核对 1000 艘船同时点火与燃料账本。全程 `server.step_ms.count` 为 6080，单独的 `server.burn_step_ms.count` 为 6000。绘制帧间隔用 `render_ms` 比较。

#### 其他飞行诊断

**手动机动预览和执行**　沿用上面的安装变量，在临时本机太阳系关卡中接管 SC-02，编辑 T+60 s 节点。前两次手动请求完整预览，后两次勾选松手自动预览。脚本在本次临时会话中通过确认框提交最后一份方案，以 10× 运行到关机后至少 10 仿真秒，核对实际耗油和预览是否一致。

```powershell
$manualArgs = @('exec', '--', 'python', 'tools/benchmarks/godot_flight.py',
    '--installation', $installation, '--output', (Join-Path $reports 'manual'), '--manual-burn')
.\tools\wsl\run.ps1 @runner -DevArguments $manualArgs
```

`manual/frames.json` 中的 `preview_ms` 和 `release_ms` 分别从手动请求和松手计时到结果绘制完成，后者含自动预览等待。`render_ms` 统计运行中的帧间隔，`burn_render_ms` 单列燃烧期间的帧间隔，`step_ms` 仅统计窗口收到的 KIN1 对应的服务端推进耗时。`slow_frames` 按仿真秒、帧间隔毫秒、预测版本记录超过 33.33 毫秒的帧。对照时匹配 `gpu` 和 `window`。

下方的 `--controls` 检查空选和仅选中一艘船时打开交战视角、手动换轴、+100 m 基准面、穿面、分色时间轴与可达范围。对比 `reach-before.png` 和 `reach-after.png`，检查编辑手柄从 1 m/s 改到 180 m/s 时，`frames.json` 里 `reach.radius_m` 与 `reach.edited_m` 保持一致。脚本只做预览，不确认机动。

主图还会检查选中其他航天器作为参考系时保留原相机和图层、按 SC-37 的积分轨迹截取两圈、地月与日地拉格朗日点取景，以及 L1 的名册选择和居中。`frames.json` 的 `orbits` 记录请求时长、实际截止时间、圈数、交互样本数和背景轨迹数。

「预测周期」从主图内打开。`--controls` 对照当前基准面开关垂线前后的画面，并在独立的 1 小时预演中选择第 1320.125 秒，确认本局只推进到该时刻且保持暂停。`frames.json` 中的 `stop` 记录起点、选择和实际时间，`step` 另测直接推进后的只读回放。

**2000 船拟合对照**复用上面的 `$runner`、`$installation` 和 `$reports`。将 `$baseline` 设为之前已验证的 Release 安装记录中的 `wsl.payloadRoot`。两个版本都需要支持 stress 关卡的持续点火拟合。

```powershell
$fitArgs = @('exec', '--', 'python', 'tools/benchmarks/flight_fit.py',
    '--baseline', $baseline, '--installation', $installation,
    '--output', (Join-Path $reports 'fit'), '--rounds', '2', '--edits', '4')
.\tools\wsl\run.ps1 @runner -DevArguments $fitArgs
```

每组按旧版、新版、新版、旧版启动独立进程。`fit/flight_fit.json` 分别统计直接拟合与正式预览的首次请求和连续编辑中位数。正式预览包含预测进程、IPC 和 Jolt 复核，计时到获得可确认令牌为止。脚本不提交任何计划。计时外再从完整快照独立推进到比较时刻，核对轨迹、事件、余油、终点误差和实况隔离。跨版本的物理结果不同会保留差异并报错。

**飞行操作与遮挡检查**复用上面的安装变量，检查真实窗口中三个缩放尺度的地球表面、前后景深度、月球轨迹、双船选择、完整预览、手动节点拖动、百船和两千船的 10× 运行及步进回放。主图天球截图展示外部视角下的透明经纬网、按住 Alt 悬停时的吸附预览和 4K 下的磨砂名册。还会并用天球、对接、交战和机动编辑器，依次检查 960×540、1280×760、1920×1080、2560×1440、3440×1440、3840×2160 的布局边界和相机还原。诊断不提交机动。截图和计时写入 `controls`。

主菜单检查使用独立的临时个人目录。对比 `00-menu.png`、`menu-editor.png`、`menu-custom.png`、`menu-benchmark.png` 和 `menu-960.png`、`menu-3840.png`。无窗口场景测试另行检查个人配置加载、导出、保存、回退、按键和按场景 ID 启动。

磨砂模式下，`map_pixels` 应匹配整个窗口的物理像素，镜头中心仍对准可操作的主图区 `field`。诊断把选中船平移到编辑器下方，比较同一镜头的 `glass-flight.png` 和 `solid-flight.png`，检查目标颜色、拾取隔离和投影中心。实色模式只渲染主图区。

随后诊断在磨砂模式下连续平移星图 90 帧，按顺序跟踪主菜单按钮、机动编辑器标题和底栏暂停按钮的文字。报告 `hud.minimum_visible_fraction` 记录各区域最差一帧仍清晰可见的笔画像素比例。任一区域低于 90% 时保留 `hud-failure.png`。采样读取 Godot 已绘制的窗口图像，无法覆盖宿主桌面合成后的显示异常。

```powershell
$controls = @('exec', '--', 'python', 'tools/benchmarks/godot_flight.py',
    '--controls', '--installation', $installation, '--output', (Join-Path $reports 'controls'))
.\tools\wsl\run.ps1 @runner -DevArguments $controls
```

**无渲染的服务端对照**依次创建 `solar` 的 100 艘船和 `stress` 的 2000 艘船。两个关卡采用各自的固定部署和元数据传输方式，比较结果包含两者的差异。

```powershell
$serverArgs = @('exec', '--', 'python', 'tools/benchmarks/flight_stress.py',
    '--installation', $installation, '--output', (Join-Path $reports 'server'),
    '--warmup', '20', '--steps', '120')
.\tools\wsl\run.ps1 @runner -DevArguments $serverArgs
```

默认预热 20 步，再连续采样 120 步，每步真实推进 50 ms 仿真时间。加 `--unpaced` 可取消步间等待。脚本独占新建 `server/flight_stress.json`，保留安装摘要、种子、星历摘要和逐步数据。每组分别记录一次世界初始化、会话初始化与首个完整 KIN1。稳态 `metrics` 给出均值、最近秩 P50、P95、P99 和最大值。

另选新的输出目录并追加 `--detailed-ships`，可在这两组场景中保留原始对接双船和轨道，把其余 98 或 1998 艘换成双舱渡舟，接管 SC-37，逐帧携带性能读数并检查大船队的增量元数据。此选项测量滑行与组帧，不含渲染。

**千船独立点火**　沿用上面的安装变量，在一次性诊断世界中比较同推力和各船独立推力。
每轮使用一份已校验的 Release 安装。比较新旧版本时分别传入它们的安装根，并换用新的输出目录。

```powershell
foreach ($mode in @('shared', 'independent')) {
    $burnArgs = @('exec', '--', 'python', 'tools/benchmarks/flight_stress.py',
        '--installation', $installation, '--output', (Join-Path $reports $mode),
        '--ship-burn', $mode, '--warmup', '20', '--steps', '120', '--unpaced')
    .\tools\wsl\run.ps1 @runner -DevArguments $burnArgs
}
```

两组均在 `stress-burn` 的 1,000 条轨道上使用双舱船，接管 SC-37。各船沿自己的 RTN 顺轨方向推进，
从点火时刻开始预热。共享组全部为 12,000 N，独立组按从零开始的部署序号 i 使用 `11000 + 2i` N。
测量期间检查在烧数量和事件，结束后逐船用恒推力耗油及两舱位置核对余量和质心。
同一负载、步数和预热条件下，可比对报告中的 `final_state_sha256` 与 `fuel_com_sha256`。
前者覆盖末帧的 FP64 位置速度列，后者覆盖末帧各船 ID、余量和质心。计时不含预测、网络和绘制。
运行 `tools/benchmarks/native_sanitize.py` 时也会检查[船型原生用例](../tests/native/test_ship_dynamics.py)。

| 字段 | 统计范围 |
|---|---|
| `step_ms` | `FlightWorld.step`，含真实 IAS15 和 Jolt 查询 |
| `frame_ms`、`frame_bytes` | `FlightSession.frame()` 生成 KIN1 的时间与包长 |
| `tick_ms`、`tick_over_50_ms` | 同一步从开始推进到编码完成的耗时及超过 50 ms 的次数 |
| `snapshot_ms` | 在最终时刻暂停，额外预热一次后重复调用 `world.service.snapshot()` 共 `--steps` 次，独立计时 |

默认滑行对照没有接管飞船或安排机动。各组的步间等待均不计入耗时，不能从 `tick_ms` 推算客户端 FPS。

### C++ 机动会话对照

沿用上节的 `$runner`、`$installation` 和外部报告目录 `$reports`。迁移前保留已验证的
Release 安装记录，在构建新版本前记下该记录的 `wsl.payloadRoot` 作为 `$baseline`。
不要把 Git 的 HEAD 当成带有未提交改动的基线。新旧安装均需支持本机 Flight 压力关卡。

```powershell
$sessionArgs = @('exec', '--', 'python', 'tools/benchmarks/maneuver_session.py',
    '--baseline', $baseline, '--installation', $installation, '--samples', '20')
foreach ($suite in @('live', 'matrix', 'mixed')) {
    $options = $sessionArgs + @('--output', (Join-Path $reports $suite))
    if ($suite -ne 'live') { $options += "--$suite" }
    .\tools\wsl\run.ps1 @runner -DevArguments $options
}
```

三组分别写入新的子目录。脚本按 A/B/B/A 顺序运行，每轮把最初四次和后续至少 20 个
样本分开记录。比较前核对运行摘要、CPU 亲和性、场景、输出量和数值差异。

- 默认组记录交互与正式预览从服务收到命令到第一块和完整返回的时间、舰队推进、2000 船
  同时燃烧的实况步进和 KIN1 编码。另做两轮新版本的 1/2/4 线程诊断和各 1000 步长跑。
- `--matrix` 覆盖 P0 配置中的 16 组、36 组船数和引力源与采样密度组合、精确 reference
  以及独立 sim_core 的同步预览。超点数的原请求先验证拒绝，再用等量可见列对照。
- `--mixed` 在暂停的 2000 船世界并发请求玩家、CLI、21×21 选窗和后台 future。
  复核结果不提交，选窗的预热样本复用已传播的轨迹。

以上都是受管 WSL 诊断。浏览器另看 Playwright 的 `maneuver gesture` 与
`interactive-performance.json`。完整工程验收仍执行上文的根命令。
各指标范围和采用结论见[机动迁移结果](maneuver-cpp-migration-results.md)。

## Build manifest freshness

`test` 与 `start` 通过 Windows `current.json` 选择当前配置/runtime digest，
然后验证：

- runtime input digest 与当前 checkout 一致；
- configuration 与命令一致；
- Windows dispatcher、installation `SHA256SUMS`、record 和 worker manifest 未变化；
- WSL artifact/payload manifest 文件清单与哈希完全一致；
- active toolchain fingerprint 与 build 时一致。

`start` 在一次 WSL 验证中取得当前源码的 runtime input digest 和经过校验的
runtime digest，两者都必须与 Windows 选中的安装一致。源码快照并发读取并计算
每个文件的 SHA-256，按原有路径顺序生成摘要。同步会校验 shadow 内容，并在写入
清单前再次核对源码文件的类型、大小、修改时间和路径集合。

不要手工编辑 `current.json`、manifest、shadow 或 installation。不要从另一
clone 复制 artifact。源码或环境发生有效变化后重新 build 即可，新版本会以
新 digest 并存安装，旧版本保留供诊断/回滚。

## Runner、同步与并发安全

`tools/wsl/run.ps1` 负责选择发行版/用户、用该发行版自己的 `wslpath` 转换
任意 Windows source path、Base64 无损传参，以及启动统一 Bash 环境。
`tools/wsl/dev.sh` 负责 Conda 激活、PATH guard、proxy bypass、temp、pycache、
Playwright 和 Git guard。`tools/build/dev.py` 才负责 source identity、同步与
构建动作。

同步保留以下 fail-closed 保护：

- per-checkout lock；
- source revision/content digest 前后检查；
- 逐文件 source manifest；
- 临时文件 + atomic replacement；
- symlink parent/leaf 防护；
- shadow tamper detection；
- Operator v4 用户配置的独立持久状态；
- Windows source、WSL shadow/state 互不包含检查。

Linux Git 始终被拒绝；runner 只允许 read-only Windows `git.exe` interop。

## 公共覆盖参数

```powershell
.\the-orbit-game.ps1 build -Distro Debian -WslUser alice `
  -StateRoot /home/alice/.local/state/the-orbit-game-lab `
  -InstallRoot "..\The Orbit Game Runtime" `
  -DataRoot "D:\The Orbit Game Data" `
  -Config Release
```

命令行参数高于对应环境变量；未提供时自动发现。常用变量为：

```text
THE_ORBIT_GAME_WSL_DISTRO
THE_ORBIT_GAME_WSL_USER
THE_ORBIT_GAME_WSL_CONDA_BASE
THE_ORBIT_GAME_WSL_CONDA_PREFIX
THE_ORBIT_GAME_WSL_STATE_ROOT
THE_ORBIT_GAME_INSTALL_ROOT
THE_ORBIT_GAME_DATA_ROOT
THE_ORBIT_GAME_TEMP_ROOT
THE_ORBIT_GAME_EPHEMERIS_ROOT
THE_ORBIT_GAME_BUILD_CONFIG
```

## 故障定位

### `doctor` 报 Conda 环境不存在

按 [windows-wsl-install.md](windows-wsl-install.md) 从 exact linux lock 创建
环境。不要创建仓库内 `.conda`，也不要让 runner 回退到 Windows Python、
Node 或 CMake。

### `import rebound` / `import reboundx` 失败

重新执行安装文档中的 `bootstrap-python`。确认日志显示 REBOUND 与 REBOUNDx
是两个顺序步骤；不要用 PyPI package 替代。

### Shadow/manifest tamper 或 source race

停止本次运行并重新 build。同步器会从 Windows authority 原子恢复 managed
文件。不要手工修补 manifest，也不要删除宽泛的 `$HOME`/WSL 根目录。

### Native e2e 失败

确认 manifest 中的 Linux `JoltConsumer` 存在且 hash 匹配，检查
`127.0.0.1:7780` 是否被未知进程占用，并查看 per-checkout runtime logs。
不能用 客户端距离推断替代 Jolt test。

### Frontend 缺失或旧页面

重新 build，确认 runtime digest 更新并由 `current.json` 选中。不要寻找或
创建 root `static/`，也不要从 shadow 手工复制 frontend files。
