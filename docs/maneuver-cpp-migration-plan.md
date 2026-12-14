# 机动后端 C++ 迁移计划与代码审查

2026-12-12 · 原始审查与实施计划 · [实施结果、跨参考系长燃烧与 Release 对照](maneuver-cpp-migration-results.md)

以下保留迁移前的调用关系、风险、行号和验收门槛。当前生产入口已接入 C++ 机动会话，
数值策略保持 `single-v1`。分组和多线程仍供显式诊断。实际采用范围见结果页，
接口约定见[机动合同](native-maneuvers.md)。

**建议把一次完整的机动推进交给现有 `cde2_flight_core`。** 同一个 C++ 会话负责决定下一个事件、推进 IAS15、结算燃料、切换计划版本和封存结果。实况、预览与后台预测复用这套逻辑，各自持有独立状态。第一批优化先消除轨迹细化造成的重复积分和每次事件的全船对象构造，随后迁移事件循环，再验证多核收益。

验收看三个结果。拖动节点多久能看到第一段有效轨迹，松手多久能得到可确认的完整结果，大舰队同时机动时实况能否维持目标步频。把 Python 文件数作为进度指标会漏掉重复积分、序列化和线程等待。

## 1. 审查范围与当前分工

以 Windows 工作树 `main` 的 `05f00b4c67ff64bbc191016e360d5f0909a0d17d` 为提交基点，检查索引、未暂存差异及未跟踪文件。行号对应审查时的工作副本，同时给出函数名便于后续定位。下文区分直接可见的调用与复杂度、需要回归验证的风险、历史测量。没有对这份工作树做性能实测。

| 入口 | 已有原生能力 | Python 仍然承担的工作 |
|---|---|---|
| Web REBOUND / Rail | vendored REBOUND 的 IAS15 在 C 中积分。[flight_core.cpp](../src/native/jolt_consumer/flight_core/flight_core.cpp) 的 `forces`、`detailed_forces`、`cde2_fc_kick`、`Transaction` 和轨迹 API 负责外力、冲量、完整检查点与采样。[plan.h](../src/native/jolt_consumer/flight_core/plan.h) 已编译关键帧、方向、燃料积分和事件表 | [接入](../src/the_orbit_game/streams/native_maneuvers.py) → [ManeuverService](../src/the_orbit_game/maneuvers/service.py) → [FlightDynamics](../src/the_orbit_game/maneuvers/dynamics.py) → [ctypes 适配](../src/the_orbit_game/maneuvers/native.py)。Python 决定推进边界、哪一版生效、何时扣油、哪些事件已执行，维护历史与快照 |
| 交互、确认、参考查询、后台 future | 已有连续 Float64 数组、已接受步插值、批量精确停步、只读轨迹句柄 | [preview.py](../src/the_orbit_game/maneuvers/preview.py) 组装隔离作业、恢复、推进、采样和分块。[future.py](../src/the_orbit_game/maneuvers/future.py) 另有预测进程。[reuse.py](../src/the_orbit_game/maneuvers/reuse.py) 有前缀之外的整段轨迹复用。正式 reference 走精确停步，不能改成展示插值 |
| Godot 本机 Flight 和旧交会模式 | 本机 [FlightWorld](../src/the_orbit_game/game/flight_world.py) 59–75 强制 native Rail、`single-v1`，已有原点平移、双船差分和 Jolt。旧 [world.py](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/cde2/game/world.py) 也接入 IAS15 机动服务 | 新 [FlightPlanner](../src/the_orbit_game/game/flight_planner.py) 分玩家与 CLI 服务，承担选窗、复核和确认。[FlightWorld._window](../src/the_orbit_game/game/flight_world.py) 控制接触回滚。共享 Dashboard 走原流，月轨练习独立 |
| Operator 独立的 `sim_core` | [orbit_plan.h](../src/native/sim_core/src/orbit_plan.h) 复用 `PlanGeometry`，已有按实体并行推进、批量预测和私有暂存。[streamer](../src/the_orbit_game/streams/sim_core_streamer.py) 69–100 在 Rail 模式选择 DOP853，默认星座为 DOPRI54 | [SimCoreSession](../src/the_orbit_game/sim_core/session.py) 负责计划、回执、参考轨迹和节点投影。正式预览和 future 在 streamer 循环同步调用，单个实体的原生预览也写确认记录 |

