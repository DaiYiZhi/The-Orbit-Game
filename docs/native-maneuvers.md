# 原生机动与可视化节点接口

本机飞行和共享 REBOUND、Rail 的原生机动由 `src/cde2/maneuvers/` 实现，使用 vendored REBOUND IAS15。
该模块负责推力、燃料、方向、事件边界和方案版本，轨道数值积分仍由 REBOUND
完成。当前支持三自由度质点飞行，不计算姿态转动惯量、发动机响应延迟或自动
轨道优化。共享 `sim_core` 使用自己的数值后端和实体版本，只有其声明支持的能力可用。

## 从地球轨道示例开始

按[快速启动](../QUICKSTART_zh-CN.md)打开启动页，停止正在运行的共享实况，在「组件」配置数据流。

| 设置 | 值 |
|---|---|
| Streamer source | REBOUND |
| REBOUND input | `examples/inputs/maneuver_earth_orbit.json` |
| Integrator | `ias15` |
| Input units | `auto` |
| t end | 至少 `3600` 秒 |
| Time scale | 首次试用建议 `1` |

1. 保存配置，在「共享实况」点击「启动共享实况」，再从启动页启动 Godot，主菜单选「连接实况」。
2. 暂停并等到时钟停下，按 Tab，在列表中接管 `ship`，点击「手动机动」。
3. 在「高级 JSON」中粘贴 [earth_transfer.json](../examples/maneuvers/earth_transfer.json) 的完整内容，点击「替换草稿」。这份计划包含顺轨脉冲和从偏移 600 秒开始的 120 秒梯形推力燃烧。
4. 点「完整预览」，核对飞船、参考体、时序、轨迹、各节点和预计燃料。点「核对并确认」后仍需在弹窗中「确认提交」。恢复时钟后从实况查看结果。

示例飞船干质量 850 kg、燃料 100 kg，REBOUND 引力质量为零。可接管对象由运行时给出，恒星、行星和大型 Rail 本体不可机动。

## Godot 会话和共享实况

[会话管理](../src/frontend/godot/flight/session.gd)统一处理进入关卡、返回菜单和断线。月轨教学使用二体轨道和接口局部运动，不连接仿真服务，不签发执行令牌，也不判定锁定。本机场景绑定本局授权连接，退出结束本局。共享实况从启动页发现网关端口，断开只关闭订阅。共享时钟、创建对象、外观、预测设置和已确认机动会影响其他订阅者。

米制实况可选中参考体后按 R，再点「创建飞船」。按半长轴（km）、偏心率、倾角、升交点赤经、近心点幅角、真近点角（度）和相位偏移（秒）生成椭圆初始状态，近心点必须高于参考体表面。也可直接输入相对位置（km）和速度（m/s）。质量用 kg，半径用 m。列表「外观」可更改标记颜色、大小及预测轨迹颜色，不改变物理形状或姿态。

本机和共享实况使用同一份[机动草稿](../src/frontend/godot/flight/planner.gd)和[计划库](../src/frontend/godot/flight/plan_library.gd)。共享实况的轨道预测不提供本机场景的 Jolt 接触复核、快捷选窗、接口修正或会话终端。

## 单位与方向

机动计划统一使用米、秒、千克、牛顿和秒比冲，标准重力常数
`g0 = 9.80665 m/s²`。输入轨道可以使用 cm、m 或 km，相应速度必须是
cm/s、m/s 或 km/s，时间为秒，质量为 kg。

`streamer.inputUnits` 支持 `auto/cm/m/km`。auto 读取输入 metadata，
显式选择与 metadata 冲突时拒绝机动。界面距离单位、`positionScale` 和
Godot 相机缩放只影响显示，不决定推力或 Δv 的物理单位。无量纲演示
不能靠改变显示单位获得物理含义。

| 方向模式 | 合同 |
|---|---|
| 轨道参考系 | 只使用 RTN 或 VNB，指定参考天体，积分子步实时重算轨道局部轴 |
| 绝对方向向量 | 在计划的 `scene_frame` 惯性系中保持方向 |
| 绝对空间目标点 | `point_m` 为固定惯性坐标点，随飞船运动重算指向 |
| 方向曲线 | 在惯性系、RTN 或 VNB 中定义单位方向关键帧，关键帧之间作球面插值 |

RTN 的 X/Y/Z 分别为径向 R、顺轨 T、轨道法向 N，VNB 的 X/Y/Z 分别为
速度 V、轨道法向 N、副法向 B。退化轨道轴、零方向、目标点与飞船重合会
返回错误。相邻方向恰好反向时必须增加中间关键帧，以明确转动路径。

