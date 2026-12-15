# Orbit Engine 0.7

C++17 太空多体引力与刚体运行库。支持有限质量全 N 体、指定星历引力、质量曲线、力矩和 Jolt 接触。可以直接链接共享库、加载原生控制器、运行无窗口科学实验或连接桌面视口。

这个源码树包含构建所需的 REBOUND、Jolt 和数值头文件。它没有游戏关卡、飞船资产、外部星历、Python 服务或下载脚本。保留三个原生示例控制器。视口、实验台、启动器及前端示例均在独立的 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer) 中。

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
```

使用 MinGW-w64 x86-64 POSIX 工具链为 Windows 构建时，在新构建目录配置 `-DCMAKE_TOOLCHAIN_FILE="$PWD/platform/mingw-x86_64.cmake"`。用对应平台的头文件、库和编译器编译客户端。Jolt、引擎和控制器均为本机二进制程序。Linux 安装使用系统 OpenSSL。生产发布前复核各依赖的许可与再分发要求。

只构建物理库可关闭 `ORBIT_BUILD_HOST`、`ORBIT_BUILD_SCIENCE`、`ORBIT_BUILD_DIAGNOSTICS` 和 `ORBIT_BUILD_JOLT`。接触功能需要匹配的 JoltConsumer。若需桌面显示，可从 OrbitViewer 目录启动 `./orbit --engine /path/to/sdk --sandbox`。

## 开发与研究

完整相互引力默认使用 REBOUND BASIC。显式选择 `direct` 可启用双精度 CPU 并行，在支持的机器上使用 AVX2。GPU 路径 `cuda` 与 `opencl` 只在显式选择时加载本机驱动。使用 `-DORBIT_BUILD_GPU=OFF` 可以在构建时移除这两条路径。它们共用原 IAS15，不改写 Rail 外场和接触判定。

- [外部 SDK 与 Mod 模板](docs/sdk.md)　[静态检查](sdk_check/README.md)　[独立 C++ 示例](examples/free_flight.cpp)
- [全 N 体实验与 CSV 输入输出](science/README.md)　[插件调度](docs/host.md)　[回归验证](docs/mod-validation.md)
- [本机 WebSocket](server/README.md)　[可选桌面端](docs/desktop.md)
- [物理 API](include/orbit/engine.hpp)　[宿主 API](include/orbit/host.hpp)　[C ABI v1](include/orbit/mod.h)

物理量以 SI 表示，时间为相对秒，位置与速度为 FP64。全 N 体所有非零引力质量均有反作用。Rail 模式中背景体沿给定星历移动，动态体的引力质量必须为零。两种模式的性能数据要单独解释。接触支持带局部偏置的单球扫掠，未提供自动反弹、摩擦或通用关节。进程内原生控制器和脚本应来自可信来源。

## 来源与许可

从 The Orbit Game 的独立引擎子项目导出。保留项目使用的 REBOUND 源码及其 IAS15 轨迹观察和独立积分入口改动，详见 [REBOUND 许可](third_party/rebound/LICENSE)。Jolt 适用其 [MIT 许可](third_party/jolt/LICENSE)。上游许可文件覆盖各自组件。此快照未为其余自研代码另行授予开源许可。