**复用边界。** 两条后端共用 [plan_buffers.py](../src/the_orbit_game/maneuvers/plan_buffers.py)，可继续共用计划结构、调度设计和测试向量。直接把 IAS15 机动改派给 `sim_core` 会改变算法与行为。[其编译器](../src/the_orbit_game/sim_core/maneuver_compiler.py) 27–43 只把引力场实体解析成轨道参考，[燃料预算](../src/native/sim_core/src/orbit_plan.cpp) 152–174 按发动机推力上限截断曲线。IAS15 支持动态参考体，按给定推力曲线积分。两个后端分别做回归，保留各自数值标识。

**工作树中需要一起保留的变化**

- 已修改的六个机动模块为 `dynamics / native / groups / preview / future / service`。对应的 [原点变换](../src/native/jolt_consumer/flight_core/inertial_frame.h)、[差分双船](../src/native/jolt_consumer/flight_core/relative_pair.h)、[Rail 细化](../src/the_orbit_game/streams/rail_future_sampling.py)、[滚动窗口](../src/the_orbit_game/streams/rail_window.py) 在审查时尚未跟踪。仅按 HEAD 或只看 `git diff` 会漏掉依赖。
- 同时检查 [Rail streamer](../src/the_orbit_game/streams/rails.py)、[REBOUND streamer](../src/the_orbit_game/streams/rebound.py)、[future 编码](../src/the_orbit_game/runtime/future_wire.py)、[Dashboard 窗口重组](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/src/cde2/dashboard/rail_window.py)、[浏览器 Worker](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/src/frontend/src/workers/streamStore.worker.ts) 及 `sim_core` 的 Rail、动态建船和自适应预报修改。轨迹交付与物理推进是两项独立成本。
- 未跟踪的 [本机命令](../src/the_orbit_game/game/flight_commands.py)、[会话](../src/the_orbit_game/game/flight_session.py)、[选窗](../src/the_orbit_game/game/flight_window.py)、[接触复核](../src/the_orbit_game/game/flight_review.py)、[关卡](../examples/levels/README.md)、[压力基准](../src/the_orbit_game/game/flight_benchmark.py) 和配套测试都是迁移约束。关卡解析、练习参数校验、界面绘制留在原层。

## 2. 优先处理的性能问题

以下按可消除的工作量和影响范围排序，实际耗时占比待第 0 批测量。

### A. 一次 Rail 预报最多从头计算七遍

[preview.py](../src/the_orbit_game/maneuvers/preview.py) 的 `_rolling_future` 672–700 和 `_child` 753–765 都可能先算一遍，再做六轮网格细化。两条路径互斥。每轮把原快照重新传入 `calculate`，343–346 的轨迹分支缓存只接收 `maneuver.preview`。即使 C++ 单步很快，这里仍可能为新增展示点重复恢复、积分和处理事件。实际轮数受曲率、点数与参考体影响。有活动或预约计划时，[future.py](../src/the_orbit_game/maneuvers/future.py) 90–130 禁用滚动窗口，普通二进制预报仍可能细化。

**先做的改动**是保留一次推进得到的已接受轨迹，细化只查询新增时刻。复用 `cde2_fc_trajectory_retain/read`，保存事件左右极限和右端状态，按全局预算做稳定排序。超出缓存时按窗口释放或从最近的完整检查点重算缺失区间，报告重算次数与范围。不可把整月所有粒子的轨迹无限留在内存，也不可从稀疏显示点反推物理状态。

### B. 一个物理边界仍触发多轮 Python 遍历和跨语言调用

[dynamics.py](../src/the_orbit_game/maneuvers/dynamics.py) 289–353、400–423、489–524 在推进前后调用 `_due`，`_next_boundary` 扫描执行表和替换表。每个有效计划可分别调用 `due / remaining / active / next_boundary`。[flight_core.cpp](../src/native/jolt_consumer/flight_core/flight_core.cpp) 630–640 的 `cde2_fc_plan_due` 每次扫描全部段，把过去的脉冲再次传回 Python 按 `applied` 去重。每船 128 段时，历史脉冲也持续占用边界处理时间。默认原生力回调本身已经脱离 Python。

