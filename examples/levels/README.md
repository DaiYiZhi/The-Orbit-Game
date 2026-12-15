# Godot 本机场景输入

[渡舟 · 船型试飞](ferry.json)使用[详细船型](../../resources/ships/README.md)。SC-01 为单舱，SC-02 为双舱。两船没有对接口，点击主图右侧「本船性能」查看当前接管船的质量分布和转向能力。

[场景索引](index.json)按 `scenes` 声明顺序提供[太阳系](solar.json)、[月轨教学](tutorial.json)、[木星](jupiter.json)、[海王星](neptune.json)、[2000 艘压力测试](stress.json)与 [1000 艘持续燃烧](stress-burn.json)。
两个外行星入口复用太阳系的种子、星历、船型和捕获容差，分别以对应系统质心为主星、焦点和初始显示参考。
浏览菜单时按种子生成部署摘要，个人关卡还会核对内置星历文件头。进入本机 Rail 场景才核验完整星历、启动
Jolt 并创建独立会话。月轨教学由客户端提供。连接 Operator 实况使用该实况自己的
时间、权限、名册和预报，不能借本机场景取得实况未提供的姿态或锁定能力。

## 追加个人关卡

在 Windows 的 `<DataRoot>\levels\` 下保存两个 UTF-8 文件。默认目录为源码根目录旁的 `..\The Orbit Game Runtime\data\levels\`。只需重新打开 Godot 窗口，新关卡就会排在内置关卡之后。已开窗口保持原来的配置。

**第一步**　在 `index.json` 里列出关卡文件名。已有个人索引时把新文件名追加到 `scenes` 数组。

```json
{
  "schema": "the_orbit_game.flight-levels.v1",
  "scenes": ["lunar-pair.json"]
}
```

**第二步**　将以下内容保存为同目录的 `lunar-pair.json`。它从内置太阳系关卡继承星历与双船初值，改成在月球周围部署两艘船。

```json
{
  "extends": "solar.json",
  "id": "lunar-pair",
  "title": "月球双船 · 交会对接",
  "summary": "两艘船部署在月球上空 420 公里，开局接管 SC-01。",
  "primary": "moon",
  "focus": "moon",
  "reference": "moon",
  "count": 2,
  "pilot": "SC-01",
  "target": "SC-02",
  "goals": ["核对接口姿态，完成双船对接。"]
}
```

- 每个关卡都要声明唯一的 `id`。可用字母、数字、下划线、点号和连字符，长度 1 到 128 个字符，保留 `live`、`.`、`..`。个人文件名和 ID 均不得覆盖内置关卡。
- `extends` 填内置或个人索引中明确列出的 JSON 文件名。支持多级继承和引用排在后面的文件。每个顶层字段整体替换，改 `pair` 或 `capture` 时需给出该对象的全部字段。把继承的 `pair`、`regions`、`combat` 或 `benchmark` 设为 `null` 可移除对应配置。移除 `regions` 后需提供全局 `altitude_range_km`。
- 禁止循环继承、目录路径和符号链接。个人关卡只使用安装随附的星历。
- `count` 允许 1 至 10000 艘。初始接管和比较对象分别由 `pilot`、`target` 指定，填名册中的不同船号或空字符串。多天区关卡的 `regions` 各组数量之和须等于 `count`。可参照[压力场景](stress.json)。
- 个人配置有误时，菜单左侧会提示出错文件，悬停可查看详情。修正后重新打开窗口。内置关卡仍可使用。

### 双船靶场与激光结算

[激光试验](laser.json)是本机 Rail 关卡，提供初始配置和计算接口。开局接管 `SC-01`，两艘船互以对方的船体为默认攻击目标。进入场景不会自动开火。开火时机、是否命中、靶船反击、胜负和界面交互由后续玩法决定。

| 船号 | 船体 HP 上限 | 损伤阈值 | 激光强度 | 相距 1000 m 时每秒损失的 HP |
|---|---:|---:|---:|---:|
| SC-01 隼 | 60 | 6 | 24 | 2 |
| SC-02 靶船 | 120 | 2 | 16 | 10 |

关卡使用 `ship_type` 和 `ship_types` 指定[隼](../../resources/ships/laser-falcon/ship.json)和[靶船](../../resources/ships/laser-target/ship.json)。船型的 `combat.parts` 提供血量上限和阈值，[逐炮塔扩展](../../resources/ships/README.md#逐炮塔激光输入)提供激光强度和衰减距离。两船都装有 `part.turret`，分别有 20 和 40 HP。在关卡中重复填写这些参数会被拒绝。

只有声明 `combat` 的 Rail 关卡才创建战斗状态。`combat.ships` 以参战船号为键，每项可填 `{}` 或一个 `default_target`。其中 `body_id` 必须指向另一艘参战船，`part_id` 必须指向该船已装且有血条的部件。省略默认目标时由调用方显式传入。飞行比较对象 `scene.target` 和对接选择不影响它。

界面读取顺序如下。

1. 从 `init.scene.combat.ships[船号].default_target` 读取初选值。没有 `combat` 或没有默认目标时保持未选。
2. 在 `init.bodies` 中按 `body_id` 找到目标船，以 `tags.ship_type` 查 `init.ship_types[型号].combat`。同一型号只发一次静态参数。
3. 将船型的 `combat.parts` 键与[本次部署的部件](../../docs/godot-flight/ships/feedback.md)取交集。血条读 `flight.feedback` 的 `integrity`，当前 HP 为该比例乘以对应的 `max_hp`。没有读数的部件保留未知状态。
4. 从本船的 `init.ship_types[型号].extensions["orbit.turret_lasers"].turrets` 取已启用的炮塔 ID。没有扩展时本船无激光。炮塔的血条可选，已报告 `offline` 的炮塔不可用。

[纯计算](../../src/the_orbit_game/combat/laser.py)使用游戏点数。距离每增加一个 `half_distance_m`，密度减半。一次调用覆盖距离近似不变的一段持续命中，时间取仿真秒。密度等于阈值时不扣血。距离变化时按各段实际距离分段结算。

```text
density = strength × 2 ^ (−distance_m / half_distance_m)
damage  = min(hp, max(0, density − threshold) × duration_s)
```

[会话适配器](../../src/the_orbit_game/game/flight_combat.py)只接受会话所有者提交的命中区间。`available_turrets(船号)` 返回可用炮塔 ID。每次按一座炮塔的强度单独判定阈值，仅有一座可用时允许省略 `turret_id`。显式传入的目标只在本次调用生效，不改关卡配置。以下为 Python 端示例，客户端没有直接扣血或指定结算距离、时长的命令。

```python
from the_orbit_game.game.flight_combat import AttackTarget

