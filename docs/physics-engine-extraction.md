# 独立物理引擎的提取设计

调研基准为 `adbab1b`，日期为 2026-12-15。下文标明现有实现和拟议改动。文中的新模块、接口、安装目标和验收项均待实现。

**建议先交付可嵌入的无界面 Python SDK。** 使用现有 C++ 数值库、同一份 vendored REBOUND 和按需启动的 Jolt 接触进程。用同一套步进实现服务 Python 实验与现有游戏。先把物理世界从关卡、会话和规划器中分离，再让游戏通过适配器调用它。

**核心只认识施力、运动和质量属性。** 发动机、比冲、推进剂、油箱及资源账本归可选推进扩展。前端或研究脚本可一次传入整个有效区间的物理参数。第 3 节给出参数格式、示例和从当前 C++ 实现迁出的具体步骤。

提取完成的判据是，把 SDK 放进只有其声明依赖的运行环境，去掉游戏 Python 包中的玩法模块、关卡、UI、规划扩展和启动服务后，外部脚本仍能完成三项任务。

1. 从零物体开始，推进时钟，批量生成两个球，得到一次 Jolt 接触，逐个删除，回到可继续推进的空世界。
2. 从显式 SI 初值创建有限质量的三体世界。记录状态，在检查点创建独立分支，证明分支不会改变原世界。
3. 从调用方提供的已验证 Rail 和数值化初值创建千船世界。只靠分段力和质量描述复现持续推力、质心和接触检查，不读取关卡名，不创建 WebSocket，不产生显示帧。装回推进扩展后还须复现原燃料账本。

这三个用例分别验证世界生命周期、相互引力和大规模推进。仅能导入一个共享库、关闭浏览器或在仓库内跑通脚本都不足以验收。

## 1. 先确认提取的是哪一套物理