**迁移目标**是每份计划持有事件游标，会话只维护各计划的下一事件、待切换版本与当前燃烧集合。无事件滑行不遍历已结束的执行记录。一次 ABI 调用处理一个受限物理窗口，返回批量结果。另给预测进程提供可跨多个窗口的有界调用，保留取消检查点。

### C. 只看几艘船的请求也会构造全船状态

[dynamics.py](../src/the_orbit_game/maneuvers/dynamics.py) 517–523 每个事件先对所有飞船分别构建左右两份字典。[preview.py](../src/the_orbit_game/maneuvers/preview.py) 449–485、548–561 才针对部分舰队请求裁列，部分进度包还会深拷贝累计事件与节点，重新生成终态和各船计划。[delivery.py](../src/the_orbit_game/maneuvers/delivery.py) 83–115 按轨迹行切块，其他元数据可随每块重复传输。[service.py](../src/the_orbit_game/maneuvers/service.py) 87–115 对携带全量 `state` 的状态和确认回复只估算固定开销与签名，32 MiB 缓存计费未覆盖这些嵌套对象。

**迁移目标**是分开物理参与者、复核参与者、交付列。普通投影按需收集，事件用列式缓冲区和变更索引表示，最终状态与计划元数据只传一次。保留 [状态增量协议](../src/the_orbit_game/maneuvers/state_stream.py) 和老客户端重放。Flight 正式预览须先覆盖全部参与者，经过保守剔除与 Jolt 复核才可裁减输出，未订阅船仍能阻止确认。

### D. 超过 256 个独立分量会合回一组

[groups.py](../src/the_orbit_game/maneuvers/groups.py) 19–85 默认 `single-v1`。即使显式打开实验分组，257 个独立分量也会走 `(ids,)`，1024 艘互相独立的船只剩一组可调度。分组最多 4096 粒子，主进程 1–4 个计算线程，预测子进程固定 1 个。差分双船不允许启用当前分组。不能把 2000 船 Flight 现状描述为已使用分组并行。

`GroupSession._synchronize` 209–257 对每组遍历每个燃烧项，又线性反查全船索引。G 组、B 个燃烧项、N 艘船，最坏查找量为 O(G×B×N)。成功后 279–285 还逐粒子回写九个字段。[groups.h](../src/native/jolt_consumer/flight_core/groups.h) 先串行保存各组检查点，随后才让固定线程池按组号分工。

[历史 P5 对照](orbital-mechanics-p5.md)中，128 艘船预测计算中位数从单组 **16.252 ms** 变为顺序分组 **72.235 ms**。另一次诊断有 1536 份检查点。该记录没有证明多线程能弥补这些成本，也不代表当前工作树。先降低每组成本，保留单组默认值。

### E. Flight 的实时回滚、复核与选窗各有独立成本

- [FlightWorld._window](../src/the_orbit_game/game/flight_world.py) 463–528 先保存整份仿真、账本和历史，再调用原生 [Transaction::save](../src/native/jolt_consumer/flight_core/flight_core.cpp) 702–725、802–826。外层用于 Jolt 首触回放和错误恢复，内层用于数值失败，两次快照之间还有 `_due`。合并存储前先证明两个回滚位置都能精确恢复。
- [FlightPlanner.poll](../src/the_orbit_game/game/flight_planner.py) 312–344 每轮重扫最多 2048 个节点，逐一在 deque 里查重，饱和时近似二次复杂度。改为已提交事件序号和消费游标。玩家与 CLI 的复核共用单线程执行器，`reviews` 没有显式数量及内存上限。对已失效作业尽早取消，结果返回前再次校验代号。
- `FlightPlanner._row` 154–177 在会话循环中执行每行 Lambert 扫描。传播已有独立进程。可将最多 21×21 个格点分块移交 C++，按行列顺序返回。Jolt 查询仍受[同一连接的锁](../src/the_orbit_game/game/contacts.py)约束，优先合批候选，保留首触和同刻船体接触优先规则。

