# The Orbit Game 1.0.5.0 · 原生桌面与 Godot 前端

完整桌面包随附 OrbitGame 1.0.5.0 和 [OrbitCombat 2.1.0](https://github.com/DaiYiZhi/OrbitCombat)，使用 OrbitEngine 1.0.4.0 和 OrbitViewer 0.10.0。制作完整游戏时校验战斗包的前后端版本、原生库、面板和船型资源。独立基础模组仍可用 `orbit_game_package` 构建。

## 直接运行

把对应系统的桌面包完整解压。Windows x86-64 双击 `orbit.exe`，Linux x86-64 在解压目录运行 `./orbit`。便携包包含 Godot 4.6.1、中文字体、原生服务、REBOUND、Jolt 接触程序和动态插件。Windows 不需要 WSL，普通用户不需要安装 Python、Node、编译器或编辑器。需要带 OpenGL 3.3 或兼容图形驱动的桌面，Linux 还需要系统 glibc、图形与音频基础库。此版本未签名，请核对发布页校验值。

启动器从自己的实际位置找文件。它用私有管道读取后端启动信息，只把回环端口、认证密钥与已选择的前端 ID 传给本次创建的 Godot 进程。退出窗口会回收同一批子进程。默认使用系统分配的端口，独立于原游戏的 Operator。不要把服务的就绪行复制到外部日志。

| 选项 | 行为 |
|---|---|
| 不加参数 | 整合包按 [profile.json](../profile.json) 加载[轨道飞行](game.md)、光压和姿态。应用的任一端缺席时打开空世界。独立 Viewer 没有游戏清单时使用实验台配置 |
| `--engine ROOT` | 指定引擎根目录，包含 `bin/orbit_server`。未指定时优先同目录引擎，再用 `ORBIT_ENGINE_ROOT` |
| `--connect` | 读取父程序通过私有标准输入传递的本机就绪行，只启动客户端，退出时保留外部服务。示例见 [连接测试](../viewer/tests/connection.sh) |
| `--sandbox` | 读取 [sandbox.json](../viewer/sandbox.json)，打开三体实验台与三个控制面板 |
| `--application orbit_game` | 只加载飞行应用及配套前端，也可显式追加控制器与面板 |
| 普通飞行内按 `5` | 已安装[轨道战斗扩展](../mods/orbit_combat/README.md)时，打开当前关卡的战斗指挥面板，使用原星图、编队、预报和时钟。无需额外启动参数。需要 Jolt，组合构建用 `ORBIT_BUILD_COMBAT` 控制安装 |
| `--empty` | 跳过默认清单，仅挂载视口、相机、输入和连接。空目录的第一帧也是有效帧 |
| `--frontend workbench` | 只加载实验台，自动创建三体演示。明确传包列表时不再追加默认清单 |
| `--backend attitude --frontend attitude --frontend workbench` | 只加载实验台与姿态控制。两种选项都可以重复，依赖后端的面板需同时选中后端 |
| `--no-contacts` | 不启动 Jolt 接触程序 |
| `--godot ABSOLUTE_PATH` | 覆盖内置 Godot 程序，开发安装可用 |
| `--headless --self-test` | 在一次性会话中完成自检并退出。显式的测试模式会模拟预览与确认，不会操作正在运行的其他会话 |
| `--self-test --screenshot ABSOLUTE_PATH` | 图形模式验证通过后保存窗口截屏。没有图形设备的环境使用 headless |

### 实验台操作

- 用 `--sandbox` 开启一个暂停世界。演示中心体使用示例参数。参考线是当前二体轨道估计，不能代替正式预测。
- 左键拖动旋转，右键或中键拖动平移，滚轮缩放，单击选择，双击跟随。用“全景”回到所有物体都可见的范围。右侧面板可滚动。
- 选择 `probe`。展开“变质量推进”，检查方向、推力、比冲、干质量与时长，先预算预览，再确定是否点火。运行或步进才会执行。预览后更换对象、修改数值或推进时钟均需重新预览。
- “面板”只切换前端插件的挂载。卸下某个面板不撤销已经提交的物理输入。要撤销时先用对应控制面板的停止/解除按钮。受控物体尚有活动输入时删除会被拒绝。
- 可用“＋ 物体”创建指定初态的物体，移除需确认。全部删掉后仍可推进时间，也可用“载入三体示例”重建演示。断连时世界释放，无自动回放或存档。

## 目录与插件

源码中一份 mod 可以同时拥有 `mods/<id>/mod.json`、`mod.cpp` 与 `frontend/`。安装后后端使用 `mods/<id>/backend/<platform>/`，前端使用 Godot 资源根内的 `frontend/mods/<id>/frontend/`。对 GUI 和服务端分别选择目录。前端插件为可信 GDScript，后端插件为可信原生动态库。两种都没有安全沙箱。不要运行未经核验的插件。

前端清单与入口示例见 [光压面板](../viewer/frontend/mods/sunlight/frontend/main.gd) 及[其清单](../viewer/frontend/mods/sunlight/frontend/mod.json)。清单 `id` 必须等于包名，`api` 为 1，`entry` 为 `main.gd`，`requires` 列出所需后端模块 ID。独立的实验台使用空依赖。宿主加载已选模块后调用 `mount(api)`，卸载时调用 `unmount()`。所有附加面板、视图图层与计时器应由该模块清理。

| 前端接口 | 内容 |
|---|---|
| `api.has_app(id)`、`api.set_panels_visible(enabled)` | 判断配套后端是否存在，切换侧栏和视口边距 |
| `api.viewport_3d.bind_model(kind,path)`、`bind_surface(id,material,color,source_id)` | 在前端包内绑定自包含 GLB，按目录的 `tags.model` 选择。天体材质可按指定光源更新光照。卸载时用空路径或空材质解除 |
| `api.panels`、`api.viewport_3d` | 右侧面板容器及基础视口。视口提供 `focus`、`fit_all`、`pick`、`screen_position`、`set_paths` |
| `api.body(id)`、`api.rows`、`api.header` | 最新已接收状态。按当前目录的 `idx` 取 FP64 位置速度行，不能把索引当作长期身份。保持数据只读 |
| `api.select(id)`、`api.status(mod_id)` | 选中对象及其后端状态订阅。订阅只读首选对象的已声明状态命令 |
| `api.send(command, fields)`、`api.mod_command(mod_id, verb, target_id, args)` | 请求排队并返回请求号。按 `reply` 跟踪成功或失败，不能把入队当作执行成功 |
| `snapshot`、`catalog_changed`、`selection_changed`、`timing_changed`、`step_failed`、`event_received` | 表现层刷新和物理事件。时钟由 C++ 后端控制。实时推进错误时暂停并保留已提交前缀 |
| `api.frontend_ids()`、`api.enable_frontend(id)`、`api.disable_frontend(id)` | 查询和切换本次启动已选的界面包，无法借此加载任意本机路径 |

[连接层](../viewer/frontend/host.gd) 驱动 [KIN1 解码](../viewer/frontend/kinematics.gd)，按会话、目录和帧序验证数据。先确认合法帧，再处理下一条依赖状态的请求。视口把 FP64 的参考位置相减后才转成显示用 Vector3，在接收到的状态之间使用 Hermite 和四元数插值。最多绘制 192 个实体球体网格，远处小物体或超出预算的物体以点标示。服务器的命令回执与订阅上限见[协议](../server/README.md)，本版本不支持长时间多人在线会话。

## 构建与复验

仍使用 [README 的 Windows 根目录和受管 WSL 参数](../README.md)。无需把源码拷入 WSL 或编辑 shadow。使用两个不同的外部目录作为构建和安装目录。不要对已有正式安装执行 `cmake --install`。Windows 构建需要 MinGW-w64 x86_64 POSIX 编译器及 binutils，可执行文件所在目录应在受管命令的 PATH 上。贡献者可按下面的方式在已经配置工具链的 WSL 环境中编译。

```powershell
$win = $build + '-win'
$winSdk = $sdk + '-win'
Invoke-OrbitEngineDiagnostic @('cmake','-S','engine src','-B',$win,'-G','Ninja',
    '-DCMAKE_BUILD_TYPE=Release','-DCMAKE_TOOLCHAIN_FILE=platform/mingw-x86_64.cmake')
Invoke-OrbitEngineDiagnostic @('cmake','--build',$win,'--parallel','6')
Invoke-OrbitEngineDiagnostic @('cmake','--install',$win,'--prefix',$winSdk)
```

Windows 端使用 [MinGW 工具链](../platform/mingw-x86_64.cmake)、系统 BCrypt、原生文件映射、Winsock 与带超时的子进程管道。只在构建目录中处理 vendored REBOUND 对 MinGW 所需的大小写与兼容声明。Windows 与 Linux 都使用内存中的 IAS15 续算状态恢复检查点和回滚窗口。Linux 使用 OpenSSL、mmap 和本地套接字。两端共用已有的 Jolt 二进制查询格式。Windows 默认从本仓库构建 Jolt，Linux 可以指定已验证的 Jolt 或加 `-DORBIT_BUILD_JOLT=ON`。

- 开发 SDK 可通过 `-DORBIT_GODOT_EXECUTABLE=...` 安装指定平台的 Godot 到 bin。用 `-DORBIT_BUILD_GAME=OFF` 排除官方飞行应用和资源，默认打开实验台。再关闭 `ORBIT_BUILD_VIEWER` 可完全去掉桌面入口。只要数值核心时关闭 `ORBIT_BUILD_HOST`、`ORBIT_BUILD_DIAGNOSTICS` 和 `ORBIT_BUILD_JOLT`。
- Linux 的 `ctest` 包含 [desktop 测试](../tests/desktop.cmake)，要有受管 Linux Godot 4.6。自动覆盖缺包、零包、三个面板分别加载、仅后端、实验台、完整组合、1 AU 附近间距 2 m 的投影拾取、真实命令和界面重载。
- Windows 的 [test_platform.exe](../tests/platform.cpp) 需与已安装 DLL 位于同一目录，传入 mods 路径和 JoltConsumer.exe 路径。使用一次性测试安装。在 Wine 下先验证二体解析解、Unicode 路径 Rail、插件、回滚与 Jolt，再运行包内 `orbit.exe --headless --self-test`。Wine 不能代替真实 Windows 的驱动、桌面窗口和权限环境。
- [本地便携打包工具](../tools/desktop_bundle.py) 接受 `--sdk`、`--target linux|windows`、`--resources`、`--toolroot`、`--output`。默认校验完整游戏，包括后端、前端、两个静态扩展、清单中的关卡与船型资源。明确打包无游戏桌面时才传 `--viewer-only`。resources 放 Godot 官方 4.6.1 stable 对应 ZIP 及 LICENSE.txt、COPYRIGHT.txt。脚本校验 ZIP 的固定 SHA-512。toolroot 指向 Linux 编译环境前缀或 MinGW 的 usr 根。要求 Debian 的 Noto CJK 字体和许可证、patchelf 以及 Python 3.11。它使用独立临时副本，不改构建或现有安装。新目录解压复验后再交给本地用户。该工具不生成根项目的源码发行版，也不对外发布。
- 继续执行[三种后端 mod 验证流程](mod-validation.md)和原项目的完整根验收。便携包与原游戏使用独立的进程和状态，不需要终止原有 Operator。
