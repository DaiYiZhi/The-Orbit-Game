# Orbit Engine 1.0.4.0 开发工具包

[Build a mod in English](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-development.md) · [Controller API](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/controller-api.md)

从外部 C++17 工程加载一个控制器，验证持续施力、停止和存档分支。以下操作针对已经安装或解压的 SDK。模板的编译和无窗口验证只需要 CMake 3.20 以上、编译器、构建工具及 SDK 的动态库。无需原游戏源码、Python、Godot 或关卡。Linux 使用 x86-64 与兼容的 C++ 运行库，Windows 使用与 SDK 匹配的 MinGW-w64 x64 环境。模板依赖包含宿主的 SDK。

## 按区间读取已接受轨迹

从本源码构建的 1.0.4.0 SDK 增加 `World::sample_ranges(const std::vector<SampleRange>&)`，旧的 `sample(times)` 保持整表语义。每个 `SampleRange{time_s, first, count}` 在最近成功窗口中读取当前目录从零开始的连续行，结果为按请求顺序拼接的 `std::vector<Row>`。行序包含开头的 Rail 行，与 `state().ids` 一致。允许重复、重叠和乱序，空请求表返回空结果。

例如 `w.sample_ranges({{t, 2, 3}, {u, 0, 1}})` 依次返回 t 时刻的行 2、3、4 和 u 时刻的行 0。每段长度必须为正，总行数不得超过 262144。窗口外或非有限时刻、越界、超预算和无有效轨迹时拒绝整个非空请求，不改变世界。窗口末端的脉冲取左值，当前 `state()` 取右值。换目录或新建分支后重新推进并取得行号。

使用新符号的消费者需要匹配的开发包和运行库。此扩展不改变控制器 ABI、应用 API 或旧方法的签名。

## 五分钟实验

将环境变量 `ORBIT_SDK` 指向含 `include/` 和 `lib/` 的开发包根。使用新工作目录，复制模板后进行编辑。以下为外部开发者在 Linux 下使用独立安装的示例。

```sh
cp -R "$ORBIT_SDK/share/orbit_engine/sdk/template" "My breeze"
cmake -S "My breeze" -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build
ctest --test-dir build --output-on-failure
cmake --install build --prefix "$PWD/staged"
"$ORBIT_SDK/bin/orbit_mod_check" --json "$PWD/staged/mods/breeze"
```

在 Windows 的独立开发环境中，使用 MinGW-w64 工具链及 Ninja，CMake 参数与 Linux 示例一致。配置时传入已解压的 Windows SDK 前缀。直接运行外部宿主程序时，将对应 SDK 的 `bin` 加入该进程的 `PATH`。模板的 CTest 会设置测试进程的运行库路径。交叉编译时在目标系统运行程序，不能用构建机的动态库代替目标库。仓库维护者仍通过受管 WSL 入口构建并运行验收。

进入模板的 `breeze_host` 测试后，程序先检查清单和二进制摘要，再加载插件。它对 2 kg 物体沿 X 轴施加 4 N 的力，半秒后从检查点创建分支。主世界停止施力，分支继续。到第 1 秒，主世界的位置为 0.75 m，分支为 1 m。测试还检查速度和分支控制器状态。直接运行 `breeze_smoke` 时只需传入 `mods/breeze` 包目录。

SDK 的模板只生成后端。独立 OrbitEngine 源码树在 `sdk/template/frontend/` 附带可选面板，使用方式见 [Mod 指南](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/README.md)。同一示例也位于 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer/tree/main/examples/breeze)。普通 CMake 安装不会移除旧目录中已有的文件。

## 在已有 CMake 工程接入

```cmake
cmake_minimum_required(VERSION 3.20)
project(MyExperiment LANGUAGES CXX)
find_package(orbit_engine 1.0 CONFIG REQUIRED COMPONENTS engine host sdk)

orbit_add_mod(breeze MANIFEST mod.json SOURCES mod.cpp)
add_executable(my_experiment smoke.cpp)
target_link_libraries(my_experiment PRIVATE orbit::host)
add_dependencies(my_experiment breeze)
```