## 3. 迁移前需要固定的行为

下表是静态审查发现的可达分支和待验证风险。先为它们补失败用例，分别修复后再冻结差分基线，避免把旧缺陷固化到 C++。

| 优先级 | 触发方式与证据 | 回归预期 |
|---|---|---|
| 高 | [model.py](../src/the_orbit_game/maneuvers/model.py) 267–272 接受省略 revision 并默认 1。[service.py](../src/the_orbit_game/maneuvers/service.py) 263–292 只规范化 worker 请求，402–409 在正式预览成功后对原命令直接索引 `revision`，可在 `poll` 抛出 `KeyError` | 正式预览省略 revision，返回 1 并可确认、重放。执行和复核读同一份规范化计划，保留原命令签名做幂等检查 |
| 高 | [邮箱](../src/the_orbit_game/maneuvers/preview.py) 836–846 收到完整结果可用它覆盖未发增量。[服务](../src/the_orbit_game/maneuvers/service.py) 387–433 在发完剩余块前已清 `pending`、登记 token 和缓存成功，185–214 的取消只匹配在算或等待的请求 | 构造完整结果仍有超过 4 块待发，首轮后取消、查询、切上下文。未终结时不暴露可用 token，取消后只有一个失败终结且无迟到块。现有 [P2 测试](../tests/unit/test_orbital_p2.py) 283–322 模拟的是 `progress=True` |
| 高 | 两船同秒脉冲，A 用 B 作 VNB 参考。[默认事件循环](../src/the_orbit_game/maneuvers/dynamics.py) 289–327 按字典顺序，分组时按 ID 排序。[kick](../src/native/jolt_consumer/flight_core/flight_core.cpp) 665–684 即读方向并原地改速度。B 先执行可能改变 A 的方向 | 用非共线速度、逆序排程、互相引用验证。建议同批跨船参考读统一的脉冲前状态，先算方向再写入，保留单船段内次序。该约定可能改变旧结果，须以单独的行为修复记录和版本化用例明确后再采用 |
| 高 | [快照](../src/the_orbit_game/maneuvers/dynamics.py) 463–487 与 [restore](../src/the_orbit_game/maneuvers/preview.py) 218–266 未恢复单组 `_forces`。中途燃烧恢复后第一次 `_due` 可因空集合变为活动集合重置 IAS15。相反，同 ID 的新版本改推力，343 行仅比较段 ID 又可能漏掉力变化 | 比较连续推进、燃烧中途恢复、同 ID 换曲线和冲量后恢复。保存有效力签名、dt、积分器工作区、映射及已执行位，区分重新绑定与真实受力变化。检查步序、终态、燃料和节点，数值差异尚未实测 |
| 高 | [原点切换](../src/the_orbit_game/game/flight_world.py) 125–146 仅在当前有推力时延后。滑行中已确认的未来 `target` 仍可能跨原点，[方向计算](../src/native/jolt_consumer/flight_core/plan.h) 62–65 直接取 `point - position` | 固定目标点绑定计划惯性系，按查询时刻转换平移和速度。验证换原点后的延迟脉冲、有限燃烧与未换原点的物理方向一致，覆盖差分双船和旧帧只读轨迹 |
| 中 | [SimCoreSession](../src/the_orbit_game/sim_core/session.py) 495–509、546–597、628–632 校验实体版本，但没有 IAS15 的同计划 ID 与 revision 加一检查。原生 [preview_plan](../src/native/sim_core/src/world.cpp) 382–418 在外层验证观察参考与预算前已换 token | 先成功预览 A，再让 B 因未知观察参考失败，检查两层 A 凭证一致。分开验证错 ID、跳版、无活动计划的 update，实体版本与计划版本分别处理 |

## 4. 目标架构与数据所有权

沿用 [flight_core 的独立构建](../src/native/jolt_consumer/flight_core/CMakeLists.txt) 和 [C ABI](../src/native/jolt_consumer/flight_core/flight_core.h)。继续使用同一份 vendored REBOUND、现有函数表和布局校验，保留 `-fno-fast-math`、`-ffp-contract=off`。以下接口为建议，名称尚未实现。

