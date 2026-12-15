# The Orbit Game 日常开发与运行指南

本文是 The Orbit Game 协作者进行日常诊断、构建、测试、启动、停止和源码发布的唯一操作入口。所有公共命令都从 Windows 源码根目录执行，并统一通过：

```powershell
.\the-orbit-game.ps1 <command>
```

本文假定机器环境已经安装完成。首次配置 Windows、WSL2、WSL Conda 环境和前端依赖 时，只使用 [Windows + WSL2 手工安装](docs/windows-wsl-install.md)；项目不提供顶层 `setup` 或 `install` 命令。

### 旧版升级

- 旧脚本已移除。请将快捷方式和自动化脚本改为调用 `.\the-orbit-game.ps1`，原有参数不变。准备好依赖后运行 `.\the-orbit-game.ps1 build -Config Release`。
- 升级会优先使用同级的 `The Orbit Game Runtime`。如果该目录不存在，且同级的 `cde2_runtime` 有 `current.json` 或 `data`，则继续使用旧目录。自定义安装位置仍由参数或环境变量指定。
- 首次切换到下表的新 WSL 工作区，先按[安装指南](docs/windows-wsl-install.md)安装前端依赖。首次构建会核对旧工作区的来源，只为同一 checkout 导入一次旧版 Operator 配置。可用 `.\the-orbit-game.ps1 version` 查看实际安装和数据路径。
- 现在使用 `THE_ORBIT_GAME_*`、`the-orbit-game-wsl` 和 Python 包 `the_orbit_game`。旧机动计划、关卡和 Rail 可直接读取。外部脚本、原生调用者和实况客户端需要同步升级，详见[标识迁移说明](docs/identity-migration.md)。

## 1. 先确认执行边界

The Orbit Game 将源码、上游原始数据、可重建缓存、构建状态、可运行安装和用户持久数据分开管理。不要在这些边界之间手工复制文件。

| 类别 | 默认位置 | 规则 |
|---|---|---|
| Windows 源码 | 当前 Git checkout | 唯一可编辑源码和 Git 权威；支持本地盘符、空格和 Unicode 路径 |
| Windows 可运行安装 | 相对源码根目录的 `..\The Orbit Game Runtime` | `build` 发布不可变、按摘要寻址的运行版本；可用 `-InstallRoot` 覆盖 |
| 上游星历原始数据 | `<SourceRoot>\third_party\ephemeris\kernels` | 只允许 manifest 校验通过的本机只读 BSP/TLS 等；ignored，不进入 Git、build payload 或源码包；高级场景可用 `-EphemerisRoot` 选择同结构的本地根 |
| 星历逻辑缓存 | `temp/ephemeris/{downloads,outputs,rails,tests}` | `.part`、生成的 JSON snapshot、REBOUND input、候选 Rail 和测试数据；可删除并重建；源码维护工具物理写入 `<SourceRoot>\temp\ephemeris`，installed runtime 默认写入 `<InstallRoot>\temp\ephemeris`；可用 `-TempRoot` 改变 installed cache 根 |
| 正式采用的 Rail 本体 | `data/rails/` | streamer/Jolt 的长期 Rail 输入；installed runtime 默认物理位置为 `<InstallRoot>\data\rails`，只能由显式“采用生成 Rail”动作或用户明确导入，不能由转换动作直接覆盖 |
| 用户持久数据 | `<InstallRoot>\data` | 用户主动保存的输入、项目数据、正式采用的 Rail 和研究结果；可用 `-DataRoot` 覆盖，不用于转换过程自动生成的候选缓存 |
| Windows 构建与启动记录 | `%LOCALAPPDATA%\The Orbit Game` | 内容寻址构建记录、launcher 和运行日志 |
| WSL checkout state | `${XDG_STATE_HOME:-$HOME/.local/state}/the-orbit-game/<source-path-hash>` | Linux 原生文件系统中的同步 workspace、缓存、测试状态和 Operator 配置 |
| WSL 可运行 payload | `${XDG_DATA_HOME:-$HOME/.local/share}/the-orbit-game/installations/...` | `build` 生成的不可变 Linux runtime；不要直接编辑 |

必须遵守：

- 只在 Windows checkout 中编辑文件并使用 Git for Windows。
- 不要编辑 WSL 同步 workspace，也不要对它运行 Linux Git。
- `-StateRoot` 必须是 WSL 原生路径，例如 `/home/alice/.local/state/the-orbit-game`，不能是 `/mnt/c/...`。
- 上游 kernel 只能由 ephemeris 受控下载/校验流程写入 `third_party/ephemeris/kernels/`，并须与 tracked manifest 匹配；不得手工改名、覆盖或提交。
- `.part`、生成的 snapshot、REBOUND 派生输入、候选 Rail 和测试数据只能写入对应的 `temp/ephemeris/` cache；正式采用候选 Rail 时使用 Operator 的显式采用动作，由它校验后原子提升到 `data/rails/`，不要手工覆盖持久 Rail。
- 构建产物、日志、token 和 release 文件不得写回 tracked source；raw kernel 与 cache 虽位于约定目录，也始终 ignored。
- `static/` 不再属于源码或 release 合同；`build` 不读取、创建或更新 tracked `static/`。

星历“转换”和“采用”是两个独立动作：`ephemeris.convert` 只在
`temp/ephemeris/{outputs,rails}` 生成可重建候选；显式“采用生成 Rail”会先验证
完整候选，再在 DataRoot 内暂存并原子替换 `data/rails/` 中的正式 Rail，成功后
才让 streamer/Jolt 指向它。采用失败时，原有正式 Rail 和组件配置都保持不变。

## 2. 首次验收与最短启动路径

在 Windows PowerShell 中进入实际源码根目录：

```powershell
.\the-orbit-game.ps1 version
.\the-orbit-game.ps1 doctor
```