| 现有路径 | 实际计算 | 提取决策 |
|---|---|---|
| [本机飞行](../src/the_orbit_game/game/flight_world.py#L39) | Rail 外场、REBOUND IAS15、原生机动执行、姿态与几何、Jolt 形状扫掠 | 千船负载的主路径，提取整段步进和提交逻辑 |
| [完整 REBOUND](../src/the_orbit_game/streams/rebound.py#L366) | 正质量粒子相互施加引力，保留已有粒子顺序与引力分区 | 作为独立的初值装配方式，复用同一 IAS15 和物理会话 |
| [独立 sim_core](../src/native/sim_core/include/the_orbit_game_sim/abi.h#L218) | 已有世界句柄、代际实体、独立推进和空间查询 | 保留原数据源，借鉴 ID 设计。它的积分与碰撞语义不能代替本机路径的验收 |
| [共享流](runtime-protocol.md#live-demo-state-and-collision-authority) | 生产者、网关和可选 Jolt 消费者有独立生命周期 | 先保留原接口。共享 Jolt 日志、共享 Rail 接触和本机同步查询分别处理 |

[千船场景](../examples/levels/stress-burn.json)在四个天区各部署 250 艘船，T+2 秒点火，持续 300 秒，到 T+304 秒结束。每艘船按自己的 RTN 顺轨方向推进。[Rail 装配](../src/the_orbit_game/streams/rail_dynamics.py#L18)将 REBOUND 内部 `G` 和动态粒子的引力质量设为零，由原生 Rail 回调提供真实外场加速度，另用干质量与燃料计算推力响应。当前 [C++ 绑定](../src/native/jolt_consumer/flight_core/flight_core.cpp#L568)也显式检查这个条件。

千船成功用例要求全程没有接触事件。它确实做接触检查，但没有测量大量同时命中，也没有测量一千个有限质量物体互相吸引的开销。普通接触仅报告事实。通用刚体的摩擦、反弹、惯量耦合和冲量回写需另行设计。本轮保留既有动力学，不引入第二个轨道积分器。

### 一次实时物理步经过的边界

```text
FlightSession._run               外部时钟、客户端和权限
  BenchmarkRun.step              计时器只包围 world.step
    FlightWorld.step(0.05)       基准固定一个 tick，普通实况可合并多个
      step_ticks → _advance      每个物理窗口可提前停在机动事件
        _window
          Session.stage 或保存完整检查点
          FlightDynamics.advance_to_boundary
            Session.advance → _step → fc_session_step
              fc_trajectory_advance → 同一份 REBOUND IAS15
          NativeSampler.sample_trajectory → SweepLayout
          JoltContacts.shapes / batch → JoltConsumer --flight-frames
          接受、回滚，或回到已授权的接触时刻
          更新账本、姿态、接触集合及物理事件
  FlightSession.publish           编码与发送，独立于步进计时
```

可从[基准计时](../src/the_orbit_game/game/flight_benchmark.py#L153)、[实时步进](../src/the_orbit_game/game/flight_world.py#L897)、[物理窗口](../src/the_orbit_game/game/flight_world.py#L724)、[数值会话](../src/the_orbit_game/maneuvers/session.py#L64)、[原生推进](../src/native/jolt_consumer/flight_core/flight_core.cpp#L915)和[Jolt 管道](../src/the_orbit_game/game/contacts.py#L31)逐层核对。

### 依赖实测与第一处改动

在 Windows 源码上扫描包内 `from`、`import` 和相对导入，包括函数内的条件导入。按模块去重并计入入口，不自动展开父包、运行时反射和原生符号。这是静态可达范围，不能代替隔离安装试验。

| 入口 | 可达 Python 模块 | 其中属于 game |
|---|---:|---:|
| `maneuvers.dynamics` | 5 | 0 |
| `game.flight_geometry` | 8 | 3 |
| `maneuvers.preview` | 34 | 15 |
| `streams.rail_dynamics` | 40 | 15 |
| `game.flight_world` | 60 | 26 |

五个数值模块是 `maneuvers/{model,plan_buffers,native,dynamics,session}.py`。再加入分组执行 `maneuvers/groups.py` 和 `streams/{rail_table,rail_gravity,rebound_gravity}.py`，得到一组 9 个可先保留原位置的模块。项目内有 51 个其他模块直接引用其中至少一个。大范围改包名会同时影响流、规划、原生绑定及旧测试。先在 `the_orbit_game.physics` 提供唯一对外入口，用安装清单显式包含这些私有依赖和必要的包初始化文件。

应优先切断以下三条依赖。

- [rail_dynamics.py](../src/the_orbit_game/streams/rail_dynamics.py#L7) → [native_maneuvers.py](../src/the_orbit_game/streams/native_maneuvers.py#L9) → `ManeuverService` → `preview` → 游戏。把创建模拟器、配置 Rail 和注册物体提取为接收显式数据的函数。现有流适配器负责读 argparse、处理旧账本和挂载服务。
- [flight_world.py](../src/the_orbit_game/game/flight_world.py#L16) → `flight_levels`、`FlightService`、`preview.restore`。把关卡编译留在游戏，世界接收物理描述。恢复函数下移，新旧入口共用一份实现。
- [preview.py](../src/the_orbit_game/maneuvers/preview.py#L334) → 远航采样、巡游停点、遭遇区间、结果筛选。由上层提供明确停点、采样请求与关注对象。筛选显示轨迹不能缩减接触参与者。迁移期间保留原预测进程和确认流程。

## 2. 建议的代码边界

```text
外部 Python 实验 ─────────────────────────────┐
                                               ▼
Godot → 现有 FlightSession → FlightWorld 适配器 → the_orbit_game.physics.World
共享流 → 相应生产者适配器 ─────────────────────┘     │
                                                      ├─ 数值会话 → flight_core → REBOUND
                                                      ├─ 几何与接触 → JoltConsumer
                                                      └─ 快照、状态列、已提交事件
```

共享流按支持的能力逐条接入。Godot、网关和 mod 系统都是使用者。引擎本身无需监听端口。每个世界只有一个写入者。研究脚本可在自己的进程内直接创建世界，不能凭一个对象 ID 获得正在运行的游戏世界的写权限。

| 拟建位置，相对 `src/the_orbit_game/physics/` | 接收或提取的职责 | 原处继续负责 |
|---|---|---|
| `__init__.py`、`spec.py` | 公开数据类型、单位、世界模式、能力和错误 | 关卡 JSON、旧协议字段翻译 |
| `assembly.py` | 从 [RailDrivenReboundRuntime](../src/the_orbit_game/streams/rail_dynamics.py#L18) 和 [attach_rail_flight](../src/the_orbit_game/streams/native_maneuvers.py#L49) 提取装配。另接收有限质量初值 | 选择关卡、船型、默认角色、UI 资源、命令行参数 |
| `world.py`、`roster.py` | 世界生命周期、稳定 ID、代际、物理版本、提交时钟、批量读写和粒子映射 | WebSocket、帧序号、客户端回执、时间倍率和追帧节奏 |
| `step.py` | 从 [FlightWorld._window](../src/the_orbit_game/game/flight_world.py#L724) 提取推进、接触检查、暂存与回退。保留原生快速滑行路径 | 关卡时长、任务结束、导航显示主星、巡游停靠策略 |
| `contacts.py`、`geometry.py` | 下移 [JoltContacts](../src/the_orbit_game/game/contacts.py) 和 [SweepLayout](../src/the_orbit_game/game/flight_geometry.py#L193)。由安装层传入已验证的可执行文件位置 | 游戏中碰撞提示、对接授权与任务后果 |
| `pose.py`、`mass.py` | 下移 [姿态状态](../src/the_orbit_game/game/flight_attitude.py#L97)、[质量与转动数值适配](../src/the_orbit_game/game/ship_native.py)及已批准的运动曲线求值 | 指向谁、怎样选姿态、自动拟合和按键操作 |
| `checkpoint.py` | 提取 [restore](../src/the_orbit_game/maneuvers/preview.py#L219) 和 [分支状态](../src/the_orbit_game/game/flight_world.py#L173)。按描述符打开或借用只读 Rail | 轨迹筛选、预测请求队列、任务约束、预览令牌 |

原模块可以临时转发到新实现。禁止引擎反过来导入旧的游戏适配器。第一阶段允许数值实现仍在 `maneuvers/`、`streams/` 私有模块内，后续保持兼容导入路径再逐步归并。迁移时尤其要检查跨进程快照中的类路径。

### 从关卡编译出纯数据

把 [deploy](../src/the_orbit_game/game/flight_levels.py#L456) 的结果在会话外分为物理输入和应用元数据。物理端接收世界与物体描述，不接收游戏元数据。

| 数据 | 字段与约束 |
|---|---|
| `WorldSpec` | 引力模式、相对初始秒、坐标轴、单位、引力常数来源、积分参数、软化参数、可选星历及覆盖、原点描述、步进策略、接触策略。绝对时间单独用流级 `time_basis` |
| `BodySpec[]` | 稳定 ID、动力学类型、位置和速度、引力质量、惯性质量、姿态和角速度、物理形状及局部偏置、可选质量分布和刚性组合。同一世界中的顺序显式固定 |
| `GameMetadata` | 名称、船型名、模型、颜色、关卡、角色、默认相机、教学目标、推荐策略、基准计分。由游戏保存并通过稳定 ID 关联 |

两种引力配置必须显式选择。全 N 体按给定质量构造 REBOUND 粒子，保留 [N_active 推断规则](../src/the_orbit_game/streams/rebound_gravity.py#L8)，禁止把非零小质量截为零。Rail 读取经过校验的来源、单位和覆盖范围，背景体只读，动态叠加物的引力质量为零。给 Rail 叠加物传入非零引力质量要明确拒绝。先不开放背景星历与全体反作用混算。

无 Rail 时不访问 `table.sample_dt`、星历截止时刻或参考锚点。零粒子分支在 [C++ 推进](../src/native/jolt_consumer/flight_core/flight_core.cpp#L841)与[空轨迹记录](../src/native/jolt_consumer/flight_core/flight_core.cpp#L941)已有基础。外围仍需处理 `ships[0]`、`len(bodies)` 作除数、零形状批次及无锚点重定位。只有 Rail 而没有动态粒子时仍须按时刻采样背景体并检查覆盖。

### 建议首版公开接口

下面的 Python 是拟议的使用示例，描述验收行为。用两个做匀速运动、彼此不提供引力的球验证接触时间，避免掺入关卡逻辑。

```python
from the_orbit_game.physics import World, WorldSpec, BodySpec

with World.create(WorldSpec(mode="nbody", units="SI", contacts="jolt")) as w:
    w.advance_to(1.0)
    a, b = w.spawn_many([
        BodySpec.sphere(id="a", radius_m=0.5, inertial_mass_kg=1.0,
                        gravity_mass_kg=0.0, position_m=(-2, 0, 0), velocity_m_s=(1, 0, 0)),
        BodySpec.sphere(id="b", radius_m=0.5, inertial_mass_kg=1.0,
                        gravity_mass_kg=0.0, position_m=(2, 0, 0), velocity_m_s=(-1, 0, 0)),
    ])
    start = w.checkpoint()
    with w.fork(start) as trial:
        trial.advance_to(2.75)
        hits = trial.events(after=0, kind="contact.begin")
        assert len(hits) == 1 and abs(hits[0].time_s - 2.5) < 1e-6
    assert w.time_s == 1.0
    w.remove_many([a, b])
    w.advance_to(3.0)
    assert w.state().rows.shape == (0, 6)
```

两球初始中心距 4 m，半径和 1 m，相对速率 2 m/s，在生成后 1.5 s 首次接触。此例的误差上限是拟议的匀速球验收值。无引力源的设置须显式走无加速度路径，校验 IAS15 误差估计策略。普通接触只发事件，无隐式弹开、合并或删除。

| 操作族 | 最小返回约定 |
|---|---|
| `create / close / capabilities` | 显式列出重力模式、接触、约束与预测能力。无依赖时只拒绝需要该能力的配置，已要求 Jolt 时不可静默关闭 |
| `spawn_many / remove_many` | 按请求顺序返回带世界标识和代际的句柄、目录版本、实际生效时刻。整批接受或拒绝 |
| `advance_to / step_ticks` | 返回实际已提交时刻、停因和新事件范围。后续窗口失败要报告此前已经成功的时刻，允许按预算暂停 |
| `state / sample / events` | 按 ID 和字段批量查询。位置速度为 FP64 的 `N×6` 数组，独立携带 ID 顺序、原点和版本。区分当前状态、已接受区间采样与未来预测 |
| `checkpoint / fork` | 仅在提交边界创建。分支有独立世界身份、写权限和事件序列，默认不继承外部授权 |
| `schedule_many / replace_at / cancel_at` | 接收带生效时间的物理输入，按指定边界接替或停止。仅世界所有者可写。游戏经 `preview / confirm / revise / abort` 授权后调用，研究分支不能覆盖游戏实况 |

首版不让第三方持有可写 `reb_simulation*`、Python `world.flight` 或原生指针。性能接口优先批量输入、按需取列和调用方缓冲区。默认快照结果归调用方，借用视图只允许在明确限定的生命周期内使用。

## 3. 让燃料彻底离开通用轨道与机动接口

### 哪些参数可以一次传入

| 调用者提供 | 引擎计算 | 适用边界 |
|---|---|---|
| 离散 `Δv` 或给定的 `a(t)` | 在事件时刻改变速度，或直接叠加规定的加速度 | 研究用的理想运动，默认不改变质量。不可将同一输入再按力除以质量 |
| `F(t)`、方向规则、恒定质量 | 按当前参考系和状态计算 `F/m` | 太阳光压等不消耗本体质量的外力，或恒质量近似 |
| `F(t)`、`m(t)`、可选质心和惯量描述 | 按求值时刻取得质量属性，计算加速度、几何与已有姿态响应 | 变质量推进、抛载、物资转移。质量变化本身不自动产生推力 |
| 油门、目标姿态、引擎型号、持续时间 | 先由游戏的推进扩展检查权限、资源和硬件，再转换为上述物理输入 | 受控游戏。不能通过直接下发加速度绕过资源、预览与确认 |

游戏中的推进扩展可以部署在服务端，和世界在同一进程中运行。研究用户可以在外部脚本里完成同样的参数生成，也可以完全不用推进扩展。前端可显示预计油量，已确认计划由世界持有完整的不可变输入。有效区间内无需客户端继续发包。若原会话策略要求断连时暂停或销毁，仍按原策略执行。

连续手动操控可按仿真时刻分段更新油门，客户端只在控制量变化时提交意图。自动控制器若依赖实时状态，应在仿真侧按声明的控制周期更新，或使用原生可批量求值的状态函数。给每段输入指定失效时刻和失效后的安全状态。预览遇到未知的未来输入时，应返回预测截止时刻或明确披露采用的假设。

### 一个可手算的验收算例

在无外场的惯性系中，物体初始惯性质量 1,000 kg，沿正 X 施加 1,000 N 的净推力，质量每秒减少 1 kg，持续 100 s。引擎接收的物理输入可表示为以下概念数据。

```json
{
  "body_id": "sample",
  "start_s": 0,
  "duration_s": 100,
  "direction": {"frame": "inertial", "unit": [1, 0, 0]},
  "force_N": [[0, 1000], [100, 1000]],
  "mass_kg": {"basis": "local_seconds", "coefficients": [1000, -1, 0]}
}
```

局部时间为 τ，系数从常数项起，`m(τ) = 1000 − τ`。100 秒后质量为 900 kg，速度增量为 `1000 × ln(1000/900) ≈ 105.360516 m/s`。如果只传初始加速度并维持不变，结果会是 100 m/s。下发完整参数只需一次，保持不同显示帧率下的仿真一致。终点后推力关闭，质量保持最后值。这个例子不要求任何一端知道减少的质量是什么。

### 如何保持千船性能与既有语义

1. **推进扩展编译一次。** 现有 [Plan](../src/native/jolt_consumer/flight_core/plan.h#L198) 从干质量、余量、比冲和节点算出前后质量。对固定比冲、分段线性推力，扩展先求 `vₑ = Isp × g₀`。一段内 `F(τ) = F₀ + kτ`，于是 `m(τ) = m₀ − (F₀τ + kτ²/2)/vₑ`。分段二次式就能精确表达这一模型。脉冲由扩展根据火箭方程算出质量跳变，通用调度只处理同一时刻的速度与质量跳变。保持资源不足时拒绝计划的既有行为。
2. **原生求值无副作用。** 把 [受力计算](../src/native/jolt_consumer/flight_core/flight_core.cpp#L185) 和同文件的 `the_orbit_game_fc_sample_thrust` 改为读取同一份 `ForceProgram` 与 `MassProfile`。预先存储分段系数、事件边界、方向规则和参考 ID。惯性方向可以预计算，RTN/VNB 方向仍按试探时刻的状态求值。IAS15 可以回退、重试和重复求值，不允许在这个回调中扣资源或跨语言逐船调用。保持旧运算次序的兼容表达优先于重排浮点公式。
3. **碰撞几何使用同一份质量描述。** 当前 [ship_dynamics.h](../src/native/jolt_consumer/flight_core/ship_dynamics.h#L18) 与 [flight_geometry.cpp](../src/native/jolt_consumer/flight_core/flight_geometry.cpp#L31) 会读燃料并调整质心、惯量和扫掠臂。可将各供给阶段预编译为固定部分的质量、质心、惯量和一份可变载荷的质量曲线、局部位置及单位质量惯量。用原生质量合成公式求值，保留阶段切换时刻。不可简单线性插值质心。对接组合用接触时刻的惯性质量，两艘船的引力质量仍按原模式处理。
4. **按实际提交的边界结算。** 引擎返回已接受的时间、输入版本和有序事件。用同一时刻的左值表示事件生效前的状态，右值表示成功生效后的状态。推进扩展据此提交资源记录，不以显示帧、网络到达时间或积分尝试次数扣减。计划修订从旧计划真实执行到的边界继承余额，失败的脉冲保留左值。预览、实况和恢复共享同一份已编译数据。独立保存扩展状态时将其版本与物理检查点绑定，避免恢复旧世界配上新账本。
5. **一个物体只有一份质量历史。** 允许多个外力叠加，只有世界所有者可以提交合成后的质量与惯量描述。相互冲突的质量写入、非有限系数、区间内质量非正、未覆盖时段或过期修订一律拒绝。多项式检查包含区间内极值。惯性质量变化不自动改写 REBOUND 引力源质量。对有限质量源的变质量与反冲模型需另作显式约定。

### 迁移顺序

先保留 `CraftInput`、现有计划和余额快速路径作为兼容实现。新增与燃料无关的物理输入格式和一组独立版本的原生入口，保留旧 ABI 的字段含义与内存布局。[PlanGeometry](../src/native/jolt_consumer/flight_core/plan.h#L123) 目前连几何校验都要求正比冲，需要将时间、方向、力曲线与推进资源校验分开。适配器负责将旧计划编译为物理输入，原计划 ID、节点 ID 和历史记录继续保留。

新旧实现先在两个独立测试世界里对照，避免在同一个实况世界重复施力。验证通过后，才把 [数值会话](../src/native/jolt_consumer/flight_core/maneuver_session.h#L108) 中的资源字段与 [Python 执行状态](../src/the_orbit_game/maneuvers/dynamics.py#L291) 迁到可选推进扩展。扩展缺席时，调用者可以创建普通物体并指定加速度或质量曲线，无须提供干质量、油量或比冲。

## 4. 保留物理窗口的提交语义

### 步进与回滚

一个显示帧、一次外部 `advance_to`、一个可回滚的物理窗口、IAS15 一次接受的内部积分步是四个不同的单位。外部调用可能跨越多个物理窗口。不能承诺最后一个窗口失败时撤销此前已提交的所有时间。

| 阶段 | 具体动作 |
|---|---|
| 准入 | 只在已提交边界处理写命令。校验世界、物体代际、目录与原点版本、输入修订和权限。同一时刻的相关方向读取同一左侧状态，再统一写速度 |
| 暂存 | 已同步的原生会话满足条件时沿用 `stage`。刚绑定、当期事件尚未同步或有特殊采样时沿用完整检查点回退。保留 [Session._accept](../src/the_orbit_game/maneuvers/session.py#L86) 对整批稳定推进的快速处理 |
| 推进 | 按输入边界推进 IAS15。采样网格包含已接受步、实时 tick 边界、Rail 节点、机动时刻、方向变化和几何要求的细分点。显示频率不能改变物理停点 |
| 接触 | 保留 [现有批量候选与精确查询](../src/the_orbit_game/game/flight_world.py#L567)。几何筛选只能排除确定为空的区间。Jolt 给出命中，完整读完响应和批次尾标。持续重叠只发一次开始事件，分离后重新允许触发 |
| 特殊边界 | 玩法预先提交带形状和允许范围的约束条件。仍按现有路径对可能锁定的接触回退、重走到命中时刻、复核再锁定。保留两成员 ID 与共用质心的粒子映射。普通接触不打断已确认输入 |
| 发布 | 物理窗口成功才发布余额变化、状态和事件。对接或变更原点按原次序更新相关版本。外部消费者只见完整已提交结果。原生批次内存不得随事件逃逸 |
| 失败 | Jolt 超时、响应截断或推进失败时丢弃本窗口暂存，恢复绑定、几何和账本，暂停并报告最后成功时刻。原生快速滑行已有成功前缀时保留它。无法可靠恢复则关闭该世界，禁止继续使用损坏状态 |

[当前实现](../src/the_orbit_game/game/flight_world.py#L837)在原生暂存结束后还会更新姿态、改变主星、执行锁定并发送事件。提取时要区分现有能回滚的区间和后置处理。先把主星切换、提示和玩家角色移到提交后的游戏适配器。涉及合并粒子等可能失败的物理操作，应预校验并为该特殊边界保留独立恢复点，增加后置失败注入测试。普通窗口不额外深拷贝整个世界。

### 增删物体

- 一份目录分开保存公开 ID、代际、REBOUND 粒子索引、输出行和形状所有者。现有 [对接锁定](../src/the_orbit_game/game/flight_world.py#L668) 会用一个粒子代表两个物体，不能把数组行号当作公开 ID。
- 首版只开放暂停或已提交边界上的普通动态物体增删。批量预校验所有引用，拒绝删除 Rail 背景体、活动约束成员、差分对、执行中或将来计划引用的物体。锚点移除先显式换锚，删除最后一个自由物体可回到无锚点状态。
- 在私有候选状态中完成增删，保留幸存者顺序。正确更新引力分区、引用索引、原生计划绑定、`NativeSampler`、几何映射、有效接触集合。仅在改变数值拓扑所需的边界重建积分器状态。不能用重新注册物体的方式补满燃料。
- 成功时统一更新目录版本，作废受影响的预览。客户端先得到新目录再得到同一时刻的完整状态，拒绝旧版本帧。当前 [FlightSession](../src/the_orbit_game/game/flight_session.py#L232) 将版本写为 1，[Godot](../src/frontend/godot/flight/stream.gd#L407) 以非空目录判定就绪，接回客户端时两端一起修改。
- 共享 Rail [按数量判断变化](../src/the_orbit_game/streams/rail_contacts.py#L32)，[原生接触协议](../src/native/jolt_consumer/JoltConsumer.cpp#L1380) 要求保留已有槽位。该适配器声明暂不支持删除，升级新目录协议后再开放。不能用重启接触进程掩盖幸存者的重复事件。

### 快照和独立试验

[FlightDynamics.snapshot](../src/the_orbit_game/maneuvers/dynamics.py#L524) 已保存积分器字节、执行与修订、受力标识和历史等。它只覆盖物理世界的一部分。[step_preview](../src/the_orbit_game/game/flight_world.py#L179) 还要复制姿态、原点、持续接触、锁定与控制状态。

- **窗口回退点**只在单个世界内部保留。复用原生暂存，避免高频序列化。
- **世界检查点**包含时间、tick 起点和计数、积分器状态、单位、质量与姿态程序、稳定目录和代际、原点、差分对、组合偏移、接触集合、版本和事件水位。另附已验证 Rail 描述符及输入模型版本。恢复时重新绑定函数指针和采样映射，分支独享可写状态和 Jolt 查询会话。
- **可交换实验描述**保存初值、单位、时间基准、坐标系、引力模式、星历摘要、求解参数、程序版本、输入序列与种子。当前 [FrozenSnapshot](../src/the_orbit_game/maneuvers/preview.py#L92) 使用 pickle，只用于可信进程内部。对外实验文件用校验过的显式数据格式。不能保证跨平台逐位一致，报告数值差异与容差。

## 5. 独立安装与原生库拆分

[现有安装器](../tools/runtime/install_payload.py#L245)复制完整 Python 包、前端、Godot 和示例。[项目打包配置](../pyproject.toml#L11)也发现整个包。即使 [现有无渲染基准](../tools/benchmarks/flight_stress.py#L109) 也创建 `FlightSession` 并编码 KIN1。因此需要分别验收可独立调用、可独立安装和可独立构建。

1. **共用构建，分开安装。** 保留 Windows 唯一根入口与现有 WSL 同步。同一次 Release 构建可额外组装只读 SDK，使用小范围正向文件清单、独立安装摘要、原子安装和清单校验。SDK 包括公开 Python 包、明确的私有依赖、NumPy 依赖声明、vendored REBOUND、原生物理库、Jolt 接触程序和许可证。保持 REBOUND 再 REBOUNDx 的既有分步安装顺序。不要把源码树、原始星历、用户数据或整套客户端打进 SDK。
2. **分开原生符号。** [当前 CMake](../src/native/jolt_consumer/flight_core/CMakeLists.txt#L13) 合编了拟合、Lambert、排序和显示。先保持完整应用的 ABI v1，在 [native.library](../src/the_orbit_game/maneuvers/native.py#L214) 将必需符号表和可选符号表分离。由同一源码构建精简配置，省略 `lambert.cpp`、`tradeoff.cpp`、`burn_fit.cpp`、`display_json.cpp` 等已无必需调用的单元。逐项检验依赖，避免只删除源文件导致加载失败。
3. **处理编译单元内部耦合。** [flight_core.cpp](../src/native/jolt_consumer/flight_core/flight_core.cpp#L1222) 直接包含 `burn_variation.h` 并定义显示函数，变分求解还访问内部上下文。先在编译期隔离这些可选实现。保留 [flight_coast.h](../src/native/jolt_consumer/flight_core/flight_coast.h#L35) 所需的轨迹填充与扫掠函数。精简配置使用明确能力清单，完整应用继续暴露旧入口。避免在同一进程给一个世界挂两份核心。
4. **保持数值环境。** [绑定层](../src/the_orbit_game/maneuvers/native.py#L217) 校验版本、结构布局和计划缓冲区，注册同一份已加载的 REBOUND 函数地址。保留私有诊断、轨迹、检查点、分组等所需符号及独立浮点编译选项。缺少必需能力时明确失败，禁止悄悄换到另一个积分器或 Python 慢路径。
5. **独立构建目标。** 为 SDK 使用仅覆盖相关源码、原生依赖、锁文件、工具和构建选项的身份。前端改动不能让相同物理载荷过期。要做到缺少 Node、Godot 和前端源码也能构建 SDK，后续需在原 [根入口](../the-orbit-game.ps1#L850) 及 [build 工具](../tools/build/dev.py#L1375) 内分离目标、工具链指纹和清单检查。保持默认游戏的完整构建、测试、安装和启动规则。当前没有该独立目标。

## 6. 实施批次与退出条件

| 批次 | 最小改动 | 通过条件 |
|---|---|---|
| 0　冻结对照 | 从同一份 `deploy` 输出构造纯数值输入，保存初态、计划、采样边界、Rail 摘要、版本和基准报告。测试使用仓库内已有样例，生成物留在受管临时目录 | 可在不改游戏逻辑的情况下重复对照旧路径。逐项能解释测试的负载 |
| 1　提取装配 | 新增 `physics/spec.py`、`assembly.py`、`world.py`、公开入口及窄范围测试。只接入固定目录、空世界、有限质量 N 体、只读 Rail 和无接触的步进采样 | 不导入游戏或网络即可推进。与旧实现的相同输入对照通过。明确拒绝尚未支持的接触配置 |
| 2　提取物理窗口 | 下移检查点、扫掠、Jolt 和姿态质量求值。接入可增删的目录和分支。让 `FlightWorld` 委托同一实现，保留旧游戏命令和原生推进适配 | 两球、删到零、跨步接触、失败回滚、千船基准与旧游戏通过。禁止同时运行两个实况积分器 |
| 3　移出燃料 | 增加通用物理输入，旧计划经推进扩展编译。迁出游戏船型、比冲与资源结算，保留原先的预览、确认、修订与节点 ID | 无推进扩展可运行恒质量和变质量算例。装回扩展后，脉冲、连续变推力、跨舱、修订、耗尽拒绝、恢复与回滚一致 |
| 4　隔离安装 | 由根构建额外生成 SDK，先复用完整原生库验证 Python 隔离，再改为精简库和独立清单 | 缺少游戏包、关卡、UI、规划库时同样能运行三项任务。源码与正式游戏安装均不能作为兜底导入路径 |
| 5　独立构建和开放扩展 | 在相同根入口下分离构建依赖，再逐步接入共享流和可选游戏包 | SDK 构建不依赖 Node 或 Godot。默认游戏的完整验收仍通过。无包 Godot 宿主另外验收 |

### 第一批代码应怎样落地

1. 新增 `tests/contract/test_physics_imports.py`。在独立子进程中阻止导入 `game`、`operator`、`gateway`、`maneuvers.service`、`maneuvers.preview` 和原来的流式装配器。除了导入，实际执行创建、推进、采样与关闭，覆盖条件导入。
2. 在 `assembly.py` 中先提取 `make_nbody(spec)`、`make_rail(spec, table)` 两个内部函数。两者均返回一个拥有模拟器、数值上下文、`FlightDynamics` 和采样映射的对象。禁止把旧的 `args._maneuver_service` 或假 `FlightService` 注入新入口。旧生产者在自身边界适配已有参数。
3. 新增 `tests/integration/test_physics_world.py`。覆盖空态 `(0,6)`、纯 Rail、惯性系平移、有限质量二体与三体、混排小质量源、星历到期、创建中途出错和多次关闭。对照相同 IAS15 停点，不能把 UI 刷新频率当作积分步长。
4. 首批保持现有 CLI、Godot、协议、原生 ABI 和仓库目录约定。未达到第 2 批验收前，不将真实千船会话默认切给新入口。每次切换时只允许一个物理所有者，失败时在下一次建世界前选择旧适配器。

### 正确性与性能验收矩阵

| 负载 | 复用的证据或测试 | 新增对照 |
|---|---|---|
| 空世界和两球 | [Jolt 失败与重试](../tests/integration/test_flight_world.py#L568) | 过零、删中间槽、重用 ID 拒绝旧代际、错误目录版本、分支不污染原世界、批次中途失败不漏事件 |
| 有限质量 N 体 | [引力源与存档分区](../tests/unit/test_rebound_gravity.py#L52)、`many_body_100.bin` | 解析二体与三体独立对照。仅在封闭、无外力的适用系统评估能量和动量漂移。记录实际非零引力源数量 |
| 变质量与修订 | [运行中换版](../tests/integration/test_maneuver_runtime.py#L298)、[同时脉冲](../tests/unit/test_maneuver_session.py#L98)、[中途恢复](../tests/native/test_maneuver_frames.py#L34) | 第 3 节解析例、推力曲线折点、质量跳变左右侧、试探步重算不多扣、不同显示频率及无显示结果一致 |
| 千船短测 | [无渲染服务端对照](build-test.md#其他飞行诊断)、[双舱解析核对](../tools/benchmarks/flight_stress.py#L87) | 同推力 12,000 N 和独立推力 `11000 + 2i` N 分开。点火后预热 20 步、实测 120 步，不等待墙钟。对照 FP64 状态、燃料和质心摘要，燃料误差 ≤ 1e−8 kg，双舱质心误差 ≤ 1e−11 m |
| 千船完整实况 | [完整预览与确认](../tests/integration/test_flight_benchmark.py#L111)、[Godot 持续燃烧](build-test.md#godot-1000-船持续燃烧) | 304 仿真秒、6,080 个时钟步、6,000 个推进步，确认前世界不变，所有船都完成，停机时刻与事件序列一致 |
| 真实接触与密集候选 | [两千船单对交会](../tests/integration/test_flight_benchmark.py#L190)、[窗口回退](../tests/integration/test_flight_world.py#L266)、[近距精度](../tests/integration/test_flight_precision.py) | 保留锁定与预览的原有时间差判据。另设多对同时接触，逐步提高候选密度，核对首次命中、持续重叠、分离再入、最后一批失败回退 |
| 隔离安装 | [现有清单验证](../tests/contract/test_runtime_payload_manifest.py)、[输入摘要](../tests/contract/test_source_digest.py) | 空工作目录、隔离解释器、只加入已验证 SDK 和声明依赖。检查模块和动态库实际来源、无源码搜索路径、无应用环境变量兜底。缺库、篡改、路径含空格及 Unicode 都要测试 |

**性能分三层测。** 第一层只调用 SDK，分列初始化、步进、检查点、IAS15、采样、Jolt 和批量读状态。第二层复用原有无渲染会话，另计 KIN1 编码、总 tick 及循环外快照。第三层保留 Godot 窗口，记录绘制帧间隔、设备、分辨率、实时率和积压。另记峰值内存、首次启动、分支复制与关闭后的存活资源。不要用一种负载替另一种负载作结论。

同机、同工具链、同配置、相同物理初值和物理停点，新旧 Release 交替运行。先重复旧版估计波动，再比较多轮配对的 p50、p95、p99、最大值、超过 50 ms 的次数和物理步数。短测 p99 只作提示。相同数值路径先比摘要，有差异时定位首个分歧窗口并报告绝对误差。跨平台或有意修改求值顺序时按物理容差复核。性能改进不能抵消正确性失败。

**实施时的项目验收。** 每批代码按 [AGENTS.md](../AGENTS.md) 和 [构建测试合同](build-test.md) 从 Windows 根入口完成 `doctor`、`build -Config Release`、`test -Config Release`。涉及运行编排时补充 `start -NoBrowser`、Ctrl+C 和幂等 `stop`。独立 SDK 用例为新增验证，既有 Godot、Playwright、Jolt TCP、原生机动验收全部保留。本文只记录调研设计，没有运行这些项目检查。