| 层次 | 迁移后的职责 | 可写状态归属 |
|---|---|---|
| Python 流与应用适配 | 命令解析、会话与授权、请求幂等、明确确认、文件原子保存、进程监督、旧协议转换 | 只持有请求、凭证、回执和只读视图。保存或载入计划不触发执行 |
| C++ `ManeuverSession` | 计划编译绑定、事件索引、推进、燃料账本、历史、修订切换、中止、节点、检查点 | 每个实况会话一个写入者。绑定现有 `reb_simulation` 的生命周期，持有期间禁止 Python 直接改粒子或账本，建删船、锁定、换原点经显式边界接口完成 |
| 隔离预测进程内的 C++ 会话 | 从完整快照建立私有副本，交互、正式、reference、future 共用同一执行器，支持只读轨迹复用 | 独占可写积分器、力缓存、队列和结果暂存。预测无权写实况、确认凭证或方案文件 |
| Jolt 与消费者 | 实况和隔离复核分别向 Jolt 查询。Web、Godot、诊断订阅读取已封存事件、状态和轨迹 | Jolt 决定物理接触。显示过滤不改变引力集合、审核参与者、事件顺序或执行状态 |

### 建议的原生调用边界

1. **建立会话并提交命令。** `attach / rebind / schedule / revise / abort` 接收定长记录和连续数组。稳定 ID 映射到带代号的槽位，计划和段 ID 不随粒子重排变化。C++ 自持不可变计划数据，记录当前及唯一待生效版本、剩余燃料、已执行脉冲与已观察节点。正常 UI 请求仍须通过服务审核 token。热路径不回调 Python。
2. **推进到已接受边界。** `advance_window(target, projection, budget)` 取最早事件、物理窗口终点和资源边界。以历元加偏移的双精度绝对时刻比较，拒绝不可区分的时刻。燃烧含起点、不含终点，关机结清后再处理同刻脉冲。预约替换继承旧计划左侧余额，已执行脉冲不能撤销。IAS15 试探和拒步只读燃料。失败区分数值回滚、单船失败及重试，保持原错误码。
3. **有条件提交。** 普通 Web 的 [publish_trajectory](../src/the_orbit_game/runtime/trajectory.py) 与 [Rail 接触采样](../src/the_orbit_game/streams/rail_contacts.py) 仍逐个消费封存窗口。Flight 本机用 `stage / accept / rollback` 保留 Jolt 查询前的暂存窗口，按已接受步、Rail 节点、机动和姿态边界拆分。首次接触时回退再推进到命中时刻，仅发布一次。失败不得泄漏临时扣油、节点或序号。保持天体沿星历运行，天体之间不生成接触。
4. **读结果与恢复。** `snapshot / restore / read_events / sample_into / release` 采用版本、结构大小、容量、实际写入行数和错误码。跨进程只传自包含字节或带生命周期的只读块，禁传指针。快照包括完整 IAS15 内部状态、执行游标与力签名、时间单位、粒子映射、分组、Rail 身份、原点、相对对、刚体偏移与各 revision。恢复重绑回调。相同暂停帧可共享基础快照，任何物理依赖变化须使复用失效，不能仅凭 `context_revision` 判定两份实况相同。
5. **交付与取消。** 内部用 `request_id + snapshot_id + worker generation` 标识作业，覆盖等待、计算、复核、交付、终结。取消、超时或上下文变化只允许一次失败终结。服务在完整结果校验及适用复核结束后，随成功终结发布可确认 token 和成功回执。客户端仍须核对整代块序与覆盖，再由用户显式确认。保留 150 ms 协作预算、30 s 进程超时、262144 点和现有字节上限。旧式重放按需物化。若改变线上元数据或编码，先协商新版本，同时更新 [前端组装](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/src/frontend/src/domain/predictionDelivery.ts)、[编辑器](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/src/frontend/src/stores/maneuvers.ts)、Godot 对应消费者、[运行协议](runtime-protocol.md) 与两端测试。

### 并行顺序与边界