推力关键帧之间线性插值。燃料用曲线的解析积分
`∫T dt / (Isp × g0)` 核算，脉冲使用火箭方程核算耗油。
积分回调只计算瞬时加速度，不能在 IAS15 试探子步中重复扣油。
节点、推力/方向关键帧和修改生效时刻都是明确的积分边界。
预览和实况均以“方案历元 + 节点偏移”得到的双精度绝对时刻判定事件。
燃烧区间含起点、不含终点。关机时按完整燃烧时长结算，同一时刻的脉冲随后扣油。
提前预约时，新版本在生效时刻接收旧版本执行到该时刻左侧的燃料余额。
若实况已经执行脉冲，在同一时刻确认修改会保留这笔耗油。
若不同的计划时刻在当前历元舍入成同一时刻，校验返回 `time_precision`。

从[会话迁移](maneuver-cpp-migration-results.md)起，同秒多船脉冲按稳定 ID 排序。
所有脉冲先用共同的左侧状态求方向，再统一写入速度。即便两船互为 VNB 参考，
排程先后也不会改变结果。同船脉冲之后紧接的燃烧节点在速度更新后观测。
固定目标点绑定到确认时的惯性原点，改用平移原点时同时换算位置与速度偏移。
RTN/VNB 仍按当前子步的相对状态计算。Flight 自动更换原点会等到推力结束。

## 计划、预约与修改

方案 schema 是 `cde2.maneuver-plan.v1`：

```json
{
  "schema": "cde2.maneuver-plan.v1",
  "id": "transfer-1",
  "name": "顺轨抬升",
  "revision": 1,
  "body_id": "ship",
  "scene_frame": "Earth-centered demonstration inertial",
  "segments": [{
    "id": "node-1",
    "kind": "impulse",
    "start_s": 0,
    "duration_s": 0,
    "isp_s": 300,
    "delta_v_m_s": 20,
    "direction": {
      "mode": "frame",
      "frame": "RTN",
      "reference_body_id": "earth",
      "vector": [0, 1, 0]
    }
  }]
}
```

每个机动段有稳定 ID。段之间的空隙是无推力滑行，支持最多 128 段，每条曲线
最多 256 个关键帧。段按开始偏移排列且不能重叠。一个飞船同一时刻只有一个
活动方案，多个飞船可以分别执行自己的方案。脉冲是零时长事件，燃烧段必须
有正时长，输入方案必须能由可用燃料和仿真/Rail 时间覆盖完整执行。

Godot 手动编辑器要求暂停，新计划以当前运行时刻生效。原生协议也支持运行中预约，使用未来仿真秒作为
`effective_time_s`，应给预览与人工确认留下足够时间，加速倍率越大，
需要留出的仿真时间越长。

修订替换生效后的剩余计划。新草稿保持方案 ID，revision 增加 1，节点偏移从新边界起算。请显式核对草稿中需要保留的后续节点，编辑器不会自动截取曲线。
确认后旧方案仍执行到指定未来边界，再切换为新版本。已经花费的燃料、
施加的脉冲和执行历史不可被新草稿撤销。一个目标同时最多有一次已确认、
尚未生效的修改。终止机动立即停止后续推力和待执行事件，但不撤销既有 Δv。

## 控制协议

Godot [数据流](../src/frontend/godot/flight/stream.gd)在本机场景直连飞行服务，共享实况通过网关转发至生产者。网关 `command_ack` 只表示转发状态，执行结果以生产者回执为准。本节的数值和交付限制适用于 REBOUND 和 Rail。

```json
{
  "type": "command",
  "target": "streamer",
  "command": "maneuver.preview",
  "request_id": "unique-request-id",
  "stream_instance_id": "runtime-instance-id",
  "body_id": "ship",
  "effective_time_s": 120,
  "replace_active": false,
  "horizon_s": 3600,
  "samples": 256,
  "plan": {}
}
```

上例 `plan` 必须替换为完整方案。预览先返回 `queued: true`，完成后返回
同一 request_id 的 `maneuver_result`。成功结果包含 `preview_token`、
`context_revision`、计划 ID/revision、SI 轨迹、节点和预计结束状态。
samples 范围为 2–8192，所有天体合计最多 262144 个预览位置点，预测超时
为 30 秒，超限时缩短时域或降低采样数。

### 连续编辑与分级预览