# 两段各一秒的命中，第一段使用关卡默认目标，第二段显式指定部件。
first = session.combat.hit("SC-01", turret_id="part.turret", distance_m=1000, duration_s=1)
second = session.combat.hit("SC-01", turret_id="part.turret",
                            target=AttackTarget("SC-02", "part.turret"), distance_m=1000, duration_s=1)
assert first.after.hp == 110 and second.after.hp == 30
```

### 配置交会基准

在个人索引里列出新的文件，例如 `club.json`。下面的关卡直接复用[压力关卡](stress.json)的机动和巡览顺序，只把船队缩小到每区 25 艘。对接双船仍处于原来的地球轨道。

```json
{
  "extends": "stress.json",
  "id": "club",
  "title": "四区交会 · 100 艘",
  "count": 100,
  "regions": [
    {"primary": "earth", "label": "地球", "count": 25, "altitude_range_km": [600, 2588]},
    {"primary": "moon", "label": "月球", "count": 25, "altitude_range_km": [120, 1118]},
    {"primary": "venus", "label": "金星", "count": 25, "altitude_range_km": [500, 2496]},
    {"primary": "mars", "label": "火星系统质心", "count": 25, "altitude_range_km": [300, 1797]}
  ]
}
```

要改飞行过程，复制 `stress.json` 里的整个 `benchmark` 对象到个人文件再编辑。省略它会保留继承的基准，设为 `null` 则只保留自由驾驶。关卡只接受数据，不能执行脚本、跳过预览、预先确认机动或直接写入接触事件。

| 字段 | 作用 |
|---|---|
| `pilot`、`target`、`pair.indices` | 顶层初始角色与对接双船。索引从 1 起算，两艘须在同一主星区域内，基准角色顺序与索引一致。 |
| `plan_id`、`burns` | 按时间升序排列的脉冲。每项包含唯一 `id`、`label`、相对秒 `at_s` 和惯性轴上的三分量 `delta_v_m_s`。 |
| `constraint` | 预期接触时刻 `arrival_s`、本船相对目标的船心位移与速度、位置和速度容差、总 Δv 预算。使用米、秒。 |
| `port_id`、`arm_after` | 对应安装船型的接口和最后一个点火节点的 ID。玩家确认后，最后一次点火完成才允许锁定。实际接触仍按顶层 `capture` 容差检查。 |
| `horizon_s`、`samples`、`forecast_s` | 确认预览时长、请求采样数、运行时的轨迹预测时长。长预览可能因点数预算减少常规采样，保留机动边界。 |
| `stop_s` | 自动暂停的仿真时刻，须落在 0.05 秒步长上，覆盖预计接触。 |
| `camera`、`turn_rad_s`、`pair_zoom` | 镜头按 `at_s` 升序，从零开始。每项指定天区 `body` 和显示名 `label`，模式 `mode` 先用 `orbit` 巡览，最后一项用 `near` 进入近距。其余两项控制旋转角速度和近距取景范围。 |

交会基准保留针对当前初始状态求得的一组固定脉冲。改动双船间距、主星或点火时刻后，可能需要重新计算速度向量。未通过隔离预览的关卡不会得到执行令牌。超过 128 艘船或包含基准的关卡自动使用大船队的显示与传输设置。

[月轨教学](tutorial.json)的 `practice` 控制初始节点、RTN 方向、姿态、接口局部位置和速度、步长及船名。教学练习使用客户端局部模型。可用 `extends` 继承教学文件，再整体替换 `practice`。

## 随附的 24 小时样例

[flight-day1.trk](flight-day1.trk) 是经核对的小型 TOG_TRK2 样例。安装时无需原始内核，
也不读取或替换用户当前采用的 Rail。文件头记录 SPICE 输入的相对路径、字节数、
SHA-256、采样参数、原始天体编号及来源。场景载入时核验摘要、单位、坐标系与时间覆盖。

| 项目 | 核验值 |
| --- | --- |
| 原始数据 | NASA NAIF / JPL 的 DE440 和 naif0012，对照[受管清单](../../third_party/ephemeris/kernels.manifest.json)核验 |
| 历元 | 2026-05-21 00:00:00 UTC，ET 832593669.1851524 s TDB |
| 参考 | SSB 原点、ECLIPJ2000 轴、NONE 光行时修正 |
| 范围 | 0–86,400 s，含两端，120 s 等间隔，721 个节点，分段三次 Hermite |
| 天体 | 太阳、水星、金星、地球、月球，以及火星、木星、土星、天王星、海王星各系统质心 |
| SPICE 对象 ID | 10、199、299、399、301、4、5、6、7、8 |
| 文件 | 349,025 字节，SHA-256 `cbf1b38eb09b7af0d5f06cfc55e45380faeb125d701f5474412b07874fd160f0` |

每个节点含十个对象的 FP64 位置（m）和速度（m/s）。质量、半径、父体及质心标志来自
[天体常量](../../resources/ephemeris/body_constants.json)。若同时存在行星中心与系统质心，
只为行星建立接触表面。本样例外行星与火星只有系统质心，沿用该条目的近似半径。

在 WSL 中用 `RailTable(..., verify_all=True)` 核验完整性和有限性。逐天体对照
`spiceypy.spkezr` 在全部 720 个区间中点（60、180、…、86,340 s）的直接计算结果，
共 7,200 次比较。三维误差模的最大值向上取整后，位置为 1.012 mm，速度为
2.115 × 10⁻⁵ m/s。地球分别为 0.047 mm 和 5.78 × 10⁻⁷ m/s。此数值只描述指定中点
相对于本次 SPICE 求值的插值差异，不能作为任意时刻的理论上界或对真实星历精度的承诺。

### 维护者复现

从 Windows 源根按[安装文档第 7 节](../../docs/windows-wsl-install.md#7-可选准备-spice-原始星历内核)
核验 `de440` 和 `naif0012`。以下诊断使用受管 WSL 的[转换器](../../tools/ephemeris/create_solar_system_from_spice.py)，
只在逻辑 `temp/ephemeris/rails/` 生成候选，输出文件名包含本次进程 ID。

```powershell
$review = @'
import os
import sys
import numpy as np
import spiceypy as spice
from the_orbit_game.streams.rail_table import RailTable
sys.path.insert(0, "tools/ephemeris")
import create_solar_system_from_spice as converter
ids = ("sun mercury venus earth moon mars jupiter_barycenter saturn_barycenter "
       "uranus_barycenter neptune_barycenter").split()