**第一层，独立作业和只读查询。** 保留实况、编辑预览和 future 的进程隔离，给实况保留计算预算，交互和确认优先于可取消的后台预报。统计整次运行中玩家、CLI、选窗、Jolt、预测进程和原生池的总线程与排队时间。由宿主按可用 CPU 配额分配，禁止每个进程各自占满机器、任务内再套线程池。每类队列限制任务数和字节，替换过期的展示需求，确认和控制回执不丢弃。优先并行已封存轨迹的分块采样、Lambert 格点和保守候选筛选，按固定索引写结果。

**第二层，单一 IAS15 会话内的批量运算。** 若计数显示 Rail 外力占主导，在 [forces / detailed_forces](../src/native/jolt_consumer/flight_core/flight_core.cpp) 205–297 每个试探时刻只准备一次 Rail 状态，再按目标粒子连续区间并行，保持每船引力源累加顺序。差分双船与共享粒子走专门路径，推力贡献写私有缓冲后确定性归并。每次子步都同步有成本，小负载保持串行。不可同时推进同一个 `reb_simulation`，不可并发写 [Rail::sample](../src/native/jolt_consumer/flight_core/rail.h) 的可变缓存。普通耦合 REBOUND 保持共享求解。

**第三层，独立 Rail 会话合批。** 仅在已证明零内部引力、无未审计回调、无跨组依赖时试验，继续使用 `reb_simulation_integrate_independent`。当前和待生效计划的动态引用连成不可拆分量，共用运动学 Rail 不构成依赖。未知依赖或成对终止保守合并。相对对、刚体别名先留单组，单独证明后再开放。

- 仅在拓扑或计划依赖改变时重建映射。预建 `particle → body → group/local_slot`，一次分发燃烧项，批量同步变更字段。用稳定 ID 和固定成本模型将多个独立分量装入有限个工作区，分量数量可以超过 256，工作区数量仍受现有上限约束。超过粒子限制时在选择策略前明确判定资格。
- 固定工作区划分后比较 1/2/4 线程，线程只领取独立任务，结果按稳定顺序合并。改变装箱会改变 IAS15 的共同步长选择，必须单列数值策略、快照身份和误差报告。不可按线程数隐式改变分组。先证明顺序合批有净收益再考虑启用并行。
- 所有工作区必须接受到同一精确时刻才提交。任何组失败或提前耗尽资源时全组恢复，保留上一封存窗口。沿用 [P5](orbital-mechanics-p5.md) 组内 4096 步、合计 16 MiB 暂存和上一窗口 16 MiB 的限制。保持 [共同终点修复](orbital-mechanics-grouped-endpoint.md) 的严格语义。

## 5. 分批实施与退出条件

每批保留可单独比较的前后版本。先做一条完整的路径，再扩到其他入口。下表中的实现文件名为建议，新集成沿用 `src/native/jolt_consumer/flight_core/`。

