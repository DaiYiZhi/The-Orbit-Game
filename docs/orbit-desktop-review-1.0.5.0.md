# The Orbit Game 1.0.5.0 桌面代码审查

**审查基线**　`5ce59ee82ec5ff95488bc16e08a31fe1e47238a0`，参照 `adbab1b..5ce59ee` 的累计改动。版本组合为 [OrbitGame 1.0.5.0、OrbitCombat 2.1.0、OrbitEngine 1.0.3.0、OrbitViewer 0.10.0](../engine%20src/docs/desktop.md#L3)。源码行号以该提交为准。

[弹丸云显示](#弹丸云显示) · [战斗与机动](#战斗与机动) · [OrbitEngine](#orbitengine) · [服务端与传输](#服务端与传输) · [OrbitViewer](#orbitviewer) · [修复顺序与复核方法](#修复顺序与复核方法)

## 结论与范围

**弹云跟踪优先查形状更新、视图原点和时间同步。** 近距离每隔一段时间突然扩散，首先看散布列是否随显示时钟更新。飞远后放大，云心稳而内部散点颤动，首先看局部偏移加入大坐标的顺序。整团走停或前跳，先看快照年龄、外推限幅和同一时刻重复发布。三种机制可以同时出现。

**千船性能优先查无效计算。** 默认 NBody 在引力源混排时可能从约两千对退化到五十万对。火控一次批处理可以采样 32,768 行动态状态，实际只读 512 行。两者是特定输入下的工作量推算，不能直接换算成帧率提升。

**正确性优先处理控制权交接、事件时序和请求回执。** 无人机自动点火结束后可能无法手动规划。同一战斗周期中，较晚的碰撞可能抹掉较早的受弹。等待帧确认期间重发普通命令，可能出现同号先失败后成功。

### 证据怎么读

- **源码**表示能从当前分支、数据结构或调用顺序直接确定的行为。**推算**给出明确前提下的量级。**风险**表示仍需结合实际场景判断的后果。
- **既有观察**来自本次审查早段已经完成的诊断，仅支持所列情形。后续按要求只读代码，编写本文时没有构建或运行测试。没有实机画面、逐帧采样或完整千船交战性能剖析，不能据此认定抖动的唯一原因或各项耗时占比。
- 下文的改法和复核场景供后续实现参考。本文未修改源码，也未批准新增协议或平台 API。评审沿关键路径展开，未逐行覆盖全部仓库。
- 编号沿用两轮评审。`P1-01` 至 `P2-04` 对应显示问题，`PERF` 对应性能，`E` 和 `V` 对应平台审查。跨层问题按调用链合并，避免将同一开销重复计入。

### 运行路径与状态归属

| 层 | 主要职责与入口 | 影响范围 |
|---|---|---|
| 桌面装配 | [profile.json](../engine%20src/profile.json#L1) 选择应用和控制器。[启动器](../engine%20src/viewer/launcher/main.cpp#L485) 装配本地服务和 Godot 客户端 | 默认组合加载 OrbitGame、sunlight、attitude |
| OrbitEngine | [Server](../engine%20src/server/main.cpp#L225) 驱动时钟与回执，[Host](../engine%20src/host/host.cpp#L243) 调度控制器，[World](../engine%20src/native/world.cpp#L385) 管理推进、边界、回滚和事件 | 轨道由 REBOUND IAS15 推进，支持 NBody 和 Rail，物理接触由 Jolt 判定 |
| OrbitGame | [应用](../engine%20src/mods/orbit_game/backend/application.cpp#L952) 管理飞行和玩法命令，[Planner](../engine%20src/mods/orbit_game/backend/plans.cpp#L685) 管理机动复核与燃料账本，[Forecast](../engine%20src/mods/orbit_game/backend/forecast.cpp#L63) 使用隔离预测世界 | 正式游戏，另用 OrbitPlanner 和 OrbitConstraints 提供规划与约束算法 |
| OrbitCombat | [FlightAddon](../engine%20src/mods/orbit_game/backend/flight_addon.hpp#L158) 在飞行推进中分段通知战斗扩展。[Battle](../engine%20src/mods/orbit_combat/backend/battle.cpp#L222) 管理交战、弹药和伤害 | 可选扩展，主世界时钟仍归飞行应用 |
| OrbitViewer | [连接宿主](../engine%20src/viewer/frontend/host.gd#L278) 负责消息、帧校验、订阅和面板生命周期。[通用视口](../engine%20src/viewer/frontend/view/viewport.gd#L504) 负责默认绘制 | 正式游戏共用连接与解码。[OrbitGame 挂载时](../engine%20src/mods/orbit_game/frontend/main.gd#L96) 隐藏通用视口并停用其常规处理，飞行星图另行绘制 |

## 弹丸云显示

| 目视表现 | 优先定位 | 怎样区分 |
|---|---|---|
| 云心平滑，散点和轮廓成批向外跳 | P1-02 散布列 | 观察跳变是否与 `packet_time_s` 更新同步 |
| 远离载舰后，放大时局部散点细碎抖动 | P1-01 投影精度 | 固定局部结构与视野，只增大相对载舰的平移量 |
| 整团停住再追上，或发射前短暂出现在炮口后 | P1-03 时间采样 | 对照 `display_clock`、`packet_time_s`、`created_s` 和实际外推量 |
| 舰船与云一起跳，尤其在操作时 | V02 同时刻新帧 | 对照命令回执、帧序和仿真时间是否真的前进 |
| 屏幕或天体边缘整团闪灭 | P2-04 裁剪 | 将云心移出屏幕，保留一部分轮廓在画面内 |

### P1-02　云心有外推，散布形状只有离散快照

[战斗周期](../engine%20src/mods/orbit_combat/backend/battle.hpp#L13) 为 0.25 仿真秒。[C++ 遥测](../engine%20src/mods/orbit_combat/backend/telemetry.cpp#L37) 输出当前 `cloud_m` 三列。[前端](../engine%20src/mods/orbit_combat/frontend/map.gd#L99) 用速度外推云心，[绘制](../engine%20src/mods/orbit_combat/frontend/map.gd#L349) 却直接用最新矩阵乘固定样本。即使每帧都重画，两次战斗快照之间形状也保持不变。[示意点随机种子](../engine%20src/mods/orbit_combat/frontend/map.gd#L21) 固定为 1073，未见逐帧重抽样。

**推算。** [line 炮塔](../engine%20src/mods/orbit_combat/assets/ships/line.json#L47) 初速 6,200 m/s，水平散布 2.6 mrad。发射初期按小角度和直线近似，一倍标准差每个战斗周期增长约 `6200 × 0.0026 × 0.25 = 4.03 m`。扩张方向平行画面、焦平面视野高 100 m、画布高 1,080 px 时，相当于约 43.5 px。该数字描述轮廓尺度变化，云心可以完全稳定。

**改法。** OrbitCombat 已经保存[六条正负扰动轨道的完整状态](../engine%20src/mods/orbit_combat/backend/dispersion.cpp#L22)。沿用三对位置半差，同时提供速度半差。以两个已提交快照的时间差为步长，在同一显示时刻对云心和三列分别做 Hermite 插值。保持相同发射误差样本及遮挡记录，避免对跳变的主轴角度直接插值。先在包内处理，保留缺少速度列时的兼容路径。

### P1-01　发射舰附近完成第一次重定位，远距离局部偏移仍过早进入 FP32

[状态类型](../engine%20src/include/orbit/engine.hpp#L16)、[散布半差](../engine%20src/mods/orbit_combat/backend/dispersion.cpp#L29) 和 [JSON 数字输出](../engine%20src/mods/orbit_combat/backend/json.hpp#L33) 均使用 double。精度风险出现于 [project](../engine%20src/mods/orbit_game/frontend/flight_addon.gd#L328)、[跟踪偏移](../engine%20src/mods/orbit_game/frontend/flight_addon.gd#L349) 和 [camera_position](../engine%20src/mods/orbit_game/frontend/classic/chart.gd#L179) 之间。

当前顺序可简化为 `(Vector3(云心 − 发射舰) + 局部偏移) − Vector3(焦点 − 发射舰)`。两次减发射舰都先用双精度，但标准单精度 Vector3 在消去跟踪大位移前已经吸收了小偏移。跟踪云心时两个大数可能恰好抵消，云内细节却已经量化。

| 单个相对坐标分量 | 附近 FP32 相邻可表示数间隔 | 上述视野下的像素间隔 |
|---:|---:|---:|
| 100 km | 0.0078125 m | 0.084 px |
| 1,000 km | 0.0625 m | 0.675 px |
| 10,000 km | 1 m | 10.8 px |
| 100,000 km | 8 m | 86.4 px |

表中是数值间隔，实际误差还取决于分量、角度、深度和缩放。OrbitGame 应保留当前显示时刻的 FP64 焦点，先算 `云心 − 实际焦点`，再加局部偏移并转换为近相机坐标。星图、扩展投影、标记、拾取及遮挡共用同一变换，避免重复扣除 pivot。遵守[跟踪接口](../engine%20src/mods/orbit_combat/interfaces.md#L133)，载舰仍可作为逻辑锚点。

### P1-03　舰船和弹群对同一个显示时刻采用不同的采样方法

[舰船显示队列](../engine%20src/mods/orbit_game/frontend/classic/motion.gd#L52) 在已收到的样本间插值。[战斗面板](../engine%20src/mods/orbit_combat/frontend/main.gd#L795) 在运行时收到快照才尝试查询，最短间隔 90 ms，另受未完成请求限制。[弹群](../engine%20src/mods/orbit_combat/frontend/map.gd#L97) 只有最新位置和速度，使用 `clamp(display_clock − packet_time_s, −1, 0.25)`。

显示时钟领先超过 0.25 仿真秒时外推会停止，新包抵达后位置会修正。显示时钟落后时，当前实现还可能把新弹群画到 `created_s` 之前。恒定加速度 9 m/s² 下，线性外推 0.25 秒的单体位置误差约 0.28 m，相机共同运动会改变可见偏差。

**改法。** 按会话、目录、演习和弹群 ID 保留有界短历史。相机、标记、弹群形状和成员位置在统一时刻取值。创建前不绘制，分裂按稳定成员 ID 交接，消失或切场景时失效。超出缓冲后限制外推并明确过期状态。显示数据不写回实况。

### P2-04　云心出屏或一个轮廓点被遮挡时整团消失

[projectile](../engine%20src/mods/orbit_combat/frontend/map.gd#L324) 在中心不在屏内时直接返回。[ellipse](../engine%20src/mods/orbit_combat/frontend/map.gd#L174) 只要遇到一个不可投影的顶点也会整条返回。先以保守投影范围筛选整团，再对跨边缘、近裁剪面、遮挡边界的轮廓分段绘制。不要连接被遮挡部分两端。

### PERF-05　逐点跨脚本投影重复取原点和查遮挡

[弹云绘制](../engine%20src/mods/orbit_combat/frontend/map.gd#L350) 的每个点经扩展回调进入 [chart.anchor](../engine%20src/mods/orbit_game/frontend/classic/chart.gd#L224)，再由 [visible_point](../engine%20src/mods/orbit_game/frontend/classic/chart.gd#L196) 扫描遮挡物。若 384 团都可见且超过绘制阈值，选中一团并显示全部样本，单帧仅弹云最多约 `384 × (1 + 49) + 49 + 384 = 19,633` 次投影。实际数量受裁剪、大小和遮挡影响。

先缓存单位圆、按屏幕尺寸调整分段、整团粗裁剪和批量绘点。若扩展边界仍为瓶颈，再评估在 OrbitGame 的飞行扩展契约中增加批量投影，保持当前逐点投影及可见性语义。

## 战斗与机动

### B01　无人机自动点火结束后，手动机动仍可能被拒绝

**既有观察。** 对同一架无人机，在首次自动点火前切手动，0.1 m/s 的机动能通过复核。自动点火结束后切手动，同样的复核失败，结束演习后仍失败。这个差异与旧质量输入仍在调度表中的路径一致。

[自动驾驶](../engine%20src/mods/orbit_combat/backend/missiles.cpp#L485) 通过 `orbit_combat/drone` 写入含质量曲线的推进段。[切换任务](../engine%20src/mods/orbit_combat/backend/orders.cpp#L106) 只检查当前推进段是否结束。[普通规划器](../engine%20src/mods/orbit_game/backend/plans.cpp#L238) 通过 `orbit_game/maneuver` 替换未来后缀。[Schedule::trim](../engine%20src/native/program.cpp#L237) 保留其他通道与已完成输入，[质量校验](../engine%20src/native/program.cpp#L149) 则要求整个保留历史使用首条记录的通道，两个时段完全不重叠也可能报 `Conflicting mass channel owners`。[过期记录清理](../engine%20src/native/world.cpp#L401) 依赖非空的控制来源更新列表，被动滑行不能保证发生清理。

**建议先确定交接契约。** 由飞行应用在确认边界核准控制权，以实际质量结清过去的推进段，保留执行记录、燃料消耗和其他仍有效输入。若需要平台支持，用单个动态体、两个不重叠质量区间独立说明缺口。同时保留同区间多写入者拒绝、执行历史不可修改、人工机动需复核和确认等约束。不要简单删除所有权校验。

### B02　同一周期中，较晚的主世界碰撞可能抹掉较早的受弹

[Battle::observe](../engine%20src/mods/orbit_combat/backend/battle.cpp#L222) 收到主世界 `contact.begin` 后立即扣空受撞舰船的 HP，非战斗边界也如此。到边界时，[fly_packets](../engine%20src/mods/orbit_combat/backend/fire.cpp#L405) 回算整个周期，建表只纳入此时仍然存活的舰船。[弹道事件归并](../engine%20src/mods/orbit_combat/backend/fire.cpp#L500) 已排序统计受弹和弹道世界的 Jolt 接触，缺少主世界那批接触。

例如弹云在周期内第 0.10 秒经过前舰 A，第 0.15 秒经过后舰 B，A 在第 0.20 秒与另一舰相撞。第 0.25 秒回算时 A 已被排除，可能改变 B 所受遮挡、伤害和击杀归属。此例是按代码推演的时序。

**建议。** OrbitCombat 保存周期起点的有效目标和带时间戳的接触，按同一时间线归并，明确同刻顺序及去重。非边界已接收的接触不得丢失或重复扣血。物理碰撞仍由 Jolt 确认，概率受弹保持战斗包语义。

### B03　自由射向用预测终点代替有效交会时刻

[手动方向分支](../engine%20src/mods/orbit_combat/backend/telemetry.cpp#L170) 直接采用用户输入的预测时长作为飞行时间，再在终点做[垂直于相对速度的投影](../engine%20src/mods/orbit_combat/backend/dispersion.cpp#L65)。相对运动方向上的距离在二维投影中消失，背离目标的弹道也可能得到接近满值的命中期望。[实况受弹](../engine%20src/mods/orbit_combat/backend/fire.cpp#L476) 有区间内最近通过时刻检查。

先沿预测轨迹找有效的最近通过区间，再于相应时刻计算散布。区分可画出弹道、炮塔能够指向、存在交会机会三个结果。曲线弹道可能先远离再接近，不宜只用起点速度符号排除整条轨迹。

### PERF-01　火控批量积分后采样整个时间与物体组合

[每个散布任务](../engine%20src/mods/orbit_combat/backend/dispersion.cpp#L119) 包括六条扰动、中心和目标共八行。[propagate](../engine%20src/mods/orbit_combat/backend/intercept.cpp#L57) 将时间跨度相近的任务合批，调用 `branch.sample(times)` 后每个时刻仅取本任务的连续行。[Kernel::sample](../engine%20src/native/kernel.cpp#L605) 在每个时刻求全部动态体，[World::sample](../engine%20src/native/world.cpp#L602) 又把扁平结果复制成按时刻分组的数组。

| 同一批满足时长限制的 64 个任务 | 动态状态行数 |
|---|---:|
| 实际消费 | 64 × 8 = 512 |
| 采样生成 | 64 × 512 = 32,768 |
| 未消费 | 32,256，约 98.44% |

64 倍只描述动态行采样量。积分步数、背景天体和总耗时另计。包内可先合并完全相同的请求时刻。不同时间只读不同槽位的需求与 E05 相同，公共层提案合并评估。

### PERF-02　炮弹云满额后仍重复求完整火控解

[调度](../engine%20src/mods/orbit_combat/backend/battle.cpp#L164) 对 `economy` 有 48 艘预算，手动单轮和持续射击可超出此预算。[aim_guns](../engine%20src/mods/orbit_combat/backend/fire.cpp#L23) 先算拦截、多体修正、散布和命中期望，[fire_gun](../engine%20src/mods/orbit_combat/backend/fire.cpp#L103) 才检查 384 团上限。多个炮塔可重复扫描 `packets`，饱和分支也未推进 `next_shot`。弹云的预计抵达时间归零后仍可继续飞行，饱和可能跨多个周期持续。

每周期维护一次剩余名额，发射时按原调度顺序扣减。满额时保留必要的转向、装填和选中对象遥测，跳过无效的发射预测。不可简单删除越过原目标的弹云，它仍可能遮挡或命中其他物体。

### PERF-03　弹道世界和接触探针反复重建

[弹道推进](../engine%20src/mods/orbit_combat/backend/fire.cpp#L372) 每个有在途负载的战斗周期构造临时 World。384 团炮弹对应 `384 × 7 = 2,688` 个动态积分粒子，另有导弹、破片和背景体。[接触路径](../engine%20src/mods/orbit_combat/backend/fire.cpp#L187) 先移除旧探针，再添加新探针。两批均非空时，[World::edit](../engine%20src/native/world.cpp#L226) 会两次复制代际表、重建 Physical。临时探针使用不断递增的弹号，历史代际表的大小也可能超过当前在途数量。

优先在临时查询世界中复用有限槽位，单独维护真实弹号和代际的映射。再评估一次性替换探针和弹道世界复用。保持主世界句柄检查、接触起止和 IAS15 历史正确。[Rail 已有已验证映射复用](../engine%20src/native/rail.cpp#L255)，不能据此认定每周期都重读完整星历或重启 Jolt 进程。

### PERF-04　同周期无人机逐架提交整个调度事务

[战斗循环](../engine%20src/mods/orbit_combat/backend/battle.cpp#L97) 对每架需要修正的无人机调用 [drone_pilot](../engine%20src/mods/orbit_combat/backend/missiles.cpp#L485)，每次单独调用 `schedule_many`。[合并调度表](../engine%20src/native/world.cpp#L500) 后还要[重新校验、构造区间和保存积分器](../engine%20src/native/world.cpp#L208)。同周期 64 架需要修正时，最多重复 64 次。

OrbitCombat 可以沿用[现有批量接口](../engine%20src/docs/host.md#L86)，收齐同一通道、同一观测帧的输入后一次提交，成功后再统一更新推进结束时刻和相关任务状态。失败时不得残留部分舰船已点火、另一部分仅更新了内部计时的状态。

### PERF-06　状态查询重复传输相同的弹群快照

[status](../engine%20src/mods/orbit_combat/backend/telemetry.cpp#L88) 支持舰船名册差量，但每次仍生成完整弹群和破片列表。[扩展收到回复](../engine%20src/mods/orbit_game/frontend/flight_addon.gd#L184) 后深复制，[图层](../engine%20src/mods/orbit_combat/frontend/map.gd#L72) 再重建弹群及成员索引。1 倍速下，90 ms 的查询最短间隔小于 250 ms 的战斗周期，可能多次拿到相同弹道。

[现有契约](../engine%20src/mods/orbit_combat/interfaces.md#L109) 只对名册增量化。若增加弹群版本，需协商新字段、保留全量回退和独立事件游标。即使物理时刻相同，选中弹号改变时也应补发对应遮挡明细。先衡量重复快照占比，再决定是否值得启用二进制查询块。

## OrbitEngine

### E01　默认 NBody 的引力开销受物体添加顺序影响

[Kernel 构造](../engine%20src/native/kernel.cpp#L453) 只有在全部正引力质量物体构成连续前缀时才设置 `N_active`。零质量船后面再追加一个有引力的物体，`prefix` 会变为 false。[REBOUND 默认值](../third_party/rebound/src/rebound.c#L517) 为 −1，[BASIC 串行循环](../third_party/rebound/src/gravity.c#L159) 此时将全部粒子作为活跃体配对。此项针对默认 NBody，不适用于 Rail。

| 物体组成 | 正质量源在前，每次求值配对数 | 混排，每次求值配对数 |
|---|---:|---:|
| 2 个引力源和 100 艘船 | 201 | 5,151 |
| 2 个引力源和 1,000 艘船 | 2,001 | 501,501 |
| 2 个引力源和 4,000 艘船 | 8,001 | 8,006,001 |

前者为 `1 + 2N`，后者为 `(N + 2)(N + 1) / 2`，N 为零引力质量飞船数。另有数值风险，零软化时两个同位置的零引力质量粒子在全配对循环中可能形成无穷大乘零。两船之间原本无需计算引力。

**建议。** 在保持[公开混排顺序](../engine%20src/README.md#L57)和任意微小正质量源的前提下，研究紧凑的有序引力源索引。不能在第一个零质量处截断，也不能让内部排列改变公开行号、句柄、输入目标和分支恢复结果。

### E02　每个物理窗口都用完整存档格式建立回滚副本

[World::advance](../engine%20src/native/world.cpp#L394) 在窗口开始调用 [Kernel::save](../engine%20src/native/kernel.cpp#L630)。[REBOUND 存档入口](../third_party/rebound/src/output.c#L483) 从空缓冲区开始，通过[反复扩容和复制](../third_party/rebound/src/output.c#L206) 写入字段、粒子和 IAS15 历史。

按[已分配的 IAS15 数组](../third_party/rebound/src/integrator_ias15.c#L166)及[序列化字段](../third_party/rebound/src/output.c#L117)计算，七个普通数组加六组七列数组，长度均为 3N。仅这部分约为 `(7 + 6 × 7) × 3 × 8 = 1,176` 字节/动态粒子。1,000 粒子约 1.176 MB/次，若每秒建立 20 次为 23.52 MB/s。4,096 粒子对应约 96.34 MB/s。实际窗口数、数组重置和扩容会改变结果，以上是负载推算。

**建议。** 先复用窗口级回滚缓冲区，再评估专用内存映像。外部持有的检查点必须不可变，不能复用仍被预测分支引用的内存。窗口失败必须连同积分历史、控制器和接触集合一起回滚，保留已提交的成功前缀。

### E03　Windows 恢复非空积分器快照要经过临时文件

[recovery_stream](../engine%20src/native/kernel.cpp#L139) 在 Windows 创建临时文件，执行写入、刷新、定位和 [reb_input_fields](../engine%20src/native/kernel.cpp#L175) 读取。Linux 使用 `fmemopen`。这条路径影响使用非空快照的分支恢复和失败恢复。常规窗口保存仍在内存中，临时文件也可能由系统缓存，无法由此推断每次都写物理磁盘。

可评估让同一字段读取逻辑消费受边界检查的内存数据，保留警告、损坏检查和版本约束。Windows 原生和 Linux 应分别观察分支恢复耗时和临时文件操作。

### E04　单个偏心旋转体可拉高全舰队接触采样频率

[旋转轨迹节点](../engine%20src/native/rotation.cpp#L314) 与[运动学旋转细分](../engine%20src/native/contact.cpp#L479) 汇入[公共扫掠网格](../engine%20src/native/world.cpp#L281)。在启用接触、无法提前排除窗口时，所有入网时刻都会触发整组状态和质量采样。

例如一个偏心碰撞球以 30°/s 匀速转动，每 0.1° 细分，一秒约 300 段。若窗口覆盖一秒、世界宽度 1,000 行，约 301,000 行位置速度，单这部分约 14.45 MB。其他旋转物体的时间节点、IAS15 端点和 Rail 节点可能进一步增加工作量。

先以保守扫掠范围组织候选，让真正需要旋转细分的对象共享相应时间段。不能依据距离近似直接产生接触，也不能漏掉高速穿越、切触、持续重叠、分离再接触等 Jolt 应判定的情况。

### E05　指定接触对象后仍先采样全世界

[ContactQuery](../engine%20src/include/orbit/engine.hpp#L25) 能限定一个动态体和指定对手，[Geometry](../engine%20src/native/contact.cpp#L381) 也据此筛选形状。但进入 [Geometry::sweep](../engine%20src/native/world.cpp#L316) 前，调用方已生成全部物体的轨迹和质量。对大世界中少量目标的查询，这些多余状态不会送到最终判定。已被 Rail 净空检查排除的整个窗口不承担这段成本。

**与 PERF-01 共用的能力候选。** 现有 [World::sample](../engine%20src/include/orbit/engine.hpp#L193) 只接收时间列表。可先在物理内核内部按时刻和有效槽位范围取样，明确越界、重复、排序和窗口覆盖语义。只有在独立测量证明收益后，再评估是否向 SDK 增加选择性读取。继续保留完整积分状态、原始采样接口和脉冲左右极限。

### E06　可选引力后端仍反复遍历零质量来源

[Direct 标量与 AVX2](../engine%20src/native/gravity.cpp#L31)、[CUDA](../engine%20src/native/gravity_cuda.cpp#L135) 和 [OpenCL](../engine%20src/native/gravity_opencl.cpp#L139) 都在来源循环内判断零质量。4,096 个目标、16 个正质量源时，标量目标与来源组合空间为 16,777,216，紧凑来源表只需 65,536。256 倍描述索引组合数，现有实现已跳过零质量来源的部分算术。

[CUDA](../engine%20src/native/gravity_cuda.cpp#L206) 和 [OpenCL](../engine%20src/native/gravity_opencl.cpp#L185) 每次求值还有上传、执行、下载。先评估保序来源表，分别观察来源稀疏与全有质量两类世界。GPU 数据传输与内核时间应分开，回滚时不能有异步操作继续借用已释放的内存。

### E07　旋转路径有大量小分配，长窗口还会耗尽共享步数

[Rotation::advance](../engine%20src/native/rotation.cpp#L218) 先为每个动态旋转物体建立带初始节点的 [Path](../engine%20src/native/rotation.hpp#L47)，再跳过无载荷且静止的物体。大量静止舰船仍会有逐体节点分配。可内嵌静止状态，动态节点采用窗口内连续存储。

**另有推进失败风险。** [角步上限](../engine%20src/native/rotation.cpp#L11) 约 0.1°，[一百万步计数器](../engine%20src/native/rotation.cpp#L243) 由整个窗口共享。[长 Rail 场景](../engine%20src/mods/orbit_game/backend/scenes.cpp#L838) 可配置 21,600 秒窗口，[被动推进](../engine%20src/mods/orbit_game/backend/flight_clock.hpp#L13) 在没有更早停点时可请求整窗。若实际旋转窗口覆盖六小时，单个动态球形惯量体以 10°/s 自旋，至少需要 2,160,000 步，会触发 `Reduce the rotational window`。即使[跳过接触](../engine%20src/native/world.cpp#L422)，姿态仍需推进。

按总角运动负载拆分窗口，或为可证明满足条件的无力矩主轴旋转提供解析路径。保持体轴推力、分段惯量、姿态和接触时间一致，避免单纯提高步数硬上限。

### E08　大天体接触几何存在局部 FP32 精度边界

[JoltConsumer](../src/native/jolt_consumer/JoltConsumer.cpp#L1090) 先做 FP64 相对位置差。[球体扫掠](../src/native/jolt_consumer/JoltConsumer.cpp#L896) 还会在双精度下裁短长路径，但球半径和最终局部形状投射使用 float。以约 6,371 km 的半径量级为例，FP32 间隔约 0.5 m。该间隔不能直接当成碰撞时间误差或漏碰撞证据。

精细着陆或贴地作业可独立评估局部接触几何。保留 Jolt 权威，并与弹云绘制的 FP32 风险分开处理。

### PERF-08　窗口内只取质量时重建整套推力区间

[大世界预测](../engine%20src/mods/orbit_game/backend/forecast.cpp#L68) 可使用稠密输出。[World::sample_window](../engine%20src/native/world.cpp#L541) 为读取窗口内部时刻的质量，只要调度表非空，就会通过 [Schedule::at](../engine%20src/native/program.cpp#L175) 重建固定质量、历史曲线、角载荷和推力行。即使剩余命令已经过期也会进入该路径。

可以为最近已接受窗口保留只读质量基值和曲线。窗口内部使用原区间，恰好到达脉冲边界时按 [sample_window 契约](../engine%20src/docs/host.md#L96) 返回右值。区分 [World::sample](../engine%20src/README.md#L63) 的末端左值约定。

## 服务端与传输

### B04　等待帧确认时，重复请求可能先收到失败再收到成功

[协议](../engine%20src/server/README.md#L72) 约定相同普通请求号、相同字节应重放首次回执。[等待槽](../engine%20src/server/main.cpp#L481) 在持久回执检查之前处理重发。

1. 帧 N 尚未确认时发送带 `wait_for_frame=true` 的普通步进请求。服务端暂存原文。
2. 在确认前逐字节重发，同一请求号收到 `ok=false / frame_pending`，原请求仍在槽内。
3. [帧确认到达](../engine%20src/server/main.cpp#L457) 后原请求重新进入处理，仍可能执行成功并返回同号成功回执。

**既有观察。** 同一条 0.25 秒步进出现上述相反回执，原请求只执行了一次。风险在于消费者收到失败后按新请求号重提。建议统一识别已完成和进行中的普通请求，完全相同的重发共享最终结果，同号不同内容明确冲突。不同请求占用已满等待槽时仍可拒绝。只读查询和高频控制序列继续使用各自契约。

### B05　只读查询漏校验可选的帧和上下文依据

[命令依据约定](../engine%20src/server/README.md#L70) 允许传入 `basis_frame_sequence` 和 `basis_context_revision`。[常规 apply](../engine%20src/server/main.cpp#L351) 校验两者，[app.query](../engine%20src/server/main.cpp#L492) 独立处理，只校验会话、目录、查询序号与权限等。目录不变而帧已前进时，显式要求旧帧的查询仍可在新状态上执行。

应在实际执行查询前复用显式依据校验，普通 JSON 和二进制查询保持一致。未附带依据的消费者仍可读取当前状态。

### V02　同一物理时刻的新帧会重置正式游戏的运动缓冲

[服务端](../engine%20src/server/main.cpp#L576) 对成功进入普通命令回执路径的非时钟命令增加帧序并发布完整状态。订阅或更新姿态目标时，仿真时间可能没变。[Viewer 接收](../engine%20src/viewer/frontend/host.gd#L403) 后发出 `snapshot`，[游戏同步](../engine%20src/mods/orbit_game/frontend/main.gd#L1433) 进入 [motion.add](../engine%20src/mods/orbit_game/frontend/classic/motion.gd#L25)，遇到 `t <= previous.t` 清空队列并把播放时钟重设到最新物理时间。

应区分时间前进、同刻非运动数据更新、实际运动跳变。先在消费者端识别同刻且运动状态等价的帧，保留历史并替换最新读数。不能只把 `<=` 改成 `<`，否则可能把两个相同时刻的样本送进需要正时间差的插值器。帧确认和命令回执都必须保留。

### V03　已安排的脉冲实际执行时可能缺少显示断点

[通用视口](../engine%20src/viewer/frontend/view/viewport.gd#L161) 识别 `trajectory_break`，但 [Server 的 stamp](../engine%20src/server/main.cpp#L185) 以 `host.revision()` 同时填写上下文和运动版本，发布路径未见对应断点字段。[规划输入](../engine%20src/host/host.cpp#L579) 改变版本的时刻和 [World 实际执行脉冲](../engine%20src/native/world.cpp#L119) 的时刻可能不同。正式游戏也需单独检查[显示帧字段传递](../engine%20src/mods/orbit_game/frontend/classic/model.gd#L312)。

举例，前后两帧相隔 0.05 秒，物体在终点才由静止获得 100 m/s 速度，两端位置均为零。跨越断点的标准 Hermite 插值在中点会显示 −0.625 m。可利用已经发布的脉冲事件标明不连续区间，必要时提供左右极限样本。不要用未来输入修订时间替代物理生效时间。

### PERF-07　按订阅项重复构造全世界只读视图

[一次 publish](../engine%20src/server/main.cpp#L264) 已取得完整状态。每个 `mod.status` 又经 [Host::command](../engine%20src/host/host.cpp#L379) 构建 [View](../engine%20src/host/host.cpp#L81)，重取 [World::state](../engine%20src/native/world.cpp#L585)，填充全部物体的公共行。两项有效订阅可能准备三次全局状态，16 项可达 17 次。

同一发布帧内复用不可变状态和公共行，仍按控制器权限生成视图，并保留对 `status` 不得改变控制器状态的检查。不得跨命令、换船代际或修订重用旧快照。

### V04、V05　KIN1 高频元数据仍走 JSON，解析和回调都在主线程

[发送端](../engine%20src/server/main.cpp#L280) 对位置速度使用六个 FP64 的二进制行，质量和默认角运动字段仍为 JSON。每个物体通常有 `1 + 4 + 3 + 3 + 3 = 14` 个 JSON 数值，另有可选惯量。1,000 体、20 Hz 时约 28 万个 JSON 数值/秒，4,096 体时约 114.7 万个。实际帧数还受控制更新和背压影响。

[Viewer 主循环](../engine%20src/viewer/frontend/host.gd#L278) 同步轮询、取包和解析，[KIN1 解码](../engine%20src/viewer/frontend/kinematics.gd#L39) 校验数组、标量和二进制行。[接收函数](../engine%20src/viewer/frontend/host.gd#L417) 已先发送帧确认，再同步通知消费者。大回执和事件集中到达时仍可能占用同一渲染帧。

先分开统计编码、解码、校验和插件回调时间。已有 `angular=false` 能关闭整组角运动输出，仅适合不依赖这些字段的消费者。若证据支持，可评估协商式二进制列扩展、原生批量校验和有界后台解码。保持 KIN1 回退、FP64 精度、会话和目录验证、帧信用及不可合并事件顺序。

### V10　事件高峰时逐条编码并拆开写入 WebSocket

[events](../engine%20src/server/main.cpp#L249) 每条事件单独组装 JSON。[WebSocket 的发送函数](../engine%20src/server/websocket.cpp#L317) 分开写头和正文，每次 [write](../engine%20src/server/websocket.cpp#L276) 都先检查可写性。若同一边界产生 1,000 条 `force.begin`，仅事件就有 1,000 条消息、至少 2,000 次发送调用和相应可写检查。系统调用次数不能直接当作 TCP 包数。

先合并底层写入并保留原有消息边界，再考虑协商批量事件格式。任何方案均需保持事件序号、仿真时刻、来源和相对于状态帧的顺序。

## OrbitViewer

V01、V06、V07、V08 位于通用视口。正式游戏主要受前述 V02 至 V05、V10 以及以下 V09 的公共连接路径影响。通用视口隐藏时仍连接宿主信号，不能据此推断它在正式游戏中每帧执行完整绘制。

### V01　非 1 倍速时把现实秒直接除以仿真秒

[接收样本](../engine%20src/viewer/frontend/view/viewport.gd#L161) 用两帧的仿真时间差设置 `interval`，大于 0.2 秒就关闭插值。[每帧绘制](../engine%20src/viewer/frontend/view/viewport.gd#L280) 用距收包的现实秒数除以该值。新包到达就重置起点。假设 [Server](../engine%20src/server/main.cpp#L225) 工作预算足够，稳定每 50 ms 发送一帧，版本不变且没有断点。

| 倍率 | 仿真帧间隔 | 下一帧到达前的理论表现 |
|---:|---:|---|
| 0.5× | 25 ms | 提前 25 ms 走完，随后等待 |
| 1× | 50 ms | 刚好走完 |
| 2× | 100 ms | 走到约 50% 时被下一段替换 |
| 4× | 200 ms | 约 25%，且接近关闭插值的比较边界 |
| 5× | 250 ms | 直接关闭插值 |

应维护单调的显示仿真时钟，按倍率推进，用已收到的样本包围目标显示时间。暂停、变速、断点和目录替换时明确重建规则。可用空应用与匀速物体验证，无需加载战斗包。

### V06　相机或悬停变化触发整层轨迹重建

[通用绘制](../engine%20src/viewer/frontend/view/viewport.gd#L585) 每次清空 `ImmediateMesh` 后逐点添加几何。[悬停变化](../engine%20src/viewer/frontend/view/viewport.gd#L670) 也会置脏。若调用方提交 1,000 条、每条 512 个有效点的轨迹，每次约 51.2 万个顶点，60 次刷新约 3,072 万个顶点提交/秒。自带 [Workbench](../engine%20src/viewer/frontend/mods/workbench/frontend/main.gd#L334) 会限制大目录下的轨迹数，此例描述公共视口的压力输入。

区分几何变化、参考体变换、相机变化和交互高亮。按图层缓存局部几何，相机移动只更新变换。层替换、卸载、目录代际变化和资源释放需要明确失效规则，同时观察显存及常驻内存。

### V07　长轨迹偏移和远距离平移可能过早量化

[普通物体坐标差](../engine%20src/viewer/frontend/view/viewport.gd#L221) 已先使用 FP64 相减。[轨迹接口](../engine%20src/viewer/examples/panels.md#L128) 接收 `PackedVector3Array` 局部偏移，[绘制](../engine%20src/viewer/frontend/view/viewport.gd#L596) 再与基点相加。如果局部原点离观察目标约 1 AU，标准 FP32 在该量级的相邻间隔约 16,384 m，细节可能在传入接口时已经丢失。类似地，大范围 `pan` 后观察小结构也需留意精度。

优先为现有调用方选择更近的参考体并分块。若调用方无法表达足够近的局部原点，再考虑兼容的 FP64 输入能力。保留当前接口及同一套投影与拾取坐标。

### V08　目录顺序支配网格预算，小点缺少三维遮挡

[绘制循环](../engine%20src/viewer/frontend/view/viewport.gd#L527) 按槽位遍历，192 个网格用完后其余物体改画为点，靠后的选中对象也可能被降级。[二维标记](../engine%20src/viewer/frontend/view/viewport.gd#L619) 只检查画布范围，看不到对应的三维深度检查。若设计意图是显示物理可见物体，天体背面标记可能与拾取不一致。

先明确是否允许透视标记。对需要真实可见性的模式，绘制和拾取共享遮挡结果。优先保留锚点、选中体和大投影物体，使用稳定的切换阈值。

### V09　切换选中物体时订阅可能失败且未重新协调

[Viewer 自动订阅](../engine%20src/viewer/frontend/host.gd#L153) 没有选择 [frame_wait](../engine%20src/server/README.md#L32) 能力。若服务端已经发布下一帧，普通订阅可能在[前帧确认检查](../engine%20src/server/main.cpp#L383) 被拒绝。[回执处理](../engine%20src/viewer/frontend/host.gd#L388) 统计失败并发出信号，[读数过滤](../engine%20src/viewer/frontend/host.gd#L413) 又排除旧对象。新目标可能一直没有读数，直到下一次订阅触发。

分别维护期望订阅和已确认订阅。按服务能力选择等待，临时竞争时只重提最新一组，永久错误明确报告。重复切换目标、同名对象代际变化、面板撤下时应丢弃旧结果。遵守[空数据与显式关闭状态的区别](../engine%20src/viewer/examples/panels.md#L94)。

## 修复顺序与复核方法

下表是后续工作建议。既有诊断之外的场景均未运行，顺序按用户可见程度、错误后果和改动依赖安排。若正在排查弹云，先做第一行。若在准备版本交付，第二行的正确性问题应先于性能优化解决。

| 顺序 | 归属与问题 | 复核场景 | 应保留的行为或重点指标 |
|---|---|---|---|
| 1 | OrbitCombat / OrbitGame，P1-01 至 P2-04、PERF-05 | 近景发射、远距跟踪、相机旋转、边缘遮挡，分别固定云形和云心 | 逐帧云心、轮廓半轴、同一误差样本的像素变化，附实况时刻、显示时刻及快照年龄。仅检查云心居中无法证明散点稳定 |
| 2 | 飞行与战斗 B01–B03，Server B04–B05 | 自动点火后接管、先受弹后碰撞、自由射向背离目标、帧确认前重发、旧依据查询 | 燃料和已执行历史不变，事件按时刻结算，同号最终结果一致，旧依据被拒绝 |
| 3 | OrbitCombat，PERF-02 至 PERF-04、PERF-06 | 384 团饱和、64 架同周期修正、长时间交战 | 求解次数、每周期世界重建和调度提交次数、重复快照字节数、弹药和伤害一致性 |
| 4 | OrbitEngine，E01、E04–E07、PERF-01、PERF-08 | 两引力源与千船交换排列、单体对地接触、单体偏心自旋、一个月舰队预报 | 保持稳定 ID 与代际，按 ID 对照轨道、质量及 Jolt 事件。分别统计力求值、采样生成行、实际使用行、旋转节点和峰值内存 |
| 5 | OrbitEngine，E02、E03、E08 | Windows 与 Linux 分支恢复、失败窗口回滚、不同半径下的擦边接触 | 快照字节、分配次数、分支延迟、恢复后继续积分的一致性。大天体精度单列，不与渲染误差混算 |
| 6 | Server / Viewer，PERF-07、V02–V05、V09、V10 | 1,000 体同时点火，0、2、16 项订阅，切船和连续姿态指令 | 完整视图构建次数、编码和解码耗时、事件序号、从输入到可见结果的延迟，禁止丢失已确认操作 |
| 7 | 独立 OrbitViewer，V01、V06–V08 | 无游戏包匀速播放、变速、固定轨迹转动相机、192 个以上可见物体 | 屏幕位移连续性、每帧重建顶点数、选中对象可见性、遮挡与拾取一致性 |

### 实施边界

1. **先做包内可以完成的调整。** 弹药、火控预算、散布显示和无人机任务归 OrbitCombat。机动复核、燃料账本、飞行星图及其扩展接口归 OrbitGame。两者通过公开契约交接。
2. **共享层分别立证。** 对照[模块规范](../PLEASE_FOLLOW_ME.md#L95)，区分公开契约缺陷和新增能力。选择性采样可用独立 World 对照现有完整输出，帧重发可用空世界步进，Viewer 时钟可用合成匀速帧。先保留独立可复核用例，再核对真实接入。仅有循环次数估算还不足以决定扩展 SDK、协议或 ABI。
3. **测量时保持口径一致。** 记录提交、平台、构建配置、重力模式、接触开关、物体与引力源数、时间倍率和窗口。将物理推进、分支恢复、消息传输、主线程与真实可见延迟分开记录，报告中位数、P95 和峰值。并行区间不能直接相加，无头执行结果不能代表实际画面帧率。