这些命令从实际源码根目录执行，不要求固定盘符或目录名。`version` 应显示当前 Git commit、tag/untagged、clean/dirty 状态以及当前已安装 runtime；解压后的无 Git 源码包则显示内置 release 身份和 pristine/modified 状态。

`doctor` 无需预先激活 Conda 环境。它检查 Windows、Git、WSL 发行版与用户、WSL Conda、项目依赖、当前构建、端口和关键路径；检查失败时先执行其给出的修复建议。机器依赖尚未安装时，回到[手工安装文档](docs/windows-wsl-install.md)，不要寻找或编写顶层安装脚本。

环境验收通过后，完整构建、测试并启动：

```powershell
.\the-orbit-game.ps1 build
.\the-orbit-game.ps1 test
.\the-orbit-game.ps1 start
```

成功启动后会看到类似输出：

```text
[start] Operator: http://127.0.0.1:8787/#token=...
```

浏览器默认打开 8787 启动页。Operator 地址中的 fragment 是本地会话凭据，应使用启动器实际输出的完整地址，不要对外分享。

## 3. 日常开发流程

### 编辑循环

修改源码后先构建，再执行快速测试：

```powershell
.\the-orbit-game.ps1 build
.\the-orbit-game.ps1 test -Quick
```

`build` 只做构建，不隐式运行测试。它在一次 WSL 进入和一次源码同步中完成 Python 编译检查、Vue/TypeScript 检查与 production build、对应配置的 JoltConsumer 构建、不可变 runtime payload 发布、当前运行输入对应的 Windows launcher 安装，以及跨 Windows/WSL 的构建清单写入。正常完成后 Git 工作树不应因构建而变化。

`test -Quick` 用于短反馈循环，覆盖 Python、协议和类型等快速检查，但不替代完整门禁。

### 合并前门禁

准备合并、交付或打 tag 前执行：

```powershell
.\the-orbit-game.ps1 build -Config Release
.\the-orbit-game.ps1 test -Config Release
```

完整 `test` 必须实际运行 Python、前端/Playwright、真实 Jolt TCP e2e，以及 原生机动数值、燃料、运行中修改、预览进程隔离和重复执行验收。Jolt、机动测试或 Playwright 缺失、版本/摘要不匹配，或强制测试被跳过，均为失败。

`test` 不会隐式重建。运行输入、依赖锁、构建工具、toolchain 或配置发生变化后，旧 runnable manifest 会被拒绝；仅修改文档或测试会更新 source provenance，但不会无意义地使相同 runtime payload 失效。需要刷新可运行安装时，唯一常规修复方式是使用相同 `-Config` 和 `-InstallRoot` 重新运行 `build`。

构建后提交相同源码、增加 Git tag 或仅改变 clean/dirty 状态，不会使运行输入
过期。构建时的提交记录会保留用于追溯，启动资格由实际运行输入决定。

### 扩展轨道验证