| 批次 | 具体交付 | 通过条件与回退点 |
|---|---|---|
| 0　基线与行为修复 | 用稳定的当前工作副本构建 Release，记录安装摘要、工作树差异和未跟踪输入哈希。补第 3 节用例，修复前后分别留结果。复用 `native.py` 186–190 计数器，补充每个请求的恢复、细化次数、跨语言调用、元数据字节和队列耗时 | 能分别归因到积分、边界、复制、交付、Jolt。没有有效基线的项目不报加速倍数。独立 `sim_core` 修复单列，不阻塞 IAS15 开发 |
| 1　消除重复计算 | 在 `preview.py / reuse.py / rail_future_sampling.py` 先做单请求内只读重采样。在 `dynamics.py / native.py` 增加按列事件采样和仅返回边界标记的路径。Flight 步进只需标记时跳过全船字典。将进度元数据与行数据分离，补齐缓存计费 | 缓存容纳同一时域时，加密 0–6 轮的 IAS15 接受步数和检查点数不随轮数增加。同网格轨迹、事件两侧、终态和审核结果一致。超限可退到受限重算路径 |
| 2　单线程 C++ 执行器 | 增加 `maneuver_session` 与 `event_queue`，接入 `flight_core.h/.cpp`、CMake 和 `native.py`。先用一艘船贯通脉冲、曲线燃烧、切版、失败和恢复，再扩到多船。旧实现只在隔离副本做差分，禁止双写 | 每窗口跨语言次数不再随活动船数线性增长。验证燃烧中途恢复、失败单船归属、幂等及历史。未通过时继续使用原服务配现有原生力内核 |
| 3　切换预测与实况 | 先在隔离 worker 使用新会话，再将 REBOUND、Rail、旧交会、Flight 逐一切到同一执行器。把 `FlightDynamics` 收缩为适配层。合并可证明等价的检查点存储，按需生成状态增量 | 每个入口均覆盖 preview → 显式确认 → 实况回传。Jolt 失败注入、同刻首触、重定位、锁定和回放通过后再切 Flight。切换单位是一次会话，禁止在燃烧途中静默换实现 |
| 4　有界并行 | 按第 4 节顺序独立比较只读作业、单会话粒子并行和依赖合批。优先上线对目标负载有净收益的一项，避免多层同时开池 | 固定分组在 1/2/4 线程下结果可重复。大舰队吞吐、实况尾延迟和内存同时达标。未达标保留单组单线程，既有诊断策略仍可复现 |
| 5　收尾与可选扩展 | 清理生产路径中重复的 Python 执行逻辑。若大包交付仍是瓶颈，再把事件块编码和批量 IPC 移入原生层。独立 `sim_core` 先做只读预览、批量参考预测，完成校验后由世界所有者登记凭证 | 保持现有编辑接口和存档兼容。纯 Python 数值路径仅作诊断。若仍要移除常驻 Python，单独测量剩余开销后再迁移命令路由、回执与进程宿主，保留隔离和启动所有权检查 |

**回退规则。** 先停用候选优化，再选择已验证的旧 Release。只有快照版本和全部物理依赖可无损恢复时才允许在共同接受边界切换，并撤销旧预测。不能恢复时保留当前实况至结束，新会话使用旧实现。持久化方案不会自动点火，已执行历史和已消耗燃料不回退。

## 6. 如何证明性能和并行扩展性

### 工作负载与测量方法

| 用例 | 规模与变量 | 主要观测 |
|---|---|---|
| 单船与编辑交互 | 地球一小时、长滑行多节点、拖动 5 s 后松手，分冷启动、前缀命中、改节点时间、改 Δv、取消和断线 | 请求到首个有效块、首帧可见、完整可确认各自的 p50/p95，超时、失败、过期和取消比例 |
| Rail 预测 | 1/16/128 艘，0/7/32 个引力源按合法场景搭配，64/256/1024/8192 点，近心点、滚动窗口、有无机动，精确 reference 单列 | 恢复、真实积分、细化、采样、IPC、JSON 与浏览器组装分段耗时，检查点次数与字节、重复推进区间、实际点数 |
| 大舰队机动 | 255/256/257 个独立分量，1024/2000 艘，空闲、1%、10%、全体燃烧，错峰和同刻脉冲，动态引用链及单个大分量 | 每秒推进的仿真秒数、船·仿真秒/墙钟秒、每秒执行事件数、实况步耗时、控制延迟、每核利用率与峰值内存 |
| Flight 与混合负载 | 2000 船复核、未选船拦截、接触回滚、变原点、CLI 与玩家并发、21×21 选窗，后台 future 同时开启 | 20 Hz 下超过 50 ms 的步数与比例、步进与组帧分项、Jolt 查询数、选窗首行/完成、复核队列峰值、长跑内存 |
| 独立 `sim_core` | 默认星座、标准 Rail、暂停建船、同一主体连续确认预览和多参考轨迹 | 单独报告命令阻塞、预测批次、实体版号与计划版号。不能拿不同求解器的耗时作为 IAS15 迁移收益 |

实况与预览分开施压。会超出 262144 点的组合用等量合规视图做性能对照，另测原请求是否按合同拒绝。Flight 允许的自动降采样应单独报告，不能用减少参与者、缩短时域、丢弃事件或降低精度换取成绩。