path = converter.PATHS.temp_root / "ephemeris/rails" / f"flight-day1-{os.getpid()}.trk"
sys.argv = ["convert", "--bodies", *ids, "--strict-bodies", "--duration-days", "1",
            "--epoch", "2026-05-21 00:00:00 UTC", "--rails-units", "m",
            "--sample-dt-hours", str(120/3600), "--rail-interpolation", "hermite-v1",
            "--rails-output", str(path), "--snapshot-json=", "--rebound-output="]
converter.main()
table = RailTable(path, verify_all=True)
try:
    print(path.stat().st_size, table.descriptor.to_dict(), table.header["source"])
    for file in (converter.DEFAULT_TLS, converter.DEFAULT_BSP):
        spice.furnsh(str(file))
    times = np.arange(60., 86400., 120.)
    rows = np.stack([table.sample_array(t) for t in times])
    for i, body in enumerate(table.bodies):
        states, _ = spice.spkezr(body["spice_target"], table.header["et_start_seconds_tdb"] + times,
                                 "ECLIPJ2000", "NONE", "SSB")
        error = rows[:, i] - 1000 * states
        print(body["body_id"], np.linalg.norm(error[:, :3], axis=1).max(),
              np.linalg.norm(error[:, 3:], axis=1).max())
finally:
    spice.kclear()
    table.close()
