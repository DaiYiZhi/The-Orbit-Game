# OrbitViewer

**English for mod authors** · [Build your first panel](examples/README.md) · [Breeze controller and UI](examples/breeze/README.md) · [Front-end API](examples/panels.md) · [Existing mods](examples/built-in-mods.md) · [简体中文](#运行)

Use [OrbitViewer 0.10.0](https://github.com/DaiYiZhi/OrbitViewer/releases/tag/v0.10.0) with the [OrbitEngine 1.0.2.0 SDK](https://github.com/DaiYiZhi/OrbitEngine/releases/tag/v1.0.2.0). You can add a read-only panel with two files and no native build. For new physical behavior, start with [a native controller](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-development.md) and pair it with a Viewer panel.

Orbit Engine 的官方参考客户端。这个仓库只包含桌面启动器、Godot 视口、二进制状态解码器、示例界面和测试。它通过 `orbit.sandbox.v1` 与本机物理服务通信，物理结果来自服务端。构建启动器无需引擎头文件、动态库、关卡、Python 或 Godot 编辑器。

## 运行

将 Viewer 和 [OrbitEngine](https://github.com/DaiYiZhi/OrbitEngine) 的 SDK 分别解压到两个目录。把 `--engine` 指向包含 `bin/orbit_server` 和 `mods` 的 SDK 根目录。Windows 在 PowerShell 下运行，Linux 使用相同参数的 `./orbit`。

```powershell
.\orbit.exe --engine "D:\Apps\OrbitEngine-SDK" --sandbox
.\orbit.exe --engine "D:\Apps\OrbitEngine-SDK" --empty
```

也可以设置 `ORBIT_ENGINE_ROOT`。优先级为显式路径、与启动器同目录的引擎、环境变量。桌面整合包使用同目录布局，双击即可运行。单独的 Viewer 包含 Godot，源码安装可用 `--godot` 指定外部 Godot 4.6。Linux 桌面仍需系统图形、音频和字体基础库，图形模式要求 OpenGL 3.3 或兼容环境。

- 默认运行实验台。左键旋转，右键平移，滚轮缩放，双击跟随。用 `--empty` 跳过全部 Mod，用 `--frontend workbench` 只加载实验台。
- `--backend attitude --frontend attitude --frontend workbench` 组合后端与前端。优先从 Viewer 根目录的 mods 加载显式选择的本地包，其次从引擎根目录加载。前端只在 Viewer 资源根目录下查找。只选择可信代码。
- 游戏安装到 Viewer 根目录下的 `mods/<id>` 与 `frontend/mods/<id>/frontend`。用 `--application ID` 启动。用户提供的 `profile.json` 优先于 `sandbox.json`，`--sandbox` 可直接进入实验台。
- `--connect` 从调用方提供的私有标准输入管道读取一行服务器就绪 JSON。只连接 127.0.0.1 的 /flight。调用方负责启动及回收服务器，客户端退出时不会终止外部服务。此模式只接受前端选项。就绪行含服务进程的认证密钥，不能写入脚本参数、日志或公开文件。示例见 [连接测试](tests/connection.sh)。

## 构建和测试

在独立仓库根目录使用 CMake 3.20、Ninja 和 C++17。默认只构建原生启动器，安装阶段复制客户端资源。

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build
cmake --install build --prefix "$PWD/install"
./install/orbit --engine "$ORBIT_ENGINE_ROOT" --godot "$HOME/.local/bin/godot" --headless --self-test
```

Linux 本机验证可在配置时增加 `-DORBIT_TEST_DESKTOP=ON -DORBIT_TEST_GODOT=/path/to/godot`，以 `ctest --test-dir build --output-on-failure` 验证 KIN1 格式、错误帧拒绝和天文尺度的双精度相对坐标。再指定 `-DORBIT_TEST_ENGINE=/path/to/sdk` 验证独立目录与外部服务生命周期。Windows 目标支持 MinGW-w64 交叉编译。

## 开发界面 Mod

把 [breeze 示例](examples/breeze/frontend) 复制到 `frontend/mods/breeze/frontend/`，在 SDK 中构建同名后端模板并安装到独立试验目录。使用 `--frontend workbench --backend breeze --frontend breeze`。入口脚本实现 `mount(api)` 和 `unmount()`。通过 `api.snapshot` 读取已提交状态，用 `api.mod_command` 发送命令。保存位置和速度的六列数值使用 FP64，先减参考点再转换为显示坐标。不要在界面推断权威碰撞事件。

[本机协议](https://github.com/DaiYiZhi/OrbitEngine/blob/main/server/README.md) · [游戏项目](https://github.com/DaiYiZhi/The-Orbit-Game)

## 独立打包

安装后可以用 `tools/viewer_bundle.py --viewer <安装目录> --target linux|windows --resources <资源目录> --output <外部目录>` 生成包含 Godot 的客户端包。维护端使用 Linux、Python 3.11、patchelf 和 Debian 的 Noto CJK 字体及许可。资源目录包含 Godot 4.6.1 官方 stable 压缩包、LICENSE.txt 和 COPYRIGHT.txt，打包工具会校验固定的 SHA-512。启动器在 Linux 使用系统 glibc，MinGW-w64 目标静态链接编译器运行库。分发前检查工具链许可。

源码不附带 Godot、字体或引擎。为保留已有本地草稿，Godot 的用户目录继续使用原项目名，窗口标题为 OrbitViewer。