`maneuver.preview` 支持 `purpose: "interactive" | "confirm"`，省略时仍按
`confirm` 处理。声明 `progress_protocol` 并选择 v1 或服务支持的 v2 的客户端
按[分块交付](#分块交付与结果查询)接收轨迹，显式指定用途时还会在计算期间收到
已完成部分。Godot 请求完整预览，等待最终结果，不订阅中间轨迹块。修改草稿会撤销确认资格并请求取消尚在运行的预览。

交互请求附带递增的 `edit_revision` 与稳定的 `selected_node_id`，局部轨迹
优先覆盖所选节点及其后最多 300 秒。轨迹输出最多 64 点，优先保留覆盖区间
内的事件时刻，事件过密时，全部事件仍由精确积分边界及节点记录表示。只输出
飞船、机动参考天体和观察参考天体。计算仍保留
全部引力源、动态实体、IAS15 精度和燃料规则，不因局部输出而改变物理模型。
交互结果允许在完整计划结束前返回，**始终不含 `preview_token`**。

结果携带 `snapshot_id`、`edit_revision` 和覆盖元数据：
`coverage_start_s`、`coverage_end_s`、`requested_end_s`、`complete`。
`progress: true` 表示同一请求的中间结果，终结结果不带该标记或为 false。
中间结果不释放前端在途槽位，也不能提供执行确认资格。交互结果中的完成状态
仅描述本次局部计算范围，不能替代完整计划的正式预览。

正式预览必须匹配本次请求、操控船、上下文、编辑版本、时刻和节点 ID。断线、改变草稿或恢复时间推进后需重新预览。

每个机动服务复用一个受监督的隔离预测进程，并使用有界等待需求。交互计算
默认以 150 ms 为协作预算，在积分推进边界检查预算并返回已完成的部分，
单次 IAS15 推进不能被预算中途切断，30 秒进程超时仍提供外层保护。
工作进程缓存只读 Rail 和少量节点前检查点，缓存键包含完整权威仿真状态、
运行时上下文、计划前缀、节点时刻及参考天体要求。改 Δv 可复用未变化的前缀，
改节点时刻则保守地重新建立检查点。正式预览每次恢复新权威快照，不复用
候选计划的积分终态。进程回收在后台进行，不在权威仿真循环内等待退出。

后台 future 轨迹另有独立可复用预测进程，不占用编辑器的 worker，保留总点数上限、
context 过期丢弃、30 秒超时和崩溃后重建。默认数值后端为 C++ `cde2_flight_core`：
Rail 线性采样、外部引力、推力、方向与燃料查询直接在原生力回调中计算，仍使用
vendored REBOUND IAS15。实况与隔离作业各自绑定独立的 C++ 机动会话。
每份计划按游标取得下一事件，服务端只在接受边界同步变更、节点与历史。
Python 负责准入、版本校验、确认、持久化和状态投影。执行器按预约边界切换版本。
快照保留已执行节点、活动推力签名、参考系与积分器内部状态。仅重绑相同推力时保留
IAS15 步长，修订改变推力时即使沿用同一段 ID 也要重置积分器。

正式 reference 精确停步，无事件区间每批最多 8 个输出时刻。
普通隔离预测没有剩余机动且无需保留轨迹窗口时，单次可合批至多八个滑行窗口。
单窗口仍独立封存，遇资源边界或累计工作达 5 ms 后返回宿主检查取消。
展示轨迹从已接受步采样。单组 Rail 的 FT2 与滚动 FT3 在一次请求中封存只读窗口，
最多六轮细化只查新增时刻。超预算时使用完整检查点或起始快照，重算未覆盖的区间。
事件左右侧与物理终态保持独立，不能从显示采样点恢复积分器。

### 分块交付与结果查询

预测结果不再以累计前缀反复复制。预测进程把连续 Float64 状态切成约 256 KiB 的
有序块经 IPC 交给服务，服务再按相同行数切成 JSON 块写入 streamer。每次预测是
一代：`job_id` 为原请求的 `request_id`，`generation` 为封存快照身份。中间回复带
`progress: true` 和描述符：

```json
"trajectory": {"schema": "cde2.prediction-chunks.v1", "job_id": "preview-request-id",
  "generation": "snapshot-sha256", "sequence": 0, "kind": "chunk", "start_index": 0,
  "body_ids": ["ship", "earth"], "required_ids": ["ship", "earth"], "coverage": [120.0, 480.0]}
```

上例是兼容的 v1，行块可带累计节点等元数据。服务通过
`maneuver_capabilities.progress_protocol` 声明支持 `cde2.prediction-chunks.v2`。
客户端在请求的 `progress_protocol` 中明确选择协议版本。
v2 的行块提供新增的 `times_s`、`tracks_m`、`velocities_m_s`、采样类型和覆盖信息。
`nodes`、`crafts`、`trajectory_events` 使用空数组，`final_states` 使用空对象。
这四项的完整内容按请求类型随 `kind: "final"` 返回一次。终包包含实体集合、
`total_points` 与最终覆盖区间，无需重传轨迹行。未请求分块的客户端继续接收完整结果。
两版都要等所有剩余块发完，才在成功终结时发布正式预览的 `preview_token` 与成功回执。

分块协议要求接收端逐块检查代、序号、起始索引、实体集合、时间单调、有限值与覆盖，终结清单
与已收到的点数和覆盖完全一致时，才发布完整结果和确认资格。重复、缺块、乱序、
提前终结、旧代片段或超过 262144 个位置点时，该请求以
`prediction_delivery_incomplete` 失败并需要重新预览，不拼接也不外推。失败、取消
和上下文变化都以一个失败终结关闭该代，此后迟到片段一律丢弃，服务也不再发送。
参考查询只在完整后生效。按 request_id 重放已缓存结果时，返回一个完整的终结
回复。服务每次轮询最多发出 4 个块，控制命令在两次轮询之间处理。进程间单帧写入
限时 2 秒且读端持续排空，无法写完整帧的预测进程直接退出，服务报告崩溃并重建，
不会在半帧之后追加错误帧。

`maneuver.result` 按 `target_request_id` 查询原请求的已缓存结果，不重新执行。
结果仍在有界缓存中时返回 `delivery_status: "known"` 和原结果，否则返回
`"resync_required"`，两者都附带当前 `maneuver_state`。缓存缺失不能证明命令未执行。
服务端将已验证的 Float64 块和封存元数据保留到消费者边界：终结时不重新拼接
完整数组，分块客户端只物化尚未交付的 JSON 行。缓存同时限于 4096 条和 32 MiB，
计费包含不可变块、封存元数据、请求签名和嵌套的执行状态与计划。结果重放、`maneuver.result` 和非分块客户端
按需获得完整的独立列表。修改这些列表不会改变缓存，超预算结果移除原排队回复，
查询明确要求重新同步。物理采样、事件两侧和确认资格保持原合同。
确认、修改或终止的响应超时时，客户端应按原请求 ID 查询，不能直接重发。`maneuver_event` 带递增的 `event_sequence`，
重连基线 `create_bodies` 给出切点序号，断线期间未送达的事件不补发，以基线状态为准。

### 性能诊断

[核心性能库调研与原生迁移计划](native-performance-plan.md) 记录现成库适配结论、
C++ 实施边界、分阶段验收与性能结果，Fortran 分支未启用。实现保持本页的运行合同。

[`tools/benchmarks/maneuver_preview.py`](../tools/benchmarks/maneuver_preview.py)
通过实际预测服务测量首次与连续请求，覆盖地球单飞船、长滑行三节点计划和
32 引力源的合成 Rail。它也用一次性进程执行同一计算，以单独衡量反复建进程
的成本，这组对照不等于旧版本到新版本的整体加速比。诊断不提交机动，也不
修改正式采用的 Rail 或实时运行状态。

从 Windows checkout 使用文档中的 managed WSL 诊断入口：

```powershell
.\tools\wsl\run.ps1 -WorkspaceRoot $PWD.Path -DevArguments @(
  "exec", "--", "env", "PYTHONPATH=src", "python",
  "tools/benchmarks/maneuver_preview.py", "--repeats", "20",
  "--output", "temp/reports/maneuver-preview.json"
)
```

报告区分恢复、积分采样与服务响应时间，不含网关传输或 Godot 绘制。诊断不能替代完整门禁。

## 运行时命令

| 命令 | 行为 |
|---|---|
| `maneuver.status` | 查询实例、能力、仿真时间和飞船实际执行状态 |
| `maneuver.preview` | 隔离进程中预测完整候选，不修改实际飞船 |
| `maneuver.cancel_preview` | 按 `prediction_request_id` 取消本目标的指定预测，不改变实际飞船或已确认方案 |
| `maneuver.commit` | 用 preview_token 确认新方案 |
| `maneuver.update` | 用 replace_active 预览的 token 确认未来修改 |
| `maneuver.abort` | 终止目标的活动方案与待生效修改 |
| `maneuver.result` | 按 `target_request_id` 查询原请求的已缓存结果，不重新执行 |
| `maneuver.save/list/load` | 保存、列出或装载方案文件，不点火 |

确认只携带 token、body_id 和相关请求/实例字段，运行时以预览中保留的完整
方案为准。request_id 重试具有幂等性，同一 ID 改变内容会被拒绝。
实例变化、拓扑/控制上下文变化使预览失效。晚于生效时间的确认返回
`preview_expired`，不能悄悄把点火时间移到“现在”。

主要拒绝码包括 `units_required`、`units_conflict`、
`integrator_required`、`ineligible_target`、`frame_mismatch`、
`time_coverage`、`stale_preview`、`preview_expired`、
`revision_conflict`、`revision_pending` 和预测失败/超时。
错误回复保留请求、目标和实例关联信息，前端不得接受不匹配的预览结果。

实际状态通过 `maneuver_state` 和普通位置/速度数据帧回传，执行完成、失败、
终止通过 `maneuver_event` 回传。连接中断后 Godot 清除本地令牌，重新接管共享飞船时查询当前状态，不自动重发确认。

## 保存与迁移

保存文件在 `<DataRoot>/maneuvers/<plan-id>.json`，用临时文件、fsync 和
原子替换完成，单文件最多 1 MiB。它只保存可移植方案，不保存运行时 token、
自动点火时间、进程身份或继续执行指令。重启后装载为草稿，需要重新选择
运行时目标、绑定惯性系、预览并确认。

Operator 提供经过本地会话鉴权的文件接口，工作流停止时也可使用：

- GET `/api/operator/v1/maneuvers/plans`
- GET `/api/operator/v1/maneuvers/plans/{plan_id}`
- PUT `/api/operator/v1/maneuvers/plans/{plan_id}`

Operator 配置使用 `operator/config-v4.wsl.json`。旧 v1–v3 文件只读迁移，
旧 GMAT 配置不带入 v4，显式 `future.gmatUnits` 转换为
`streamer.inputUnits`，future backend 统一为 native。v3 自选 WSL 路径与
可移植设置保留。旧安装、环境和凭据不会自动删除。

## 节点编辑接口

[`ManeuverEditorPort`](../src/frontend/src/types/maneuvers.ts)保留类型合同。Godot 表单与[地图手柄](../src/frontend/godot/flight/node_gizmo.gd)直接编辑同一份草稿，拖动不改变实况。节点投影包含稳定的 `node_id/segment_id/plan_id/revision`、`time_s`、`position_m`、`velocity_m_s`、惯性方向、可选 RTN 基底、Δv、持续时间和可编辑能力。节点位置来自预览中的事件开始状态。轨迹与节点按双精度 SI 减去同批参考状态，再做显示缩放。

### 编辑参考查询与预测状态

`maneuver.reference` 是只读、无 token 的关联查询，沿用 `maneuver_result` 外层。
输入包含目标、`effective_time_s`、`horizon_s`、`samples`、`reference_body_id`、
可选 `view_reference_body_id`、候选 `plan`、`replace_active` 和 `before_segment_id`。
无候选计划时从权威快照预测，指定节点时只执行它之前的计划前缀，随后滑行。
修改中的旧计划执行到未来生效边界，其间耗油保持完整。空前缀仅在隔离预测子进程
内部采用零效应占位段，用户计划、节点输出和计划存储均不会出现占位段。

结果的 `reference` 包含双精度 `times_s`、SI `tracks_m` 与 `velocities_m_s`，
覆盖目标、物理参考天体和观察参考天体。正式 preview 也保证采样这些必需天体。
正式节点的 `reference_states` 给出所需天体在点火前同一事件时刻的位置和速度，
用于精确坐标转换。
查询不创建确认 token、不增加控制 context、不改变实际飞船或燃料，计算仍使用
现有 IAS15 预测进程和采样/超时限制。一个参考查询可等待在途预览完成，较新的
等待查询替换较旧等待查询，但参考查询不能中断正式预览。

## Rail 外力与当前数值默认

Rail native context 已关闭零质量动态体之间的无效内部成对引力，绑定及
`reset_integrator()` 后恢复 `gravity=none`，外部 Rail 引力和机动附加力继续生效。
普通 REBOUND 场景保留真实内部引力。相关恢复与实时/预览一致性由
`tests/native/test_flight_core.py` 和完整机动门禁验证。

当前采用 native IAS15 接受步轨迹采样和 `single-v1` 动态体组。新生成 Rail
默认采用 `hermite-v1`、120 秒节点，这是基于当前 28 天体/365 天数据的精度修复，
加载和预测成本见[Rail 精度修复报告](orbital-rail-accuracy-repair.md)。已有 Rail
继续由文件中的格式/策略决定，旧配置保留原生成参数，在星历页选择 120 秒
Hermite 参数、重新生成并显式采用，才会更新正式数据。替换当前 Rail 时保留
播放速度、输出频率和预测工作量，仅按新文件覆盖范围截短过长的预测窗口。
P4 的历史性能出口仍未通过，本次按精度预算采用不改变该记录。P5 分组继续是
显式实验选项。
正式 reference 仍从隔离快照精确推进，内部 `exact-output-stops` 与
`CDE2_FLIGHT_BACKEND=python` 保留用于回归/诊断，不作为原生失败的自动回退。
Python 诊断和实时 Rail 适配共用源、单位及力规则。原生会话负责推进和燃料结算，
服务只发布已经接受的结果。

Rail 的 FT2 全量和 FT3 增量预报共用 [C++ 批量采样](../src/native/jolt_consumer/flight_core/forecast.cpp)。
采样器只读已验证的文件描述符，按飞船相对参考天体的位置、速度和角速度选择显示时间。
显示网格不会增加 IAS15 的物理停点。FT3 只补齐新增的星历时间段，飞船每次重新预测。

策略切换须在共同已接受边界完成并使旧 preview/token 失效。分组退回单组保存
已消耗燃料、历史和未来 revision，Hermite 退回线性必须明确采用已验证的旧文件，
不能修改文件标签来重新解释相同数据。P6 的采用范围和实测见
[收敛与回退记录](orbital-mechanics-p6.md)。

分组事务成功要求所有子 IAS15 会话实际接受到精确共同 `target`，再更新父镜像，
由父镜像绑定的原生会话统一提交该时间的冲量、燃料与 revision。事件左侧的子积分器
状态和右侧父镜像各自保持含义，展示查询不得修改子求解器。失败仍回滚所有子组，
目标之前的 USER/资源停止不能提交部分 epoch。2026-10-12 的
[终点修复记录](orbital-mechanics-grouped-endpoint.md)明确了 strict independent
入口、真实剩余区间积分、封存覆盖与序列化合同，20 项新增定向回归及本轮完整
根 gate 已通过。该独立正确性修复已完成，H3 默认性能护栏仍未决。
普通 REBOUND `integrate` 的既有终止行为、IAS15 算法/epsilon 和分组默认状态保留。

## Godot 本机场景的选窗和机动

Operator 启动的飞行窗口进入本机场景后，通过本局授权的回环连接向
[FlightPlanner](../src/cde2/game/flight_planner.py) 发命令。选中、聚焦、显示原点和接管各自独立。
提交用 `body_id` 指定操控船，各节点的 `direction.reference_body_id`
指定 RTN 参考，`view_reference_body_id` 只选择观察原点。

「快捷机动」的本船、目标可按编号或名称搜索。选船和交换角色仅改变本次规划。
点击「接管本船」并收到匹配的新物理帧后重新选窗。候选默认预览到预计到达后
120 秒，受本局星历终点限制。「完整预览候选」只创建预览，玩家仍需核对后确认。

「手动机动」的面板与轨道图共用当前节点的三个速度分量和时间偏移。手柄颜色按
R/T/N 或 X/Y/Z 对应，中心时钟沿轨道切线改变理想脉冲时刻。侧栏滑条双击归零。
编辑立即撤销先前的预览授权。首次脉冲可用原轨迹定位，后续脉冲依赖前序机动，
需要完整预览。被天体遮挡时可点击「定位节点」改变视角。手动草稿可选松手后
自动重新预览，选窗候选需手动预览。

**手柄和发动机**　每个 Δv 手柄定义一次理想瞬时变速，完整预览在同一物理快照上分别推演紫色虚线的理想轨道和橙色的真实推力轨道。手柄仍定位在理想轨道上。「点火前」「关机后」跳转到实际燃烧区间的两端。确认框列出每段的开始和结束时间以及推力，自动模式还显示惯性方向。默认推力取自[船型](../resources/ships/catalog.json)，普通船为 120000 N。

- **自动拟合 · 持续点火** 是普通 Δv 手柄与快捷选窗的默认执行方式。[拟合器](../src/cde2/maneuvers/burn_fit.py)按各段起始质量、比冲和推力，用火箭方程算出时长，以加速度加权的平均时刻对齐脉冲，保留后续燃烧所需时间。隔离进程从同一快照反复用 IAS15 核对位置与速度，至多迭代五轮。单节点可调整推力方向、时长和时刻，多节点调整最后两段的方向与时长。每段自动推力保持拟合出的惯性方向，未建模发动机转向延迟。
  [C++ 拟合内核](../src/native/jolt_consumer/flight_core/burn_fit.cpp)负责燃烧排程、差分、加权最小二乘和回溯。每个候选由隔离预测进程同步复算，取消和传播错误会终止拟合。小矩阵使用 Jacobi SVD，与 Python 诊断路径比较时以复算的终点误差和燃料为准，迭代次数可能不同。
- **舰队试算** 在没有活动计划或预约修订的独立 Rail 舰队中，拟合器可只保留本船、需要的动态目标和全部 Rail 引力源，反复试算惯性燃烧。差分对成员、组合刚体和分组求解沿用完整世界。初值和候选终值均用完整世界复算。两次检查中任一位置差达到 1 mm、速度差达到 0.001 mm/s，或加权目标变差时，改用完整世界重新拟合。最终轨迹和正式接触复核始终覆盖全部参与者。
  当完整预览与终点复算从同一快照起步、直到最后一次脉冲或关机都只在相同物理事件处结束积分时，拟合器可以复用该事件后的完整状态。它从此处独立推进到精确的比较时刻，预览保留自己的时间窗。若中途已有额外的窗口边界、记录空间耗尽、方案方向重新归一化后变化或只读缓存命中，终点从原快照复算。显示插值不参与误差判定。
- **手动 · 沿船头点火** 按相同质量与 Δv 模长安排燃烧，方向跟随本船 −Z 轴。预览依据当前姿态与转向指令，转向曲线每段最多 5°。确认前改变姿态须重算。执行中可用天球转向，更新只影响尚未飞过的区间，实际航迹可以偏离预览。
- **瞬时脉冲 · 开发** 可直接执行手柄脉冲。混合计划和高级 JSON 按原节点类型执行。未声明拟合能力的运行时保留原协议。2000 船交会基准保留固定脉冲，1000 船持续燃烧基准直接指定各船的持续推力。

预览分别显示手柄目标 Δv、实际累计推进 Δv，以及指定比较时刻的位置与速度偏差。有限推力不能保证整条轨道重合。快捷选窗优先满足到达位置与指定的相对速度，飞掠可放开速度约束。到达约束误差与两条轨迹的偏差分开显示。推力不足以在可用区间内完成、燃料不足或 Jolt 复核未通过时，无法确认该方案。

手动计划支持惯性或 RTN 脉冲，以及给定时长、起始和结束推力的线性燃烧。通过「高级 JSON」可粘贴完整 v1 计划，或编辑多关键点推力曲线、方向曲线、目标点和 VNB。复杂草稿只显示节点摘要，重新进入 JSON 可编辑全部节点。无效结构不会替换草稿，物理和覆盖限制由后端验证。`maneuver.save/list/load` 使用同一个 DataRoot 计划库，保存副本分配新 ID，载入不会调度执行。

修订预览显式发送 `replace_active=true`，沿用执行中的计划 ID，版本加一，`effective_time_s` 必须在未来。节点时间相对该边界。完整预览和隔离 Jolt 复核通过后，确认发送 `maneuver.update`。中止需要当前计划 ID、版本和 `confirmed=true`。执行历史和燃料消耗不可撤销。

本机 Godot 的 `flight.window`、`maneuver.preview` 和 `maneuver.abort` 需要当前暂停帧的整数
`basis_frame_sequence`、`basis_context_revision` 和 `origin_revision`。
从候选格点生成计划时，`constraint` 也保留选窗时的三项值。服务端先核对会话和帧，
对于普通草稿，再将与当前时刻相差不超过 8 个浮点间隔的 `effective_time_s`、候选 `epoch_s`
还原为服务端时刻。节点的 `start_s` 仍相对该时刻。实际换帧、换原点或计划变更后须重新预览。
时间滑块在拖动期间只处理相对窗口起点的秒数。点火边界可通过节点 ID 和事件侧精确查询。

1. 暂停后用快捷入口选择同一主星的两艘船。只读 `flight.window` 接受
   `departures_s`、`arrivals_s` 两组绝对仿真秒，每轴 1–21 个采样点。
   距离按 `clearance_m` 指定表面净距。省略 `relative_velocity_m_s` 表示
   允许任意通过速度，明确填入三个零才要求到达后同速。零净距要求 Jolt
   核实首次接触，同时指定速度会保留两项约束。还可设 `budget_m_s`、
   `position_tolerance_m` 和 `speed_tolerance_m_s`。
2. 隔离预测包含目标已确认的计划。窗口使用随主星平移的惯性轴，在每对时间上
   用零圈 Lambert 转移估算出发与可选的到达匹配脉冲。C++ 每次扫描一行，最多 21 列。按行收到
   `maneuver_result` 的 `progress` 和 `cells`，最后一条带 `complete`。
   `estimate`、`order`、`budget`、`surface`、`coverage`、`no_solution`、`failed`
   分别表示粗估、时序错误、超预算、近心点净空不足、缺少预测、无解或数值失败。
   按主星的半径和引力参数计算转移轨道及匹配末速后的近心点高度，取较小值
   `periapsis_altitude_m`。高度须严格大于本船的外伸半径，含对接端口。
   这项检查覆盖整条瞬时轨道，即使飞船在当前窗口内不会经过近心点也适用。
   红色斜线格点不提供机动节点。该约束不额外假设大气层厚度。
   `flight.cancel_window` 停止当前扫描。最早和最低只在已算可选格点中比较。
   全程不扣油、不调速、不生成可执行令牌。
3. 确定格点后把全部 `segments` 和 `constraint` 放入一份草稿。可编辑独立的
   惯性或 RTN 脉冲，修改或放弃候选不会修改已确认计划。完整
   `maneuver.preview` 复用原生 IAS15 预测进程。额外的 `target_body_id`
   和最多 16 个 `watch_ids` 对象会随本船、主星和显示原点一起返回位置和速度。
   同秒点火前后分别取 `trajectory_events.left` 和 `right`，连续段按 Hermite
   曲线及其导数取值。FT1 只插值位置，超出覆盖的读数留空。
4. `review` 给出 Δv、预计燃料、到达残差、最近净距和首次接触。误差比较
   使用未舍入值。[原生复核](../src/native/jolt_consumer/flight_core/review.cpp)按事件左右极限构造相对三次曲线，
   检查各段端点和驻点求最小距离，按时间顺序每批最多输出 64 段扫掠线段。碰撞预览仅接受
   Jolt 对隔离轨迹分段扫掠的回执。首次接触后截断预测，不预测后续动力学。
   近距 `port_mm_s` 平移输入按照同时刻目标接口姿态转换，转向或切换接口后需重算。
   快捷候选在编辑和拟合后重新核对理想脉冲轨道和实际关机轨道的近心点，并检查
   两条连续轨迹在预览范围内的最低高度。`review.periapsis_altitude_m` 为执行轨道
   最低近心点高度，`min_altitude_m` 为执行预览内船心距地表的最低高度。拟合时
   另给出 `ideal_periapsis_altitude_m`。`surface_clearance_m` 取以上各项和理想预览最低高度的最小值，
   再扣除本船外伸半径。净空不足时只返回规划失败原因，不生成实飞事件。默认自动点火的
   原始候选若未通过净空复核，返回选窗后标为 `surface_review`，本轮排序跳过它。
   `review.failures` 非空时只能查看结果，需要重新选窗或调整草稿。
5. 用户核对后明确确认才可发送 `maneuver.commit`。令牌仅限原会话、操控船、
   时刻和上下文，保留至多 8 份已复核结果，最长 120 秒。提交成功用
   `accepted_nodes` 列出全部已接受节点，实际执行时另发逐节点
   `maneuver_event`，实际接触只看世界的 Jolt 事件。CLI 提议由单独的
   预览服务处理，玩家拒绝提议或关闭草稿都不会自动执行。

玩家与 CLI 共用的复核队列上限为 4 项、128 MiB。工作进程传播全部参与者，
以保守包围范围筛选后提交 Jolt 复核，未订阅的船也能阻止确认。复核通过并核对
上下文、暂停时刻和适用的接口状态后，服务才登记令牌。运行中的复核被取消后，
其资源继续计入队列直至退出，迟到结果不会再次终结。实况在已同步边界暂存
IAS15 窗口，Jolt 查询失败时回滚该窗口及其待发事件。普通接触只记录事件，时钟、
机动与燃料结算继续。已授权的接口接触需要在命中时刻核对锁定条件。

## 验收合同

完整 `cde2.ps1 test` 同时执行既有 Jolt/Playwright 门禁和原生机动验收：

- 解析火箭方程、曲线燃料和单位换算。
- 地球轨道一小时、不同输出步长的预览/实际执行偏差小于 0.1 m 和 1e-4 m/s。
- REBOUND/Rail 真实 TCP 暂停规划、运行中预约、确认、未来修改边界与燃料。
- 过期、重复、乱序或目标不符的确认，预览进程崩溃后实际运行继续。
- 100 次连续预览、提交、执行并回收预测进程。
- Godot 无窗口验收覆盖本机与共享的节点编辑、手势取消、计划库、确认和断线清理。
- 预测分块缺最后块、提前终结、重复、乱序、旧代、实体或覆盖不符、非有限值时不发布
  完整结果，取消或上下文变化后不再发送旧代片段，IPC 字节随输出量线性增长。
- 展示 TCP 慢读端不阻塞推进且队列有界，REBOUND/Rail 断线后继续推进，重连先收到
  基线，丢失的命令响应经 `maneuver.result` 找回，超出窗口时要求重同步。

这些测试缺失或被跳过都不能满足完整门禁。`test -Quick` 是编辑循环检查，
不替代完整测试。
