# Orbit Engine · C++17

**开发或评审前必读 [PLEASE_FOLLOW_ME.md](../PLEASE_FOLLOW_ME.md)。** 先确认功能归属、状态写入方和依赖方向。

**English for mod authors** · [OrbitEngine development guide](https://github.com/DaiYiZhi/OrbitEngine/blob/main/README.en.md) · [Existing mods](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.en.md) · [OrbitViewer panels](viewer/examples/README.md)

1.0.4.0 提供 C++17 无界面物理库、可选后端宿主与 Windows / Linux 桌面程序。游戏仓库版本包含 Godot 4.6 通用视口和五个可选界面包。完整解压后启动 Windows 的 `orbit.exe` 或 Linux 的 `./orbit`，默认打开[轨道飞行](docs/game.md)。用 `--sandbox` 进入实验台，用 `--empty` 启动空世界。详见[桌面使用、插件与跨平台构建](docs/desktop.md)。

[OrbitViewer](viewer/README.md) 现为独立客户端。游戏工作区只在 [组合构建](integration.cmake) 中装配引擎、Viewer 与游戏。独立 OrbitEngine 收录[全部 Mod 源码](mods/README.md)，默认原生 SDK 不带界面脚本、桌面启动器或游戏资源。分目录运行请从 Viewer 使用 `--engine <引擎根目录>`。

P11–P13 新增[独立源码树与双向构建](docs/independent.md)、[外部 SDK 与模板](docs/sdk.md)、[控制器检查器](sdk_check/README.md)和[有限质量全 N 体实验](science/README.md)。独立 Viewer 默认提供实验台，轨道飞行应用按需编译和安装。SDK 的 C++ 共享库 SONAME 更新到 3，应用接口为 0x00060001。请重编以前的 C++ 调用方和官方游戏包。控制器 C ABI v1 保持不变。

P14 的[近距双体约束](mods/orbit_constraints/README.md)和 P15 的[转移与借力规划](mods/orbit_planner/README.md)是可通过公开 SDK 单独编译的库，官方应用在游戏侧链接它们。P16 在全 N 体世界提供可选的 AVX2、多线程、CUDA 与 FP64 OpenCL 引力实现，默认保留 REBOUND 参考路径。可关闭 `ORBIT_BUILD_GPU`。P17 提供[独立游戏包与版本锁定](mods/orbit_game/README.md)。独立引擎源码附带这三个目录及构建游戏需要的示例资源。

本目录取代[早期设计](../docs/physics-engine-extraction.md)中关于 Python SDK 的选型。P0–P9 提供物理、宿主、协议和桌面环境。P10 将飞行玩法作为可选的 [orbit_game](mods/orbit_game/mod.json) 应用加载。Python 仅用于旧版对照与维护打包。原游戏继续使用原运行路径，根目录的游戏构建和测试不包含本工程。

- [后端宿主、插件和力矩用法](docs/host.md) · [插件 C ABI](include/orbit/mod.h) · [C++ 宿主 API](include/orbit/host.hpp)
- [本机 WebSocket 协议和命令示例](server/README.md) · [三种 mod 验证流程](docs/mod-validation.md)

请用同版头文件重新编译 C++ 调用程序和插件。原生插件 ABI 独立协商，分别为 Windows 和 Linux x86-64 构建。仅加载显式选定的可信包。

## 最小用法

安装后的外部项目只需 [examples/CMakeLists.txt](examples/CMakeLists.txt) 中的 `find_package(orbit_engine CONFIG REQUIRED)` 和 `orbit::engine`。完整源文件见 [free_flight.cpp](examples/free_flight.cpp)。

```cpp
#include <orbit/engine.hpp>

int main() {
    orbit::World world;
    orbit::BodySpec b;
    b.id = "sample";
    b.inertial_mass_kg = 1000.;
    const auto ids = world.spawn_many({b});

    auto trial = orbit::World::fork(world.checkpoint());
    orbit::Force f;
    f.body_id = "sample";
    f.vector = {1000., 0., 0.};
    f.duration_s = 100.;
    f.mass_kg = orbit::Polynomial{1000., -1., 0.};
    trial.schedule_many({f});
    trial.advance_to(100.);
    const auto state = trial.state();
    world.remove_many(ids);
    return state.mass_kg.at(0) == 900. && world.time_s() == 0. ? 0 : 1;
}
```

在无外场条件下，恒定 1,000 N 净推力与每秒减少 1 kg 的惯性质量给出 `Δv = 1000 ln(1000/900)`，约 105.360516 m/s。引擎无须知道物体为什么改变质量。

## 输入和运行约定

| 主题 | 约定 |
|---|---|
| 单位与时刻 | SI，FP64，时间为相对秒。向量使用右手系。调用者决定初始坐标轴与历元。物体的初始位置和速度取世界创建或生成时的状态。默认恒定体轴角速度，单位 rad/s，姿态 XYZW 对应 `epoch_s`。设置固定 `inertia_kg_m2` 或给完整的 `mass_stages` 调用 `enable_profile_rotation()` 时姿态和角速度取创建时的值，支持体轴和惯性系力矩、偏心施力和角动量演化 |
| 全 N 体 | 默认 `Mode::NBody`，引力常数为 6.67430e−11。每个有限质量源设置 `gravity_mass_kg`，通常也把 `inertial_mass_kg` 设成相同值。默认引力质量为零，不对其他物体产生引力。正质量源支持完整相互作用，混排保留公开目录行序，默认 BASIC 引力仅在求解器内部对正质量源做稳定分组。当前禁止修改非零引力源的质量 |
| Rail | `Mode::Rail` 读取 Hermite v2，检查结构、单位、长度、FP64 数据、SHA-256 和时间覆盖。按元数据将 cm、m、km 的位置、速度和半径统一到 SI。可用 `rail_sha256` 锁定原始文件。同一进程中，重新打开的文件身份、版本和指定摘要一致时，可复用仍在使用的已验证只读映射。各世界独立持有插值缓存、软化参数和惯性原点。可选 `Origin` 以 SI 指定平移惯性系。只读背景行在前，动态物体在后。动态物体不反作用于星历。到覆盖末端返回 `coverage_end`。使用过程中不要改写已打开的文件 |
| 生命周期 | 每个 World 由一个线程拥有。不同世界使用各自的求解器与接触状态。引擎构建的 REBOUND 使用严格终点 IAS15 入口，由宿主管理信号。Rail 可通过 `WorldSpec::gravity_threads` 并行校正相互独立的动态行。对象句柄携带世界 ID 和代际，分支内重新获取。增删整批生效，改变拓扑会重建求解器并按摘要重新打开 Rail。活动或待执行输入及其参考物体不能删除 |
| 输入 | `Force` 作用于指定时段，局部时间 τ 从开始时刻算起，向量为 `vector + rate × τ`。默认单位 N，`acceleration=true` 时单位 m/s²。允许多份载荷叠加。支持惯性轴、船体轴及指定在场参考物体的 RTN、VNB。按试算时刻求方向。偏心力可相对于当前质心或固定安装基准，见[动力学约定](docs/host.md#力矩和偏心力) |
| 质量 | 可选 `mass_kg = {a,b,c}` 表示 `a + bτ + cτ²`，区间内必须保持正值且连续。每时刻只能有一个质量写入者。质量和引力质量分开，质量变化本身不额外产生加速度。可用 `MassStage` 表达质量分布、局部质心和惯量随载荷变化 |
| 修订 | `Impulse` 表示瞬时惯性系 Δv 和可选质量跳变。同一时刻先关闭旧区间，再执行跳变，再打开新区间。用 `replace_at` 或 `cancel_at` 只改写默认通道的严格未来后缀。具名输入用 `replace_channel_at` 或 `cancel_channel_at` 按句柄、来源和通道修订。切换前的输入继续有效。应用负责处理预览、授权和显式确认 |
| 推进与历史 | `step_ticks(n)` 按 20 Hz 整数时钟推进，实际积分步长由 IAS15 选择。`advance_to` 可分多个窗口，失败只回滚当前窗口，先前成功前缀保留。当前 `state()` 是右值。`sample()` 只查询最近成功窗口的轨迹，末端跳变取左值。拓扑更换或新分支会清空采样缓存 |
| 事件与分支 | `events(after, kind)` 按序号增量读取。处理完已读事件后可调用 `discard_events_through(sequence)` 释放历史。检查点只在本进程内使用，分支保存已执行状态、计划、接触集合和时钟，独立维护新事件序列。带插件时使用 `Host::checkpoint()` 和 `Host::fork()` 保留私有状态与控制时钟 |
| 接触 | 设置 `contacts=true` 与 `jolt_executable` 或环境变量 `THE_ORBIT_GAME_JOLT_EXECUTABLE`，由 JoltConsumer 的 `--flight-frames` 子进程执行扫掠。一个物体支持一个带局部偏置的球，半径为零表示无接触形状。事件为 `contact.begin`。持续重叠去重，分离后重新触发。没有自动反弹、摩擦、自动对接或任意刚体约束 |

[可选推进扩展](extensions/propulsion.hpp) 将恒比冲、分段线性推力和瞬时 Δv 编译为通用输入，检查透支，支持左右值查询与未来修订。调用者只在世界接受候选输入后采用新计划。用已提交的仿真时间读取实际余额，失败的窗口不会扣除资源。示例见 [tests/propulsion.cpp](tests/propulsion.cpp)。核心无须链接该扩展。

## 构建和验证

在 Windows 源根运行下列 PowerShell 诊断。使用现有受管 WSL 入口和已校验的 Release 安装。工程以 CMake 编译仓库自带的 REBOUND C 源码，复用原有的 Rail、引力与轨迹数值头文件，依赖 Linux、C++17、OpenSSL Crypto。整个求解过程只加载一份 REBOUND。原安装提供 Jolt 可执行程序与旧版对照。若只构建库，可将配置命令中的 `-DORBIT_RUNTIME=...` 改为 `-DORBIT_BUILD_DIAGNOSTICS=OFF` 并加 `-DORBIT_BUILD_HOST=OFF`，无需 Jolt 或前端。当前源代码仍需要仓库提供上述第三方源码和共享头文件。

```powershell
$root = $env:THE_ORBIT_GAME_INSTALL_ROOT
if (-not $root) { $root = Join-Path (Split-Path (Get-Location).Path -Parent) 'The Orbit Game Runtime' }
$selection = Get-Content -Raw -LiteralPath (Join-Path $root 'current.json') | ConvertFrom-Json
$record = Get-Content -Raw -LiteralPath (Join-Path $root $selection.installationRecord) | ConvertFrom-Json
if ($record.config -ne 'Release' -or $selection.runtimeDigest -ne $record.runtimeDigest) {
    throw 'Please select a matching Release installation'
}
$runner = @{
    Config = 'Release'
    Distro = $record.wsl.distro
    WslUser = $record.wsl.user
    CondaBase = $record.wsl.condaBase
    CondaPrefix = $record.wsl.condaPrefix
}
$id = [guid]::NewGuid().ToString('N')
$build = '/tmp/orbit-build-' + $id
$sdk = '/tmp/orbit-sdk-' + $id
$example = '/tmp/orbit-example-' + $id
$report = Join-Path $record.tempRoot ('reports\engine-' + $id)
$app = $record.wsl.payloadRoot
function Invoke-OrbitEngineDiagnostic {
    param([string[]]$Arguments)
    .\tools\wsl\run.ps1 @runner -DevArguments (@('exec', '--') + $Arguments)
    if ($LASTEXITCODE -ne 0) { throw 'Engine diagnostic failed' }
}
Invoke-OrbitEngineDiagnostic @('cmake', '-S', 'engine src', '-B', $build, '-G', 'Ninja',
    '-DCMAKE_BUILD_TYPE=Release', ('-DORBIT_RUNTIME=' + $app), ('-DCMAKE_PREFIX_PATH=' + $record.wsl.condaPrefix))
Invoke-OrbitEngineDiagnostic @('cmake', '--build', $build, '--parallel', '6')
Invoke-OrbitEngineDiagnostic @('ctest', '--test-dir', $build, '--no-tests=error', '--output-on-failure')
Invoke-OrbitEngineDiagnostic @('cmake', '--install', $build, '--prefix', $sdk)
Invoke-OrbitEngineDiagnostic @('cmake', '-S', 'engine src/examples', '-B', $example,
    '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release', ('-DCMAKE_PREFIX_PATH=' + $sdk))
Invoke-OrbitEngineDiagnostic @('cmake', '--build', $example)
Invoke-OrbitEngineDiagnostic @(($example + '/free_flight'))
Invoke-OrbitEngineDiagnostic @('python', 'engine src/benchmarks/compare.py',
    '--installation', $app, '--engine', ($build + '/orbit_replay'), '--output', $report, '--full')
```

对照工具分进程运行原版 FlightWorld 和新的 C++ 世界。旧版导出数值初态、程序、星历摘要、接触记录和检查点。新引擎只读数值输入和星历。结果放在外部 `compare.json` 和各组子目录里。默认跑两球穿越、千船同推力和千船独立推力，`--full` 增加 304 秒千船持续燃烧。比较原生世界步进，不含渲染、网络、预测和界面编码。完整燃烧用例预期没有接触事件，另用两球和 32 对同时接触验证 Jolt。该负载不代表一千个有限引力质量互相作用的性能。

以上检查独立验证本目录。原游戏仍采用[既有构建和完整测试流程](../docs/build-test.md)，未变更启动或安装选择逻辑。
