# Orbit Engine 1.0.4.0

本版在 C++ World 接口增加 `sample_ranges`。在最近已接受窗口按请求顺序拼接 `SampleRange{time_s, first, count}` 对应的连续目录行，包含 Rail 行。行号从零开始，长度为正，总计不超过 262144 行。空请求表返回空，越界或无有效窗口时整批拒绝。与 `sample` 一样取末端跳变左值。

[OrbitGame](mods/orbit_game/README.md) 是随源码提供的应用模组开发示例。要直接游玩，请下载[完整桌面版](https://github.com/DaiYiZhi/The-Orbit-Game/releases/latest)。战斗扩展由[独立仓库](https://github.com/DaiYiZhi/OrbitCombat)分发。

**English for mod authors** · [Start here](README.en.md) · [Build a controller](docs/mod-development.md) · [Existing mods and commands](mods/README.en.md) · [Write an application](docs/application-mods.md)

C++17 太空多体引力与刚体运行库。支持有限质量全 N 体、指定星历引力、质量曲线、力矩和 Jolt 接触。可以直接链接共享库、加载原生控制器、运行无窗口科学实验或连接桌面视口。

仓库包含构建所需的 REBOUND、Jolt 和数值头文件，以及 [6 个 Mod 和 2 个 C++ 扩展](mods/README.md)。默认构建生成无界面引擎、宿主、SDK、三个原生控制器和科学工具。游戏和面板按需安装，桌面启动器与通用 Godot 视口由 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer) 提供。

## 从这里开始