- 在同机、同 CPU 配额、同场景种子、同一 Rail 摘要和相同输出量下，按 A/B/B/A 交替运行，每组至少两轮、每轮至少 20 次预热后样本。单列冷启动。长跑至少采集 1000 个实际步再报告 p99。保存所有尝试和错误，记录父进程与子进程总 CPU、峰值 RSS 和队列高水位。原生积分计时可能包含受力计算，避免嵌套耗时相加。
- 分别报告旧生产单组、新单组、新固定分组 1/2/4 线程。并行加速比为同一新算法的 `T1 / Tp`，效率为 `T1 / (p × Tp)`，另报相对旧生产版的净收益。强扩展固定工作量，弱扩展固定每线程船数和活动比例。把快照、排队、回写、归并和交付算进端到端耗时。
- **建议采用门槛，尚未实测。** 沿用 P5 冻结用例原有绝对上限和相对要求。新增重负载目标为主指标中位耗时降低至少 20%，p95 不退化，轻场景中位数与 p95 回归均不超过 10%。在至少四个可用核、足量独立任务下，四线程对同算法单线程吞吐目标至少 2 倍，同时胜过旧生产单组。若只有内核加速而实况尾延迟恶化，保持原默认。以 20 Hz 为目标的 Flight 同时检查步进加组帧 p95 是否低于 50 ms。

### 复用现有验证与基准

[历史 P6](orbital-mechanics-p6.md) 的 7 个 Rail 源、8192 点用例从服务请求到 worker 首次结果中位数为 20.560 ms，完整返回为 269.250 ms，均不含浏览器和外部网络。新的测量应保留这两个指标，再加客户端可见时间，避免用首块代替完成时间。

- 以 [maneuver_preview.py](../tools/benchmarks/maneuver_preview.py)、[orbital_p5.py](../tools/benchmarks/orbital_p5.py) 和 [运行中交互诊断](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/tools/benchmarks/orbital_running_sentinel.py) 为起点。扩展 [Rail 近心点测试](../tests/integration/test_rails_future_hermite.py) 统计每轮推进次数，并验证 FT2、FT3、滚动窗口重同步和事件左右侧。
- [flight_stress.py](../tools/benchmarks/flight_stress.py) 明确测无机动基线。另跑[配置驱动的 2000 船交会](../tests/integration/test_flight_benchmark.py)、[未选船阻止确认](../tests/integration/test_flight_stress_prediction.py)、[换原点](../tests/integration/test_flight_frames.py)、[差分精度](../tests/integration/test_flight_precision.py)和[独立 CLI 授权](../tests/integration/test_flight_console.py)。新增多船同时燃烧压力用例，区分总船数、活动计划数和可见船数。
- [机动单测](../tests/unit/test_native_maneuvers.py)、[轨迹事务](../tests/native/test_orbital_p3.py)、[分组事务](../tests/native/test_orbital_p5.py)、[真实 TCP](../tests/integration/test_maneuver_runtime.py)、[浏览器机动](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/tests/frontend/maneuver-runtime.spec.ts)、[分块交付](https://github.com/DaiYiZhi/The-Orbit-Game/blob/0de65017b21fa0171ffc89764846f9ca3feeb8ec/tests/frontend/prediction-delivery.spec.ts)、[独立星座](../tests/sim_core/test_streamer.py) 分别验证。相同算法与分组检查 1/2/4 线程逐位一致及事件顺序。改变分组的结果按独立参考和原误差预算核验。地球一小时预览与实况偏差保持位置小于 0.1 m、速度小于 1e-4 m/s，已有更严格用例不降级。

### 每批代码变更的工程门禁

按 [AGENTS.md](../AGENTS.md)、[构建与测试](build-test.md) 和 [机动验收合同](native-maneuvers.md) 执行。Windows 源根保持稳定，由根入口管理 WSL 同步、构建和测试。诊断脚本使用文档中的受管 WSL 路径，报告放在受管临时目录。

```powershell
.\the-orbit-game.ps1 doctor
.\the-orbit-game.ps1 build -Config Release
.\the-orbit-game.ps1 test -Config Release
```

Playwright、真实 Jolt TCP、REBOUND/Rail 预览与实况一致、未来版本边界、燃料、预测崩溃隔离和 100 次预览/确认/执行循环均不可跳过。改动进程编排时另做 `start -NoBrowser`、真实 Ctrl+C 和幂等 `stop`。执行记录见[实施结果](maneuver-cpp-migration-results.md)。