完成[验证依赖安装](docs/windows-wsl-install.md#数值验证专用依赖)并构建后，可在
完整 gate 后追加标准或夜间验证；两者沿用一次初始同步和当前不可变安装：

```powershell
.\the-orbit-game.ps1 test -Config Release -OrbitalValidation Standard
.\the-orbit-game.ps1 test -Config Release -OrbitalValidation Nightly -ValidationBudgetMinutes 360
```

Standard 默认追加预算 30 分钟；Nightly 默认 6 小时，包含配置为 2 小时的连续
压力场景。预算从扩展验证开始计算，不包含前面的完整 gate。预算不足、缺参考或
缺真实 Rail/kernel 会保存未完成证据并返回非零；不表示完整 gate 自身失败。
HTML/JSON 与原始记录默认位于 `<TempRoot>/reports/orbital-validation-*`。
具体场景、精度状态和测量边界见[轨道验证程序](docs/orbital-validation.md)。

### 打开启动页

```powershell
.\the-orbit-game.ps1 start
```

`start` 验证已安装版本，启动 WSL Operator，检查启动页与实例身份。重复启动时只读附着到同一版本，不改变已有仿真。所有端口只绑定 `127.0.0.1`。

- **本机飞行**　点击「启动 Godot」。在菜单中选择关卡后才创建本局。
- **共享实况**　按需启动数据服务和所选生产者。实况端口只提供 WebSocket 和健康检查。停止实况保留 Godot 窗口和独立任务。
- **物理演示**　先停止共享实况，展开「共享实况 → Jolt 联动物理演示」，点击「启动物理演示」。网关和 Jolt 同时接收 REBOUND 数据。等待首帧物理更新就绪后，在 Godot 主菜单选择「连接实况」。

下表列出启动页和物理演示端口，共享实况可在高级设置中改端口。

| 端口 | 用途 |
|---|---|
| `7777` | 实况网关的 JSONL 接收端口 |
| `7778` | REBOUND 运行时控制 |
| `7780` | JoltConsumer binary listener |
| `8787` | Operator 启动页，默认唯一监听端口 |
| `8788` | 按需提供 `/ws` 实况和 `/health` 健康检查，无网页 |

不自动打开浏览器时使用：

```powershell
.\the-orbit-game.ps1 start -NoBrowser
```

`start` 保持在前台，以便在该终端按 `Ctrl+C` 逆序清理本次拥有的组件。若检测到已经 ready 的同一安装并以只读方式附着，命令仍保持前台，但 `Ctrl+C` 只解除本次附着，不会夺取或停止原 run。关闭浏览器标签页不会停止运行时。也可以在另一个 PowerShell 中执行：

```powershell
.\the-orbit-game.ps1 stop
```

`stop` 是幂等操作，只停止 ownership 记录能够证明属于当前安装的进程；它不会强杀占用相同端口的未知进程。启动过程中任一步失败时，本次新建的组件会自动逆序回滚。

> 在 Operator 的 Jolt 日志中查看权威接触事件。事件里的 `body_id` 对应 实况中的天体 ID，时间为接触采样的仿真秒数。调整实况显示帧率 或关闭浏览器都不会改变物理采样间隔。

### 选择飞行界面

| 需要的功能 | 入口与限制 |
|---|---|
| 本机轨道飞行、预测、步进、交会与对接 | 从启动页打开 Godot，选择本机自由模拟关卡。本局有独立的仿真、燃料账本和 Jolt 接触审核。 |
| 想省油或早点到达 | 暂停后打开「快捷机动」，选择同一主星下的两艘船并点「一键交会」。查看绿色菱形的[航线建议](docs/native-maneuvers.md#内置航线建议)，接管后完整预览，核对余油再确认。 |
| 本机多节点计划、持续推力、保存和载入、修订和中止 | 接管后点「手动机动」。载入只更新草稿，确认修订后按指定的未来边界替换剩余机动。 |
| 创建飞船和修改外观 | 从 Godot 连接实况。具备单位元数据的流支持圆轨道、相对位置和速度、轨道根数等创建方式。修改外观须由生产者确认。 |
| 月轨近距教学 | 从 Godot 菜单选择练习，使用独立教学模型。 |
| 回放或接入独立数据源 | 在「组件」中选择网关来源并启动实况网关，再从 Godot 菜单连接。JSONL 回放没有机动执行端。 |

### 试用原生机动

在 Operator 的组件配置中，将 REBOUND input 设为
`examples/inputs/maneuver_earth_orbit.json`，选择 IAS15、输入单位 auto，
保存后启动「共享实况」，再从 Godot 主菜单连接。物理演示固定使用无量纲 many-body 输入。
选中飞船并暂停，在机动编辑器中添加节点。可参考 `examples/maneuvers/earth_transfer.json` 设置参数，预览后确认执行。
运行中也可以预约未来时刻，并预览、确认剩余计划的修改。
保存的方案位于 `<DataRoot>/maneuvers/`，重启或装载只恢复草稿。
完整操作和 KSP 可视化节点扩展合同见[原生机动](docs/native-maneuvers.md)。

### 试玩 Godot 轨道模拟器

**从 CAD 或 GLB 导入**　在「飞船设计器」点「导入模型」，选择包含所有零件的 STEP 或静态 GLB。用「保存工程」保留可编辑装配与原文件，用「导出船型 ZIP」生成游戏所需目录。从工作区底部下载离线完整版可脱机导入 STEP。详见 [CAD 与 GLB 导入指南](tools/cad/README.md)。

**设计自己的飞船**　直接用浏览器打开[独立飞船设计器](src/frontend/public/assets/shipyard/index.html)，也可在启动页点击「飞船设计器」。用「飞船性能」编辑空船、分舱、推进和姿控，计算器可按目标 Δv 反算推进剂。「血量与激光」可设置[逐部件血量、损伤阈值和逐炮塔激光](resources/ships/README.md#在设计器里编辑血量与激光)。点「动画」查看装配接头。点「保存 JSON」留存参数化设计，点「导出船型」将完整型号文件夹放入 `<DataRoot>/ships/`。在「渡舟 · 船型试飞」为 SC-01 选择个人型号。详见[装配与导出](resources/ships/README.md#独立飞船设计器)。

**实时换模**　把 [ferry](resources/ships/ferry/) 整个目录复制到 `<DataRoot>/ships/ferry/`，选择「渡舟 · 船型试飞」和「个人 · ferry」。飞行中可直接覆盖同目录的 `model.glb` 或修改 `ship.json` 的 `visual`。暂停时也会自动刷新，F5 可手动复查。硬件参数在重新部署时生效。参见[船型目录](resources/ships/README.md)与[天体外观及贴图许可](resources/bodies/README.md)。

**自定义主菜单**　点击主菜单右上的「自定义」或按 **F6**。左侧可改品牌、默认场景、列表位置、配色、磨砂和动效。点「填入示例」试用另一套布局，点「展开配置」编辑完整 JSON。点「预览」后按 F6 继续修改，点「保存并应用」写入 `<DataRoot>/ui/menu.json`。外部修改后在主菜单按 **F5** 重新载入。按 F6 仍可恢复内置菜单，即使隐藏了自定义按钮。详见[菜单配置与可视化排版](docs/godot-menu.md)。

在 Windows 源根构建 Release 后运行 `.\the-orbit-game.ps1 start`，在启动页点「启动 Godot」。需要下节的 WSLg、中文字体和 Godot 4.6。菜单中用方向键选择，Enter 进入。Esc 可撤销拖动、关闭面板或退出回看。全部收起后，再按 Esc 打开局内菜单。可重开或返回，关闭窗口仅回收这个窗口拥有的资源。

**一张主图，按需开关图层。** 从太阳系到船体都可连续缩放。点击顶栏的「天球 2」「对接 3」「交战 4」或按对应数字键，可同时打开多个图层，按 **1** 一起收起。打开工具时主图保持当前取景，机动草稿继续保留。月轨教学提供天球和对接。

**界面缩放**　窗口大小变化时，文字、图标和控件一起缩放。宽屏可并排显示工具和机动编辑器，较窄时两者在右栏上下排列，各自滚动。可在「设置 → 界面缩放」选择自动或 80% 至 150% 的档位，小窗口会限制放大比例，以保留操作空间。

**飞行面板**　默认透过磨砂面板可看到当前星图的轨道、飞船和选中标记。拖动主图，标记会随轨道一起移过面板边缘。面板内的点击只操作界面。打开「设置 → 减少透明效果」可切换到实色面板，关闭窗口后恢复默认。

**太阳系 · 自由模拟**随安装包含[一天的短时星历和初始部署](examples/levels/README.md)，不依赖个人 Rail 或原始内核。开局暂停，地球为焦点和参考系，100 艘船均未接管。空格切换暂停和运行。

**深空远航 · 自动借力规划**　开局暂停，打开「快捷机动」，保持「自动选站」勾选。只需选目的地与到达高度，设置在途天数范围、借力次数和燃料限制。点「比较候选」查看不同途经顺序，或直接点「自动规划并拟合」。点击候选可转入手动编排。首次开局会从本机已校验的 DE440、NAIF0012、JUP365、SAT441 和 PLU060 生成约 273 MiB 的专用星历，覆盖 7,300 天。

- 试用时可以选火星飞掠、高度 500 km、在途 150–1,200 天、至少 2 次、最多 3 次借力。将最少次数改为 0 可以同时考虑直达。「候选天体」能排除不想经过的中途站。
- **木星巡游 · 伽利略卫星**　也可从木星轨道直接开局。选择木卫二、高度 100 km、在途 0.5–25 天，借力次数上下限均为 3，尝试搜索四站巡游。可重复接近同一颗卫星。此场景使用 DE440、NAIF0012 和 JUP365，覆盖 120 天。
- 求解完成后核对点火节点，点「完整预览」。检查所有相遇、能量、偏转和燃料，确认后才执行。长途飞行建议用「步进至下一站」或「步进至末站」。任意时刻暂停、改变积分停步或手动修改方向可能累积偏差。已点火且仍在滑行的计划可以「重算剩余航段」，重新预览并确认后替换。详见[自动借力和巡游](docs/native-maneuvers.md#自动借力和巡游)。

**远航 · 地月与行星转移**　开局位于地球 420 km 停泊轨道，自动接管 SC-01。首次进入需要[已校验的 DE440 和闰秒内核](docs/windows-wsl-install.md#7-可选准备-spice-原始星历内核)，会生成 730 天米制星历缓存，约 241 MiB。普通关卡和已采用的 Rail 不变。可从「快捷机动 → 多站借力」进入同一套规划器。

1. 暂停后点「快捷机动」。选月球，保留 100 km 高度、4 天在途和圆轨比能，点「求解当前出发」。如需指定椭圆轨道，取消「圆轨比能」，填入比能、黄道倾角和飞行路径角。
2. 跨行星先「扫描出发窗口」，横轴是等待天数，纵轴是在途天数。点选格点或使用「省油」「早到」，点「步进到出发日」并核对推进。抵达出发窗口后重新打开「快捷机动」求解。可从开局先推进 165 天，试用火星 300 km、飞行 310 天和 60% 途中修正。
3. 逐段核对点火与耗油，点「完整预览」。检查实际到达轨道与约束偏差，通过后再「核对并确认」。在途滑行时可暂停，重新打开快捷机动，用「途中重算」预览剩余计划。确认修改后从 30 仿真秒后的边界生效。详见[远航说明](docs/native-maneuvers.md#远航地月与行星转移)。

要在外行星附近开局，选 **木星 · 交会对接** 或 **海王星 · 交会对接**。这两项把同一组 100 艘船部署到对应的行星系统质心附近，使用近似半径，样例不含木星或海王星的卫星。选 SC-01 接管，选 SC-02 比较，按 3 后点「双船取景」。仅更改地图参考系不会重新部署飞船。运行时船模使用短缓冲平滑显示，暂停即可查看最新物理帧。

双船近距读数、轨迹预览和实际接触检查共用 A1 双船的相对位置与速度。长距离飞行时程序会自动平移物理原点，无需切换地图参考。切换后历史轨迹从新帧开始，未确认的预览需要重算，已确认的机动继续执行。随附星历覆盖 24 小时，详见[坐标与精度](examples/levels/README.md#坐标与精度)。

1. **查看与接管**　Tab 打开列表，按编号搜索 SC-37。单击查看，双击或 F 聚焦，R 切换显示参考，T 选比较对象。右键松开也能使用这些操作。接管需要明确点击。地图左拖旋转，右拖或中键平移，滚轮缩放，Shift 加速，H 看全景，退格键返回上一视角。缩放不会自动进入近距工具。
2. **同刻预览**　按住 **Shift** 在轨迹上移动鼠标，松开可撤掉临时预览并恢复原来的固定时刻。保持 Shift 单击或拖动轨迹可固定时间，也可直接点时间轴。左右键微调，点「返回当前」退出。普通悬停、单击和双击用于查看、选择和聚焦对象。
3. **规划机动**　点「快捷机动」，依次搜索本船 SC-37 和目标 SC-64。选「一键交会」即可查看估算。点「接管本船」，等重新计算后选「最低 Δv」或一个有效格点，点「完整预览候选」。红色斜线表示近心点过低，悬停可看高度。若没有可选格点，展开「时间与预算」调整出发和到达时间。核对预览最低高度、误差和燃料后再确认。快捷机动只列出同主星目标。详见[原生机动说明](docs/native-maneuvers.md#godot-本机场景的选窗和机动)。
4. **天球定向**　按 **2** 在主图上叠加透明天球，保留外部视角、焦点和缩放。再按 **2** 关闭天球。天球开启时按 **G** 可单独开关经纬网。接管本船后，在主图空白处单击可自由指定舰首方向。普通单击对象仍会选中它，轨迹预览和机动手柄照常操作。左拖旋转主图，滚轮连续缩放。
   - **吸附并对准一次**　按住 **Alt**，把鼠标移到其他飞船或天体中心、坐标轴正负六个方向或兼容接口的配平标记附近。看到吸附提示后单击左键，舰首会转向点击时的方向。
   - **持续对准**　按住 **Shift+Alt**，吸附后单击左键。松键或收起天球后，舰首仍会随目标转向，速度受本船姿控能力限制。天球左上角显示跟随目标。再次用 **Shift+Alt** 单击可换目标，用 **Alt** 单击吸附点或直接单击空白处可结束跟随并重新定向。虚拟拉格朗日点仅支持单次定向。
   - **调整滚转**　按住目标指示器周围的橙色圆环，绕圆心拖动。白色短线表示当前舰背，橙色圆点表示目标舰背。拖动中按住 **Shift** 可微调，松开左键确认，右键或 **Esc** 取消。目标在画面外时可拖动边缘的圆环。滚转保留舰首目标和持续跟随。持续对准接口时，重新 **Shift+Alt** 单击配平标记可清除手动滚转偏移。
   - **取消与回看**　松开 **Alt** 即取消吸附预览。单独按键、悬停和拖动地图都不会发出定向指令。暂停中只更新目标姿态，继续后才转动。固定预览时刻、回看事件或步进回放时，天球仅供观察。共享实况也只支持观察天球。
   - **数据与终端**　F2 查看同帧状态、复制 JSON 或输入方向，F3 打开终端。外部接入默认关闭，启用后在另一个 WSL 终端使用窗口提供的命令。详见[权限与 JSONL 示例](docs/godot-flight/cli.md)。
5. **交战视角**　按 **4** 在当前主图上打开。无需选船、接管或设置比较对象。开关图层保留当前焦点、缩放和参考系。**F** 只聚焦，**R** 或「设为参考系」只改显示原点，**T** 只指定比较对象。需要居中时点「参考系取景」，只有点「还原视角」才回到先前取景。可通过「恢复惯性系」清除显示原点。详见[交战视角的操作与数据范围](docs/godot-orbital-play-ui.md)。
   - **看离面高度**　点「垂线」切换主要航迹到当前基准面的投影线。虚线连接垂足，侧看或斜看更容易判断高度。调整基准面时，垂线随之更新。
   - **看何时穿面**　选中 SC-64 按 R，点「切至随轨轴」，再选「面外」，把「基准面」设为 +100 m。格面沿 SC-64 的轨道法向 N 上移 100 m，飞船和轨迹留在原位。固定轴下沿 Z 移动。点上穿或下穿记录可跳到相应的预测时刻。
   - **找最近点**　打开「距离分色」。主预测线从近到远依次为红、橙、白，按剩余预测区间内两船同一时刻的三维中心距着色。点最近点读数查看当时的两船位置，点「返回当前」退出。红色只表示这段预测中相对较近。
   - **看可达范围**　优先使用已接管的本舰，没有接管时可直接选择或聚焦一艘飞船。按当前满推加速度、比冲和剩余 Δv 估算，默认看 120 秒。可改「范围时长」、点「末端」或「取景」。无需创建机动节点，编辑草稿不改变能力。详见[从推力到位移](docs/godot-orbital-play-ui.md#从推力到位移)。
6. **对接**　开新局接管 SC-01，以 SC-02 为比较对象，按 3 看 A1 数据。点「双船取景」后仍可用滚轮拉远。按 2 叠加天球，按住 Alt 吸附到接口配平标记并单击左键，继续运行至转动完成后再暂停。按「填入当前建议」后预览、核对并确认平移。等平移燃烧结束，再暂停授权锁定并继续。Jolt 确认接口接触且满足条件后，两个对象保留 ID，按组合体滑行。

**手动机动**　接管本船后点「手动机动」。可输入精确值、拖动彩色滑条或在图上拖动方向手柄。节点中央的时钟控制理想瞬时变速的时刻。Shift 精调，拖动时右键或 Esc 撤销。看不到手柄时点「定位节点」，有多个节点时先完整预览。手动草稿可勾选「松手自动预览」，提交仍需确认。

**从手柄到实飞**　本机 Rail 关卡的 Δv 手柄和快捷候选默认选「自动拟合 · 持续点火」。手柄给出理想轨道（紫色虚线），本船用有限推力接近它（预览线默认橙色，开启距离分色后随中心距变色）。点火可能早于节点，关机可能晚于节点。确认前核对两条轨道的偏差、点火时间、时长与耗油。普通船默认推力 120000 N，可在面板修改。

选「手动 · 沿船头点火」会按手柄的 Δv 大小安排燃烧时间。按 **2** 打开天球改变船头方向，燃烧中也能转向，实际轨道会随之改变。开发调试可选「瞬时脉冲 · 开发」。自定推力曲线和高级计划按原节点执行。

**计划库与修订**　手动草稿可点「保存副本」，通过「读取列表」选择方案载入，载入后仍需完整预览并确认。选择「持续推力」可输入持续秒数和起止推力（N），方向使用惯性或 RTN 坐标系。已有机动时先暂停，选择「用草稿修订后续机动」，填写生效前等待秒数。节点偏移从该边界开始计算。中止需要单独确认，已执行历史和已消耗燃料会保留。

**积分轨迹**　自由模拟默认使用服务端积分预测。主图右上「积分轨迹」可切换本主星下已收到的全部航迹和仅关注的航迹。左键点选本机飞船可临时查看，按 Tab 勾选可固定。背景线和可拾取的关注线均来自预测数据。右上「瞬时椭圆」默认关闭，仅在需要对照当前二体轨道时手动打开。共享实况沿用名册勾选。月球等星历天体显示 Rail 提供的采样轨迹。

**按圈查看**　选中飞船，点主图右上「预测周期」或底部「预测」，选 1、2、3、5、10 圈或输入 1 至 20 圈，也可改用秒数。圈数按该船绕主星的积分轨迹累计转角计算。普通主图的各条原轨显示至同一截止时刻，左下角会提示覆盖不足。持续点火预览和交战分析仍有自己的完整时间范围。本机关卡只覆盖一天，不能显示完整月球周期。共享预测的更改会影响其他订阅者。

**拉格朗日点**　右上选择「拉格朗日点」中的天体对，点「天体对取景」查看 L1 至 L5。薄荷色空心四芒星表示虚拟点，金色环标出当前参考点。可在主图右键或按 Tab 从名册聚焦、设为参考系，也可选中后按 F 或 R。聚焦与设置参考系互相独立。地图采用随两天体运动的瞬时圆型限制性三体近似，轴向保持惯性方向。虚拟点仅供显示，不能接管或参与碰撞。

**加速和步进**　底部可选 1×、2×、5×、10×。机器持续跟不上时会降低实际倍率并在右上角提示。点「步进…」先暂停本局，输入分钟、小时或天数，支持小数，也可选择「到终点」。常规本机 Rail 关卡从开局起覆盖 24 小时，长航程关卡按各自星历的剩余时间限制步进。

- 默认勾选「先计算，再选停点」。点「计算预演」在独立副本中算到指定终点，算完后等待选择。拖动滑杆，点「中点」「终点」或用左右键微调 1 秒。输入的是本局 T+ 秒数，支持小数。按回车或点「查看」只改变画面。
- 点「推进并停在此处」后，本局从原暂停帧重新推进至目标并保持暂停。只有实际推进经过的机动才会执行并扣除燃料。对接锁定或星历终点可使步进提前结束。实际推进中途停止会保留已算进度。若只想查看，按 Esc 或点「取消预演」回到起点。
- 取消勾选可「直接推进」到终点，再自动播放只读回放。预演和直接推进都仅用于本机自由飞行。

**碰撞事件**　本机实飞中，Jolt 确认触地、船体碰撞或未能锁定的接口接触后，会在「事件」中记录接触时间和对象。持续接触只记一次，分离后再次接触才会新增事件。仿真、步进及已确认的机动都会继续。当前尚未加入碰撞后的损伤、销毁或反弹。

空格可暂停或继续播放，播放倍率可选 0.25× 至 4×。直接推进完成后可用 Esc 或「跳到结果」返回暂停的实际终帧，拖动回放不会撤销本局进度。

**月球轨道 · 近距操作练习**用[静态背景](examples/inputs/solar_system_de440.json)、二体月轨和匀速教学模型。按 3 打开对接工具，点「双船」查看近景。可对齐、步进和使用接口相机。方向键平移，W / S 进退，空格播放。到达接口平面结束，不产生锁定。

**自定义关卡**　把个人 `index.json` 和关卡 JSON 放在 `<DataRoot>\levels\`。默认位置是 `..\The Orbit Game Runtime\data\levels\`。关掉再打开 Godot 窗口即可加载，无需重新构建。可以用 `extends` 继承内置关卡，详见[月球双船示例](examples/levels/README.md#追加个人关卡)和[基准参数](examples/levels/README.md#配置交会基准)。

**太阳系 · 1000 艘持续燃烧**　选择第六个内置关卡，点「预览全队点火」，核对后点「确认全队点火」。四个天区各 250 艘船，T+2 s 同时点火，每艘以 12000 N 顺轨推进 300 秒，T+302 s 关机，T+304 s 暂停。侧栏显示燃烧船数和耗油，结果页列出完成数及燃烧段 6000 个物理步的耗时。报告位于 `<TempRoot>\reports\godot-flight\stress-burn-*.json`。选「自由驾驶」可自行规划，开局不会全队点火。详见[持续燃烧关卡](examples/levels/README.md#1000-艘持续燃烧)。

**太阳系 · 2000 艘压力测试**是第五个内置关卡。地球、月球、金星和火星系统质心周围各有 500 艘船。选中后有两种玩法。

- **预览交会基准**　点击这个按钮，等待 SC-01 接近 SC-02 的两次机动预览。核对预计接触时刻、总 Δv 和燃料后，点击「确认机动并允许锁定」。程序以 1× 巡览四个天区，随后切到双船近距，减速后自动授权 A1 锁定。正常完成时在第 28 仿真秒暂停。按 Esc 提前退出会结束本局。
- **自由驾驶**　按 Enter 或点击「自由驾驶」。开局暂停，已接管 SC-01，以 SC-02 为比较对象。按 3 后点「双船取景」查看相距约 200 米的双船，或按 Tab 搜索其他船并自行操纵。想跑基准时回到场景菜单，选择「预览交会基准」。

按 **1** 收起图层。在名册选中当地天体后按 **F** 聚焦，或按 **H** 查看全景。普通飞行使用已订阅的积分轨迹。大型舰队最多订阅 16 艘关注船，另有预设双船与星历天体。点选飞船会临时请求其轨迹，按 Tab 勾选可保留。独立压力基准仍开启全舰队瞬时椭圆，方便比较渲染负载。

基准结果页分开显示全程、四区巡览和近距交会的 FPS 与帧间隔，以及物理步耗时和实际仿真倍率。可点「复制 JSON」或「再测一次」。报告默认写入 `..\The Orbit Game Runtime\temp\reports\godot-flight\stress-*.json`。指定过 `-TempRoot` 时到该目录下的 `reports\godot-flight` 查找。详见[压力场景与报告](examples/levels/README.md#2000-艘压力测试)。

**连接实况**　进入启动页的「共享实况」，选数据源并启动，然后在 Godot 主菜单点「连接实况」。共享时钟、预测和已确认机动影响其他客户端。断开只关闭当前客户端。米制实况可创建飞船，支持轨道根数、圆轨道或相对位置（km）和速度（m/s），干质量和燃料用 kg。支持机动的数据源可使用多节点计划和计划库，缺少姿态数据时只显示船心状态。

### Godot 运行环境

游戏需要 WSLg 和标准版 Godot 4.6 Linux 可执行文件。本机验证版本为 4.6.1。将二进制放到所选 WSL 用户的 `~/.local/bin/godot` 并赋予执行权限，或在运行环境中用 `THE_ORBIT_GAME_GODOT` 指向它。界面使用系统中文字体，例如 Noto Sans CJK。可从 [Godot 官方归档](https://godotengine.org/download/archive/4.6.1-stable/)取得对应发行包。

**默认 GPU 渲染**　在 WSLg 中正常启动游戏即可。启动器检查 GPU 设备访问权限、WSL 图形库和系统 Mesa D3D12 驱动。具备条件时，Godot 窗口通过 D3D12 渲染，检测到 NVIDIA 驱动时优先选择 NVIDIA，其余情况由 Mesa 选择显卡。缺少上述条件或已有显式驱动设置时保留原配置。自动选择只影响 Godot 窗口。

进入关卡后按 Esc 打开局内菜单，点击「设置」查看实际渲染设备。也可在 Godot 启动日志中查看 `Using Device`。`D3D12 (NVIDIA …)` 或 `D3D12 (Intel …)` 表示使用对应显卡，`llvmpipe` 表示使用 CPU。若仍是软件渲染，检查 Windows 显卡驱动、WSLg 和发行版的 Mesa D3D12 支持。

如需指定适配器，可在启动 Operator 的 PowerShell 终端设置以下变量。将 `NVIDIA` 替换为目标设备名的一部分即可。若驱动异常，改用 `GALLIUM_DRIVER=llvmpipe` 可强制软件渲染。手动设置仅对当前终端及其子进程生效。[Mesa 适配器选择](https://docs.mesa3d.org/drivers/d3d12.html#envvar-MESA_D3D12_DEFAULT_ADAPTER_NAME)

```powershell
$env:GALLIUM_DRIVER = 'd3d12'
$env:MESA_D3D12_DEFAULT_ADAPTER_NAME = 'NVIDIA'
$env:WSLENV = (@($env:WSLENV, 'GALLIUM_DRIVER/u', 'MESA_D3D12_DEFAULT_ADAPTER_NAME/u') | Where-Object { $_ }) -join ':'
.\the-orbit-game.ps1 start
```

## 4. 公共命令合同

| 命令 | 用途与成功条件 |
|---|---|
| `doctor` | 完成环境、路径、安装、manifest 和端口检查；失败时输出修复方向 |
| `build` | 构建并发布当前源码对应的不可变可运行版本；不测试、不修改源码 |
| `test -Quick` | 对当前 build 执行快速开发验证；不作为 release gate |
| `test` | 对当前 build 执行完整门禁；Godot 无窗口测试/Jolt/原生机动/Playwright 不允许缺失或跳过 |
| `start` | 验证当前安装，前台运行 Operator，启动页就绪后打开浏览器 |
| `stop` | 幂等停止当前安装拥有的组件，不处理归属不明的进程 |
| `version` | 显示 Git 或源码 release 身份，以及当前 installed runtime |
| `package` | 从干净、单一 SemVer tag 生成并验证本地确定性源码包 |

默认构建配置为 `Release`。所有失败均返回非零退出码；命令失败时不要继续执行后续步骤。

## 5. 路径与环境覆盖

最常用的覆盖参数如下：

| 参数 | 说明 |
|---|---|
| `-Distro <name>` | 选择 WSL 发行版 |
| `-WslUser <name>` | 选择该发行版中的 Linux 用户 |
| `-StateRoot <linux-path>` | 指定该 clone 的 WSL 原生 state root |
| `-InstallRoot <windows-path>` | 指定仓库外的 Windows 安装根；默认是源码同级 `The Orbit Game Runtime`；不得与源码目录互相包含 |
| `-DataRoot <windows-path>` | 指定用户持久数据根及 `data/rails/` 正式 Rail 位置；默认 `<InstallRoot>\data`；不改变 `third_party/ephemeris` 或 `temp/ephemeris`，且不得与源码目录互相包含 |
| `-TempRoot <windows-path>` | 指定 installed runtime 的 disposable cache 根；默认 `<InstallRoot>\temp`，星历缓存位于其 `ephemeris/` 子目录；不得位于源码目录内 |
| `-EphemerisRoot <windows-path>` | 指定上游星历 authority 根；默认 `<SourceRoot>\third_party\ephemeris`，必须包含 tracked-compatible `kernels.manifest.json` 与 ignored `kernels/` |
| `-Config <name>` | `Debug`、`Release` 或 `Distribution`；默认 `Release` |
| `-Quick` | 仅 `test`；执行快速测试 |
| `-NoBrowser` | 仅 `start`；完整启动但不打开浏览器 |

Windows 路径参数支持相对路径，统一相对于源码根目录解析，与调用终端的
当前目录无关。默认安装位置为 `..\The Orbit Game Runtime`；例如：

```powershell
.\the-orbit-game.ps1 build -InstallRoot "..\The Orbit Game Runtime" -DataRoot "..\The Orbit Game Runtime\data"
.\the-orbit-game.ps1 test  -InstallRoot "..\The Orbit Game Runtime" -DataRoot "..\The Orbit Game Runtime\data"
.\the-orbit-game.ps1 start -InstallRoot "..\The Orbit Game Runtime" -DataRoot "..\The Orbit Game Runtime\data"
```

同一运行工作流中的 `build/test/start/stop` 应保持相同的 `-InstallRoot`、`-DataRoot`、`-TempRoot`、`-EphemerisRoot` 和 `-Config`；`version` 也要使用相同路径参数才能显示对应安装。`package` 固定使用 `Release`，并将结果发布到所选 `InstallRoot`。常用环境变量为：

```text
THE_ORBIT_GAME_WSL_DISTRO
THE_ORBIT_GAME_WSL_USER
THE_ORBIT_GAME_WSL_CONDA_BASE
THE_ORBIT_GAME_WSL_STATE_ROOT
THE_ORBIT_GAME_INSTALL_ROOT
THE_ORBIT_GAME_DATA_ROOT
THE_ORBIT_GAME_TEMP_ROOT
THE_ORBIT_GAME_EPHEMERIS_ROOT
THE_ORBIT_GAME_BUILD_CONFIG
```

参数遵循“命令行参数 > 环境变量 > 自动发现或默认值”。不要把本机路径、
Conda prefix 或 secret 写入 Git。

## 6. 故障处理

| 现象 | 处理 |
|---|---|
| `doctor` 报告 Conda、REBOUND/REBOUNDx、Node 或 Playwright 缺失 | 按[手工安装文档](docs/windows-wsl-install.md)修复对应项目，然后重新运行 `doctor`；不要用 PyPI `rebound` 替代 vendored 安装 |
| 报告 build manifest 缺失、stale、mixed 或配置不一致 | 使用相同 `-Config` 与 `-InstallRoot` 重新执行 `build`，再运行 `test/start` |
| `build` 后 Git 工作树出现生成文件 | 不要提交这些文件；确认命令从 Windows 源码根执行并运行 `git status` 定位非标准写入 |
| ephemeris kernel 缺失或 manifest 校验失败 | 重新执行受控 ephemeris 下载/校验；最终 raw 文件只能位于 `third_party/ephemeris/kernels/`，不要把 `.part` 或未校验文件当作输入 |
| 星历转换输出写到 `data/` 或源码其他目录 | 将 JSON、REBOUND 和候选 Rail 输出恢复为逻辑 `temp/ephemeris/...`；installed runtime 会映射到 `<InstallRoot>\temp\ephemeris`。需要长期使用 Rail 时执行显式“采用生成 Rail”，由它原子提升到 DataRoot 的 `data/rails/`，不要把转换输出直接改到 `data/` |
| `-StateRoot` 被拒绝，或 state 位于 `/mnt/<drive>` | 改用 WSL 原生绝对路径；不同 clone 应使用不同 state root |
| 机动预览不可用或确认过期 | 使用有物理单位的输入和 IAS15；检查目标是否为动态飞船，并在暂停或未来时刻重新预览，见[原生机动](docs/native-maneuvers.md) |
| `start` 报告 `8787` 端口冲突 | 先运行 `stop`，再运行 `doctor` 查看具体 PID；无法证明归属时不要强制结束进程 |
| `start` 在 ready 前失败 | 新建组件会自动回滚；查看终端输出和 `%LOCALAPPDATA%\The Orbit Game\logs\runtime`，修复后重新启动 |
| 浏览器没有自动打开，但 `start` 已 ready | 启动器使用 Windows 默认浏览器。打开失败时服务会继续运行，请把终端输出的完整 Operator 地址粘贴到浏览器。诊断信息保存在 `%LOCALAPPDATA%\The Orbit Game\logs\runtime\*.browser.log`。 |
| 实况里没有 Jolt 接触事件 | 在 Operator 的 Jolt 日志查看权威接触事件。客户端距离阈值不能判定碰撞。 |

如需查看更底层的运行参数、协议或测试合同，分别查阅 [运行时与协议](docs/runtime-protocol.md) 和 [构建与测试](docs/build-test.md)。历史进度文档不作为启动说明。

## 7. 协作开发与本地 release

协作开发采用以下最小规则：

1. 只修改 `src/`、`tests/`、`tools/`、`config/`、`examples/`、`resources/`、`docs/` 和明确受版本控制的第三方源码或 metadata。
2. `third_party/ephemeris/kernels/` 是 ignored 的本机上游 raw store，不是可编辑或可提交源码；`resources/ephemeris/` 只保存第一方 metadata。
3. 不提交 `temp/`、`..\The Orbit Game Runtime`、WSL state、`%LOCALAPPDATA%\The Orbit Game`、raw kernel、下载缓存、Conda 环境、日志、token 或 native 构建树。
4. 编辑循环执行 `build` 与 `test -Quick`；合并前执行 Release `build` 与完整 `test`。
5. 交接时附上 `the-orbit-game.ps1 version`、测试结果和必要的故障日志，不把某台机器的绝对路径写入配置。

`package` 只供源码 release 使用。运行前必须同时满足：

- 标准 Git checkout，且 Git 可见的 tracked/untracked 工作树均为空；按规范 ignored 的 raw kernel 与 `temp/ephemeris/` cache 可以保留；
- HEAD 恰好位于一个 `vMAJOR.MINOR.PATCH` tag；
- 使用 `Release` 配置；
- 原生机动、Jolt、前端和完整测试门禁均可通过。

执行：

```powershell
.\the-orbit-game.ps1 version
.\the-orbit-game.ps1 package
```

输出写入：

```text
<InstallRoot>\packages\The-Orbit-Game-Source-vX.Y.Z.zip
<InstallRoot>\packages\The-Orbit-Game-Source-vX.Y.Z.manifest.json
<InstallRoot>\packages\The-Orbit-Game-Source-vX.Y.Z.sha256
```

默认相对源码根目录为 `..\The Orbit Game Runtime\packages`。`package` 会复用同一套 Release build 与完整 test、生成确定性源码 ZIP，并在带空格的新临时路径和全新 state 中完成解包验证；它不会上传远端、创建 GitHub Release、生成 Docker/OCI 镜像或 Windows 安装器。无 Git 的解压源码可以执行 `doctor/build/test/start/version`，但不能再次 `package`。完整规则见 [本地源码发布](docs/source-release.md)。

## 8. 进一步阅读

| 主题 | 权威文档 |
|---|---|
| 首次机器与依赖安装 | [docs/windows-wsl-install.md](docs/windows-wsl-install.md) |
| 构建、manifest 与测试门禁 | [docs/build-test.md](docs/build-test.md) |
| 原生机动与 KSP 节点接口 | [docs/native-maneuvers.md](docs/native-maneuvers.md) |
| 物理演示、端口与数据协议 | [docs/runtime-protocol.md](docs/runtime-protocol.md) |
| 星历 raw、manifest 与 cache 边界 | [third_party/ephemeris/README.md](third_party/ephemeris/README.md) |
| 第一方星历 metadata | [resources/ephemeris/README.md](resources/ephemeris/README.md) |
| 本地确定性源码 release | [docs/source-release.md](docs/source-release.md) |
| Windows source / WSL state 边界 | [docs/wsl_development.md](docs/wsl_development.md) |