| 目标 | 用途 |
|---|---|
| `orbit::engine` | 嵌入 `orbit::World`，直接提供物理初值、载荷和仿真时刻。只需物理库时请求 `COMPONENTS engine` |
| `orbit::host` | 嵌入 `orbit::Host`，由宿主管理插件实例、控制周期、命令、事件和分支 |
| `orbit::mod_api` | C ABI 头文件。插件按 `orbit/mod.h` 导出函数表，无需链接物理引擎或宿主 |

`orbit_engine_VERSION`、`orbit_engine_PLATFORM` 和 `orbit_engine_TEMPLATE_DIR` 分别给出版本、平台标识和模板路径。配置文件在 `lib/cmake/orbit_engine`。版本匹配允许相同主次版本下满足要求的补丁版本。需要精确匹配时使用 `find_package(orbit_engine 1.0.4.0 EXACT CONFIG REQUIRED)`。对外 C++ 接口使用标准库容器，应使用 ABI 兼容的编译器与运行库。

## 改成自己的 mod

1. 修改模板 `mod.json` 的 `id`、`commands` 和两个平台入口，并把 `mod.cpp` 导出表中的 ID 改为同一个值。新命令使用 `<id>.<verb>` 名称，回调中的 `verb` 是点号后的局部名称。同步修改测试和可选界面中的 ID。
2. 传入 `MANIFEST` 指定后端清单，`SOURCES` 可列出多个 C++ 源文件。指定 `FRONTEND` 时传入包含 `main.gd` 和 `mod.json` 的目录。前端清单必须使用同一 ID、API 1、入口 `main.gd`，并在 `requires` 列出对应后端 ID。该目录仅放准备分发的资源。
3. CMake 检查标识、版本、声明的命令、服务与权限、更新周期和入口路径。后端 ID 用小写字母开头，只能使用小写字母、数字、下划线、短横线和点。不得以点结尾或包含连续点。ID、完整命令和依赖名长度上限均为 96 字节。控制周期使用仿真秒。
4. `orbit_mod_check --manifest-only DIR...` 可在不装载动态库时检查目录名、完整清单和依赖图。编译前可使用 CMake 已配置的 `build/mods/breeze` 作为目录。去掉 `--manifest-only` 后还检查所选平台文件并计算 SHA-256。只有实际调用 `Host::load` 才验证导出符号与实例创建。原生代码具有进程权限，必须由用户明确选择可信来源。
5. 确保 C ABI 函数捕获异常并返回错误码。传入的数组和字符串只能在本次调用内借用。使用物体 ID 和代际识别目标，每次控制只写接下来获准的仿真区间。模板的 `set` 只绑定一个物体，切换对象将替换这个控制器的旧通道，不改变其他插件。
6. 在 `save/restore` 中保留所有影响未来的可变状态，按格式升级 `state_version`。不要保存指针、线程或网络连接。控制窗口可能回滚，回调内避免不可撤销的外部副作用。`status` 须为只读操作。

## 目录与桌面体验

独立模板只生成下方的 mods 目录。将 OrbitViewer 的 `examples/breeze/frontend` 复制到模板工程并为 `orbit_add_mod` 增加 `FRONTEND frontend` 后，暂存安装同时包含以下路径。一次构建只生成当前平台的动态库。

```text
staged/
  mods/breeze/
    mod.json
    backend/linux-x86_64/libbreeze.so
    backend/windows-x86_64/breeze.dll
  frontend/mods/breeze/frontend/
    mod.json
    main.gd
```

要在桌面上试用，准备一个可写的独立 OrbitViewer 安装。把模板用 CMake 安装到这个新前缀，确认没有同名包后启动。

```sh
./orbit --engine "$ORBIT_SDK" --frontend workbench --backend breeze --frontend breeze
```

在实验台选择 `probe`，点“施加”再运行或步进。面板显示该对象所受的指定外力。接触需要单独安装 Jolt，纯显示和外力实验也可加 `--no-contacts`。没有图形环境时使用前面的无窗口测试即可。

## 验收范围

引擎本身的 `sdk_external` CTest 会从完整安装中提取开发文件到另一个含空格和 Unicode 的路径，在外部目录配置模板、编译、安装并实际运行宿主。它还覆盖错误命令前缀、重复命令、未知权限、缺失权限、非法二进制路径、ABI 版本、时钟、版本格式和自依赖。可选前端安装和错误入口拒绝由 OrbitViewer 的连接测试覆盖。交叉编译时不自动执行目标平台测试。