'@
.\tools\wsl\run.ps1 -DevArguments @('exec', '--', 'env', 'PYTHONPATH=src', 'python', '-c', $review)
```

## 部署与近距操作

[飞行部署](../../src/the_orbit_game/game/flight_levels.py)直接建立各船的局部近圆轨道。
总数由 `count` 指定，`pair` 是可选的近距部署。无接口的单船关卡
可以省略 `pair`。单天区普通船按种子分别抽取高度、倾角、升交点经度和初相位。
[船型文件](../../resources/ships/README.md)提供初始装载、主机、转向能力、球形船壳和可选接口。`ship_type` 指定关卡默认型号，缺省为 `flight`。`ship_types` 用船只 ID 映射到单独的型号。每艘船维护自己的实际余油和姿态。
每个未锁定成员都是一个零引力质量的 IAS15 试验粒子，动力学的干质量和燃料账本独立。

### 坐标与精度

1. 原始星历仍以太阳系质心为原点。场景的局部惯性系原点设在历元的主星位置，随后按主星初速度匀速平移，坐标轴保持平行。原生 [Rail 读取器](../../src/native/jolt_consumer/flight_core/rail.h)在各节点先算 `(r - r0) - v0 × (t - t0)` 和 `v - v0`，再做 Hermite 插值。主星仍受星历约束，后续通常偏离原点。这个平移没有加速度或自转，不引入额外惯性力。
2. A1 双船在同一个 IAS15 中保留一个惯性状态和一个相对状态。初始圆轨道弦用半角公式求出。[差分引力](../../src/native/jolt_consumer/flight_core/relative_pair.h)逐引力源计算，近距时用有理化的引力差，远距时直接求两端引力之差。任一船点火都会同时更新相应的相对运动。切换接管对象不改变积分布局。快照保存配对身份，预览、RTN 基向量、密集采样和回滚按同一布局恢复。
3. 接口读数、终端观测、正式预览、实况与隔离 Jolt 扫掠都直接使用双船相对状态。先平移到同一船心，再叠加接口偏移。转动时每段最多转 0.1°。锁定后用组合质心和保持不变的局部偏移重建两个成员，相对速度为零。
4. 每段 Jolt 查询完成且没有持续点火时，[飞行世界](../../src/the_orbit_game/game/flight_world.py)检查第二艘 A1 船到惯性原点的距离。锁定后检查组合质心，无 A1 时检查第一艘船。距离达到 2³³ m 时选取 2³² m 内最近的有质量星历天体，以它在当前时刻的位置和速度建立新的匀速原点。附近没有这类天体时使用受检查粒子本身。这个阈值控制的是该距离处约 2 微米的 FP64 坐标间隔，无法作为飞行误差上界。
5. [原生迁移](../../src/native/jolt_consumer/flight_core/inertial_frame.h)在同一时刻变换所有惯性粒子的位置、速度和 IAS15 低位补偿，保持已有步长、加速度预测历史和 A1 差分粒子。锁定质心只变换一次。迁移保留燃料、执行记录和已确认计划。老快照使用原来的坐标系，尚未确认的预览需要重算。
6. 客户端在 FP64 下合并参考系与相机偏移，最后才构造 Godot 的 `Vector3`。双船互为参考时优先使用差分轨迹。实时显示仅在已收到的连续状态间插值，暂停和锁定时回到权威状态。迁移后从新帧重新积累历史轨迹，清空跨原点的插值和拾取缓存。未选显示参考时仍沿用进场时的惯性系。详见[本机协议](../../docs/runtime-protocol.md#godot-flight-viewer)。

每局使用一个初始惯性原点和至多一对 A1 船。普通船独立积分，可按天区选择不同的轨道主星。所有普通船共用同一个物理原点，远离受检查船的其他编队没有各自的精度保障。迁移不更改轨道主星、地图参考和接管对象。随附星历只覆盖 24 小时。外行星仅有系统质心和近似半径，不能把相对精度测试解释为真实行星中心、卫星轨道或跨年星历的精度。

### 接口操纵

百船场景的双船船心相距约 30 m。两船的接口端点均位于舰首方向 14.8 m，初始接口间隙约
0.4 m。接管其中一船，选另一船比较，令舰首对准接口。暂停后可把建议平移量作为
草稿，按目标接口的右、上、接近三轴输入 mm/s。预览按该帧的接口姿态换算为惯性
Δv。建议值只是一阶修正，需查看隔离预览、明确确认，再允许锁定并恢复推进。
建议值会随时间变化，长时间放任双船漂移后需要重新规划。转向、时钟或接口目标
变化会使旧的接口平移预览失效。

Jolt 分别扫掠半径 14.5 m 的船壳与半径 0.15 m 的接口球。接口球心位于端点后方
0.15 m。表面接触、船壳接触、未获授权和超差接触仅记录 `contact` 事件，仿真继续。两个 A1 口
接触且无更早或同时的撞壳，才按场景容差检查轴线、滚转、横向偏心、闭合速度和
横向漂移。速度包含角速度造成的接口点速度。存在冲突计划时拒绝授权。

锁定后按干质量与剩余燃料求质心状态，保留两份成员身份、姿态和燃料账本，用一个
IAS15 粒子滑行。固定惯性偏移用于重建成员状态与预测，内部接触停用，外部接触
继续检测。首版不支持组合推进、解锁或组合转动。事件含时间、对象、形状、当时姿态，
缺少法线和命中分段时不能推断具体受力面。

## 1000 艘持续燃烧

[持续燃烧关卡](stress-burn.json)复用压力关卡的星历和种子，移除预设对接双船。地球、月球、金星和火星系统质心各部署 250 艘。选择「预览全队点火」后，独立预测进程推进整局，核对全部 1010 个对象的接触与每艘船的燃料。确认前本局停在初始帧。

点「确认全队点火」后以 1× 运行。每艘船在 T+2 s 点火，按本船主星的 RTN 顺轨方向持续推进，推力 12000 N，比冲 1200 s。T+302 s 全部关机，再滑行 2 秒。侧栏显示当前点火数量和累计耗油。每个燃烧步都要有 1000 艘在推，全部关机且耗油符合预览才能通过。结果页可复制 JSON、重测或查看 `stress-burn-*.json`。Esc 可提前结束。

个人关卡可继承 `stress-burn.json`。要改时序，请复制整个 `benchmark` 对象，保留 `kind: "fleet_burn"`，调整 `burn.at_s`、`burn.duration_s`、`burn.thrust_n` 和 `stop_s`。点火、关机和暂停须在 0.05 秒网格上，推力与持续时间均须为正。所有镜头采用 `orbit`，首个镜头从零秒开始，最后一个镜头须早于暂停。选择自由驾驶可使用普通机动手柄。

## 2000 艘压力测试

[压力场景](stress.json)沿用同一份 24 小时星历，固定种子为 `20261212`。四组各 500 艘，全部进入同一个 IAS15 仿真。各组先计算轨道主星相对地球的位置和速度，再叠加本组的局部圆轨道状态。普通船按种子打乱等间隔的初始轨道高度，倾角为 0° 至 85°，升交点经度与初相位分别抽取。高度间隔用于减少开局偶遇，无法保证整天无接触。

| 轨道主星 | 对象 ID | 普通船初始高度 | 高度间隔 |
|---|---|---|---|
| 地球 | SC-01 至 SC-500 | 600–2588 km | 4 km |
| 月球 | SC-501 至 SC-1000 | 120–1118 km | 2 km |
| 金星 | SC-1001 至 SC-1500 | 500–2496 km | 4 km |
| 火星系统质心 | SC-1501 至 SC-2000 | 300–1797 km | 3 km |

地球组的 SC-01「隼」和 SC-02「雨燕」配有 A1 接口，在同一条 420 km 轨道上沿轨相距 200 m。火星组使用 SPICE 目标 4 和近似半径。

### 运行交会基准

1. 从 Operator 启动 Godot，选择「太阳系 · 2000 艘压力测试」，点击「预览交会基准」。保持初始暂停状态，等候[默认机动草稿](stress.json)的隔离预览。确认框会列出预计接触时刻、核对的对象数、总 Δv 与燃料消耗。
2. 点击「确认机动并允许锁定」后以 1× 运行。SC-01 在 T+3 s 加速，画面依次巡览地球、月球、金星和火星系统质心，T+10 s 切到双船近距。T+19 s 减速，目标闭合速度为 60 mm/s。减速完成后才允许锁定，计划在 T+26 s 附近接触。实际接触以 Jolt 回报为准。
3. 正常运行至 T+28 s 自动暂停。只有两个机动节点都已执行、Jolt 确认 A1 对 A1 锁定且运行到终点，结果页才显示「交会与锁定完成」。取消预览可返回菜单，运行中按 Esc 结束本局。提前退出不计为成功。

想自行操纵时按 Enter 或点「自由驾驶」。客户端在初始帧接管 SC-01，以 SC-02 为比较对象。按 3 查看接口，按 Tab 打开可搜索、翻页的对象列表。

### 查看船队轨道

按 1 打开轨道视图，聚焦当地天体。右侧「参考轨道」默认显示全部，点击可只看关注对象或关闭背景线。切换时保留数值预测。

- **参考轨道**用每艘船相对主星的当前位置和速度估算瞬时二体椭圆。默认显示当地 500 艘船的轨道，接管、选中、比较及勾选对象会高亮。切到近距、缩放超出显示范围或轨道不闭合时会隐藏对应的线。参考轨道不含未来机动，不能用来拾取时间、判断交会或碰撞。
- **数值预测**用亮线标出可以查看时刻的轨迹。在大船队场景里，点选一艘船可临时查看预测，换船后想保留原来的线可先在列表里勾选它。预测数据保留天体和预设双船，另按最多 16 艘的关注列表取样，优先保留当前对象和最近勾选的船。未显示轨迹的飞船仍参与物理推进与接触检查。

### 查看结果

结果页可「复制 JSON」「再测一次」或「回到菜单」。收到服务端结果后，Godot 尝试写入 `<TempRoot>\reports\godot-flight\stress-<时间>-<会话 ID>.json`。默认的 `<TempRoot>` 为 `<InstallRoot>\temp`。悬停在保存提示上可查看完整路径。如果写入失败，请在离开结果页以前复制 JSON。报告位于临时目录，需长期留存时另存副本。

| 报告字段 | 读法 |
|---|---|
| `scene_id`、`server.scene_sha256` | 关卡 ID 及解析后的完整关卡配置摘要。比较时先确认两轮配置一致，个人关卡以各自的 ID 作为报告文件名前缀。 |
| `ok`、`error`、`server.event` | 本次交会是否完成、失败原因、实际接触或锁定事件。成功只说明场景目标完成，帧率需另看。 |
| `render_ms`、`orbit_ms`、`near_ms` | Godot 全程、四区巡览、近距交会的平均 FPS 与帧间隔分位数。P95、P99 单位为毫秒，越高表示慢帧越长。 |
| `server.realtime`、`server.step_ms`、`server.over_50ms` | 仿真秒数与实际耗时之比、单次物理推进耗时分布、耗时超过 50 ms 的物理步数。1× 的目标是每 50 ms 推进 0.05 仿真秒。 |
| `server.windows_ms`、`preview_ms` | 物理窗口内的检查点、IAS15、采样与 Jolt 分项耗时，以及开局独立预览耗时。 |
| `server.contact_error_ms`、`server.fuel_kg` | 预览与实际首次接触的时刻绝对差，以及 SC-01 的实耗燃料。 |

比较不同轮次时请保持窗口大小、渲染设备、垂直同步及帧率限制一致。28 秒是仿真时长，加载、预览和等待确认另计。

## 本机 Jolt 查询协议

[JoltConsumer](../../src/native/jolt_consumer/JoltConsumer.cpp) 的 `--flight-frames` 使用
独立二进制管道，握手为八字节 `TOG_FLT1`。实况和预览使用不同进程。以下数据均小端传输。

1. 请求由 `u32 N`、开始和结束两项 `f64` 仿真秒、N 个 `u32` 归属组及 N 行
   `f64[7]` 组成。每行依次给出半径、首末位置各三分量，单位为 m。同一请求的
   行号唯一对应一对稳定对象与形状 ID。零组表示 Rail 表面，相同归属组不互相碰撞。
2. 应答先回显起止秒，再给出若干 `u32 a, u32 b, f64 fraction, u32 touching` 记录。
   普通记录的 a、b 是形状行号。fraction 在 [0,1] 内，touching 表示区间末端仍接触。
   `a=0xffffffff,b=0` 表示进度。`a=b=0xffffffff` 后跟 `u64` 候选数量才表示完成，
   无命中同样返回完成标记。超时或区间不匹配时不发布该帧。
3. [会话物理](../../src/the_orbit_game/game/flight_world.py)按 IAS15 接受步、Rail 节点、机动边界
   与接口转动细分查询。Jolt 在每个子区间使用线性扫掠。按对象对记录接触开始，
   用区间末端接触标志区分持续接触与再次进入。普通接触保留原推进结果。
   获准的对接口接触会重新推进至命中时刻检查锁定。该方法对曲线轨迹存在分段误差。
   [实测用例](../../tests/integration/test_flight_world.py)覆盖两种接管方向、过期平移预览、
   掉线回退、接触顺序与锁定后的同帧预测。

暂停步进及其副本的长窗口、实时机动及点火前转向的多段窗口可使用批量请求。首项改为保留值 `u32 0xffffffff`，随后是
`u32 N, u32 K`（形状数和区间数）。按顺序发送 K 对起止秒、N 个归属组、N 个
`f64` 半径，最后按区间、形状顺序发送 K×N 行 `f64[6]` 首末坐标。
区间按时间递增，可有间隔，不得重叠。每批最多 256 个区间、65,536 行。
Jolt 读完整批后回显所有起止秒。普通记录末项最低位仍为 touching，其余位为
从零开始的批内区间号。完成标记只发一次，候选数为全批合计。单区间原格式仍可使用。

## 精度回归

[迁移测试](../../tests/native/test_flight_rebase.py)检查 IAS15 历史、补偿项、封存轨迹与失败原子性。[第 15 年到达测试](../../tests/integration/test_flight_frames.py)从合成星历上的到达状态启动，验证换原点、连续点火、时钟、交会预览和锁定。[双船差分测试](../../tests/integration/test_flight_pair_review.py)在远处验证 0.2 mm 接口间隙、双向操控、事件前后速度与锁定后的轨迹。这些测试均未模拟从地球连续飞行 15 年的全过程。

[自动化测试](../../tests/integration/test_flight_precision.py)覆盖地球、木星和海王星的多方向接近，横向偏心 19.95 mm 允许锁定，20.05 mm 拒绝锁定。24 小时分段对照只比较 IAS15 和快照恢复。另有匀速平移的合成主星，按圆轨道解析解核对一个月、半年和一年后的双船相对位置。该算例没有太阳和其他卫星扰动，也没有一年期对接任务。实际客户端的海王星近景和预测原点由 [Godot 集成测试](../../tests/godot/flight_scene.gd)核对。

## 旧版绝对坐标诊断记录

2026-12-12 在受管 WSL 的 Release 库上，按上述用例 `test_different_clock_grouping_and_lateral_misalignment`
的相同输入，以不同的推进窗口重复确认接口慢速接触。三次都只产生一次锁定，随后继续推进至
T+10 s，最终接口轴向间隙约 −0.00871 mm。

| 推进窗口 | Jolt 首次接触仿真时刻 |
| --- | --- |
| 0.05 s | T+6.653550 s |
| 0.125 s | T+6.653523 s |
| 10 s | T+6.653452 s |

这些窗口刻意改变积分分段，最大时差约 0.098 ms。客户端 1× 运行时按 0.05 s
推进。加速时合并积分事务，保留每 0.05 s 的接触采样。自由飞行还支持按分钟、小时或
天数[步进并回放](../../QUICKSTART_zh-CN.md#试玩-godot-轨道模拟器)，单次推进不能超出剩余星历。
步进采用最长 1 s 的接触弦段，按积分步、星历节点、机动和转动情况进一步细分。
另一次无指令百船微基准从初始状态连续运行 1,200 次
`FlightWorld.step(0.05)`，共 60 仿真秒。以 `time.perf_counter()` 单独计每次调用耗时，
包括 IAS15、Jolt 与姿态更新，P50 为 1.064 ms，P95 为 1.263 ms，P99 为 1.445 ms，
最大值为 8.692 ms。该微基准没有启用渲染、网络与后台预测，不能衡量玩家看到的帧间隔。