| 目标 | 入口 |
|---|---|
| 编写自己的物理模拟 | [C++ 自由飞行示例](examples/free_flight.cpp)与 [World API](include/orbit/engine.hpp) |
| 测量变惯量飞船的转向 | [姿态与施力约定](docs/host.md#力矩和偏心力)和[解析解测试](tests/rotation.cpp) |
| 运行实验台或开发插件 | [Mod 目录与安装步骤](mods/README.md)和 [Breeze 模板](sdk/template/) |
| 试飞单舱、双舱或个人飞船 | [构建 OrbitGame](mods/README.md#构建轨道飞行)和[操作指南](docs/game.md) |
| 研究全 N 体引力 | [科学实验与性能对照](science/README.md) |

## 从源码编译

Linux x86-64 需要 CMake 3.20+、Ninja、C99/C++17 编译器、OpenSSL 开发包和系统线程库。以下命令用于独立仓库或独立源码压缩包。把构建和安装分开放置。默认编译本地 Jolt 接触程序和原生检查，整个过程无需网络、Godot、Python 或 Node。

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel 4
ctest --test-dir build --no-tests=error --output-on-failure
cmake --install build --prefix "$PWD/install"
./install/bin/orbit_nbody --periods 100 --verify
./install/bin/orbit_nbody --backend direct --threads 4 --bodies 1000 --steps 100 --sample-every 10 --verify --compare --json cpu.json
./install/bin/orbit_mod_check --json ./install/mods/sunlight
./build/orbit_mod_fleet ./install/mods ./install/bin/JoltConsumer --staged
```

使用 MinGW-w64 x86-64 POSIX 工具链为 Windows 构建时，在新构建目录配置 `-DCMAKE_TOOLCHAIN_FILE="$PWD/platform/mingw-x86_64.cmake"`。用对应平台的头文件、库和编译器编译客户端。Jolt、引擎和控制器均为本机二进制程序。Linux 安装使用系统 OpenSSL。生产发布前复核各依赖的许可与再分发要求。

只构建物理库可关闭 `ORBIT_BUILD_HOST`、`ORBIT_BUILD_SCIENCE`、`ORBIT_BUILD_DIAGNOSTICS` 和 `ORBIT_BUILD_JOLT`。接触功能需要匹配的 JoltConsumer。若需桌面显示，可从 OrbitViewer 目录启动 `./orbit --engine /path/to/sdk --sandbox`。

最后一项检查在无引力环境中运行 1,000 个物体、3,000 个控制器和 Jolt。去掉 `--staged` 可用固定惯量复测相同负载。输出是原生物理步耗时，未计入网络和渲染。

## 转动与推力

给物体配置分段质量曲线后调用 `BodySpec::enable_profile_rotation()`，即可让质心和惯量随载荷变化。固定惯量物体继续使用 `inertia_kg_m2`。下例定义 4,000 kg 干质量和 8,000 kg 初始载荷，令飞船在承受俯仰力矩时沿当前船头方向推进。质量流采用[共转近似](docs/host.md#力矩和偏心力)。

```cpp
#include <orbit/engine.hpp>

int main() {
    orbit::BodySpec ship;
    ship.id = "ferry";
    ship.inertial_mass_kg = 12000.;
    ship.mass_stages = {{12000., 4000., {0.,0.,-1.}, {0.,0.,2.},
                         {80000.,80000.,40000.,0.,0.,0.}, {2.,2.,1.}}};
    ship.enable_profile_rotation();
    orbit::World world({}, {ship});
    orbit::Torque pitch;
    pitch.body_id = ship.id;
    pitch.body_frame = true;
    pitch.vector = {20000.,0.,0.};
    pitch.duration_s = 2.;
    orbit::Force drive;
    drive.body_id = ship.id;
    drive.frame = orbit::Frame::Body;
    drive.vector = {0.,0.,-120000.};
    drive.mass_kg = orbit::Polynomial{12000.,-10.,0.};
    drive.duration_s = 2.;
    world.schedule_many({pitch, drive});
    world.advance_to(2.);
    auto state = world.state();
    return state.mass_kg[0] == 11980. && state.angular_velocity_rad_s[0][0] > 0. ? 0 : 1;
}
```

## 开发与研究

完整相互引力默认使用 REBOUND BASIC。显式选择 `direct` 可启用双精度 CPU 并行，在支持的机器上使用 AVX2。GPU 路径 `cuda` 与 `opencl` 只在显式选择时加载本机驱动。使用 `-DORBIT_BUILD_GPU=OFF` 可以在构建时移除这两条路径。它们共用原 IAS15，不改写 Rail 外场和接触判定。

- [外部 SDK 与 Mod 模板](docs/sdk.md)　[静态检查](sdk_check/README.md)　[独立 C++ 示例](examples/free_flight.cpp)
- [全 N 体实验与 CSV 输入输出](science/README.md)　[插件调度](docs/host.md)　[回归验证](docs/mod-validation.md)
- [本机 WebSocket](server/README.md)　[可选桌面端](docs/desktop.md)
- [物理 API](include/orbit/engine.hpp)　[宿主 API](include/orbit/host.hpp)　[C ABI v1](include/orbit/mod.h)

物理量以 SI 表示，时间为相对秒，位置与速度为 FP64。全 N 体所有非零引力质量均有反作用。Rail 模式中背景体沿给定星历移动，动态体的引力质量必须为零。两种模式的性能数据要单独解释。接触支持带局部偏置的单球扫掠，未提供自动反弹、摩擦或通用关节。进程内原生控制器和脚本应来自可信来源。

## 来源与许可

轨道飞行使用的[地月贴图](mods/data/resources/bodies/README.md)由 Solar System Scope 提供，适用 CC BY 4.0。仓库只附带经审查的单日示例轨迹，远航所需的外部星历请按[关卡说明](docs/game.md)准备。

从 The Orbit Game 的独立引擎子项目导出。保留项目使用的 REBOUND 源码及其 IAS15 轨迹观察和独立积分入口改动，详见 [REBOUND 许可](third_party/rebound/LICENSE)。Jolt 适用其 [MIT 许可](third_party/jolt/LICENSE)。上游许可文件覆盖各自组件。此快照未为其余自研代码另行授予开源许可。
