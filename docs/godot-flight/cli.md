# Godot Pro · 会话 CLI 与观测接口

**协议 v1。** 在本机太阳系场景中，F2 打开状态页，F3 打开会话终端。月轨教学与共享实况共用 Godot 菜单和会话切换，但只有本机仿真提供 F2 和 F3。这里的 AI 指消费 JSON 的外部程序，项目不包含模型服务。观测由同一份 [Python 实现](../../src/the_orbit_game/game/flight_observation.py)求值。F2 可固定一份观测、比较同对象同主星下总能量的变化，复制保留双精度的 JSON，或复制查询命令。固定读数不暂停本局。

[完整观测样例](observation.json)与 [JSON Schema](observation.schema.json)描述同一份数据。样例为手工构造的 SC-37 地球轨道状态，采用[示例星历](../../examples/inputs/solar_system_de440.json)的历元和轴向、[天体常数表](../../resources/ephemeris/body_constants.json)中的地球质量。它用于检查字段、数值和界面映射，未从实机采集。

## 1. AI 先读取什么

一个只读客户端能完成整个过程。以下命令可在游戏终端内逐条输入，也适用于已连接当前会话的外部终端。

```text
describe
list --type ship
observe SC-37 --origin earth --primary earth --fields state,elements,energy,attitude,mass
observe SC-37,SC-64 --origin SC-64 --primary earth --fields state,elements
watch SC-37 --origin earth --primary earth --fields energy,attitude --hz 2
```

- `describe` 返回版本、会话标识、操作示例、常用参数类型、字段组、单位、权限、数据来源和订阅上限。各字段的含义见第 2 节。
- `list` 返回稳定 ID、类型、名称和每个对象的能力。支持 `--offset 0 --limit 128` 分页、`--type ship` 或 `--type body` 分类和 `--primary earth` 筛选。命令按稳定 ID 操作。
- `observe` 返回一次同帧快照，最多 128 个对象。第四行示例中，位置和速度均相对 SC-64，根数仍按各船相对地球的状态求出。更改镜头、聚焦或观察参考系不会改写该请求。
- `watch` 先发一帧，随后只在帧号、上下文版本或暂停状态发生变化时发送，`--hz` 取 0.1–10，默认 2。频率按墙钟限制，采样时间取自仿真。外部订阅在 `skipped` 中报告两次交付之间跳过的帧数。每个终端同时运行一个订阅，Ctrl+C 结束订阅。机器客户端可以另开进程查询回执或独立订阅。
- **控制输入量**　先看名册，再按任务读取少数对象和字段组。紧凑视图只需 `elements,energy`。需要核算时加 `state,mass` 并令 `--origin` 与 `--primary` 相同。首版无需传输全体轨迹、渲染网格或每个屏幕刷新帧。

### 在机动节点查看其他对象

```text
observe SC-37,SC-24,SC-58 --origin earth --primary earth --fields state,attitude,mass --preview D-07 --node N01 --edge start --side before
observe SC-37,SC-24,SC-58 --origin earth --primary earth --fields state,attitude,mass --preview D-07 --node N01 --edge start --side after
observe SC-37,SC-24 --origin SC-37 --primary earth --fields state --preview D-07 --at 2040s
```

- `D-07` 为示例。请换成机动预览就绪回执里的 `preview_id`，或从 F2 显示草稿预测时复制查询。这里 N01 在相对仿真起点 2040 秒时开始。首两行取同一节点的点火前后。第三行按时刻求状态，落在事件上默认取即将执行该事件前的一侧。同一时刻有多个节点时要指定 `--node`，持续推力结束可用 `--edge end`。
- 消息外层带 `preview_id`、`snapshot_id`、`plan_revision`、`branch`、`node_id`、`side`、覆盖区间和采样来源，正文沿用观测结构，`source` 为 `preview`。`frame_seq` 指向预览依据的已发布帧，`t_s` 为实际查询的预测时刻。订阅当前状态不会跟着玩家的鼠标移动。
- 已失效或被回收的预览返回 `stale_preview`，超出覆盖返回 `outside_coverage`。每个 ID 对应一份已完成的预览。可以在查询前勾选关注对象并重新预览，未包含的对象和缺失的预测姿态、燃料按字段返回空值及原因。查询不会产生执行令牌。
- **范围。** 本版 CLI 支持当前状态和经复核的机动草稿取样。窗口格点比较、原始预测线浏览、多节点编辑与提交留在 Godot [机动规划](../native-maneuvers.md#godot-本机场景的选窗和机动)界面。终端独立预览单个 RTN 脉冲，不改写界面上的多节点草稿。

## 2. 如何解释同一帧

`session_id` 标识本局，`frame_seq` 标识一次发布，`context_revision` 标识影响控制的上下文版本。暂停时目标姿态等信息仍可变化，时间相同的两帧不能靠时间戳合并。`t_s` 是仿真相对秒。只有来源提供 `time_basis` 时才可换算绝对时间。保留 `source`，分开场景、实况、练习、预测和回放。

| 字段组 | 机器读数 | 玩家读法 |
| --- | --- | --- |
| `state` | `position_m`、`velocity_m_s`，相对 `origin_id`，沿 `axes` 所指的惯性轴 | 位置、速度三分量。先在双精度下相减，再换 km 和 km/s |
| `elements` | 半长轴 `a_m`、偏心率 `e`、倾角 `i_rad`、升交点经度 `node_longitude_rad`、近心点幅角 `argp_rad`、真近点角 `true_anomaly_rad`，另给近远心距与周期 | 根数相对 `primary_id`。示例的轴为 ECLIPJ2000，Ω 从黄道参考方向量起。角度显示为度。近远心距从主星中心量起 |
| `energy` | 比动能、比势能、比轨道能（J/kg）及航天器轨道机械能（J） | 用 MJ/kg 与 GJ 显示。能量始终相对明确的主星，不能混入整个仿真系统的能量 |
| `mass` | 同帧 `dry_kg` 与 `fuel_kg` | 给出当前物理质量。试验粒子的引力质量可以为零 |
| `attitude` | `q_xyzw` 为当前姿态，`target_q_xyzw` 为已接受的目标姿态，`angular_velocity_body_rad_s` 为机体系角速度 | 两列四元数并排。显示剩余转角、命令状态和最近请求 ID。未发送的草稿只作本地叠加 |

**轨道计算。** 在同一帧按物体与主星之差取得惯性轴下的 r 和 v。用场景给出的有效 `mu_m3_s2` 计算瞬时密切轨道，复用[已有根数计算](../../src/the_orbit_game/runtime/orbital.py)并显式选择主星。核对[帧编码](../../src/the_orbit_game/game/flight_session.py)携带的主星、单位和历元，不能默认名册首项正确。比轨道能 ε = |v|²/2 − μ/|r|，轨道机械能 E = (干质量 + 剩余燃料) × ε。两者描述指定主星下的瞬时二体关系。多体扰动和机动下可以变化，轨迹预测继续使用现有运行时。参考 [JPL 对密切轨道输入和退化情形的说明](https://naif.jpl.nasa.gov/pub/naif/toolkit_docs/C/cspice/oscelt_c.html)及[轨道比能公式](https://orbital-mechanics.space/constants-of-orbital-motion/energy-is-conserved-in-orbital-motion)。本接口第六根数采用真近点角。

**姿态计算。** 约定右手系、Hamilton 乘法、向量部在前、标量部在末。四元数把舰体系主动旋转到 `axes`，即 `v_scene = q · (v_body,0) · conjugate(q)` 的向量部。舰首 −Z，舰背 +Y，右舷 +X。q 与 −q 等价，跨帧保持符号连续。完整姿态剩余转角取 `2 acos(clamp(abs(dot(q,target_q)),0,1))`。角速度单独来自运行时，不从未标明时序的相邻帧猜测。外部接入必须核对[四元数顺序与旋转约定](https://naif.jpl.nasa.gov/pub/naif/toolkit_docs/C/cspice/q2m_c.html)。

**缺失值。** 未请求的组省略，已请求却不可用的组或字段返回 `null`。每个对象的 `issues` 列出字段路径和稳定原因码。有效零值照常保留。界面显示破折号和原因。禁止输出 NaN、Infinity 或用猜测值填空。

| 情况 | 处理 |
| --- | --- |
| 缺少物理单位、有效 μ 或同帧主星 | 受影响量为 `null`，给出 `units_unknown`、`invalid_primary` 或 `missing_sample`。缺少质量时仅总机械能不可用，比能仍可返回 |
| 圆轨道、赤道面轨道 | 分别标出近心点或升交点未定义，依赖它的经典角度留空。保留状态向量。近退化时标注精度风险，不把底层的约定零值解释成实际测量 |
| 抛物、双曲或径向退化 | 无有限半长轴时留空。无远心点或周期时两者留空。径向退化只保留能可靠求出的量，逐项给出原因 |
| 缺少权威姿态 | `attitude: null` 并标出 `attitude_unavailable`。旧[粒子输出](../../src/the_orbit_game/streams/rebound.py)中的固定单位四元数和[窗口本地目标](../../src/frontend/godot/flight/main.gd)不能当作实测姿态。有来源证明的真实单位四元数则有效 |

```json
{"body_id":"SC-64","attitude":null,"issues":[{"field":"attitude","code":"attitude_unavailable"}]}
```

上例只展示请求了姿态的单个 `bodies[]` 成员。

## 3. 外部终端和机器调用

**接入已有会话。** 从 [Operator 启动 Godot](../../QUICKSTART_zh-CN.md)，进入本机太阳系，按 F2。在「本局可读 ID」中填写 `earth,SC-37,SC-64`，也可留空开放本局名册。读数需要的原点和主星也要加入名单。点击「启用本局只读接入」，再点「复制 WSL 连接命令」。在同一 WSL 发行版、同一用户的终端中执行剪贴板命令，路径和 Python 解释器由运行中的[飞行进程](../../src/the_orbit_game/game/flight.py)提供。首次启用无需接管飞船。所有外部客户端共享本次授权，修改名单需先关闭再启用。

| 用法 | 结果 |
| --- | --- |
| 直接执行复制的命令 | 交互提示符。输入 `describe` 开始，输入 `exit` 退出 |
| 在复制的命令后追加 `--once 'state SC-37 --ref earth'` | 输出一行 JSON 后返回。若命令为 `watch`，持续输出到 Ctrl+C 或断线 |
| 追加 `--jsonl` | 每行读取一个请求。接入客户端会填入缺省的 `session_id`。显式传入过期会话会被拒绝 |

本机通信只使用鉴权的 `127.0.0.1` 会话端点，凭据随局失效，不放进命令历史、截图、日志或 AI 消息。用户能查看、收回连接权限。关闭外部接入、返回菜单、重开或切换实例即解除绑定。收起命令行只改变界面。控制台只解析已登记的模拟器操作，不执行系统 shell。

**JSONL。** 每行一个 UTF-8 JSON 对象。标准输出仅含结构化消息，诊断写标准错误。附加完成后先用 `describe` 取得当前 `session_id`。下面演示只请求比能所在的字段组，回执中的 `data` 满足[观测结构](observation.schema.json)。完整字段见[同一帧样例](observation.json)。

```jsonl
{"v":1,"request_id":"Q-08","session_id":"S-04","op":"observe","args":{"body_ids":["SC-37"],"origin_id":"earth","primary_id":"earth","fields":["energy"]}}
```

```jsonl
{"v":1,"request_id":"Q-08","ok":true,"status":"complete","data":{"schema":"the_orbit_game.flight.observation.v1","session_id":"S-04","frame_seq":1842,"context_revision":9,"t_s":378.4,"paused":true,"source":"scenario","time_basis":{"type":"seconds_since_epoch","unit":"s","epoch_utcgregorian":"21 May 2026 00:00:00.000"},"axes":"ECLIPJ2000","origin_id":"earth","primary_id":"earth","mu_m3_s2":398600408823999.94,"bodies":[{"body_id":"SC-37","energy":{"specific_kinetic_j_kg":27122312.564213,"specific_potential_j_kg":-54201144.685408644,"specific_orbital_j_kg":-27078832.121195648,"orbital_j":-324945985454.3478},"issues":[]}]}}
```

**建议与执行分离。** 外部连接默认只读。玩家可以只给某艘船开放建议和预览，外部建议独立保存，标明来源、依据帧和过期状态。即使客户端有建议权，也不能替换正在编辑的玩家草稿。下例用 RTN 三分量提出一次单脉冲预览请求。只读连接会收到第二段响应。

```jsonl
{"v":1,"request_id":"A-12","session_id":"S-04","op":"maneuver.preview","basis_frame_seq":1842,"context_revision":9,"args":{"body_id":"SC-37","node_id":"N01","reference_body_id":"earth","frame":"RTN","offset_s":120,"dv_m_s":[0,98,0],"isp_s":300}}
```

```jsonl
{"v":1,"request_id":"A-12","ok":false,"status":"rejected","error":{"code":"permission_denied","required":"propose","retryable":false}}
```

提出建议前请暂停并接管指定船。F2 中按需要勾选「定向建议」或「机动预览」，点「更新」将权限授予该船。重新执行 `describe` 或 `observe`，把示例中的会话、帧号和上下文版本替换为本局数值。授予权限后使用一个新的请求 ID。文本终端也能提交相同建议，以下两条示例分开试用，每次取最新依据帧。

```text
propose.point SC-37 --frame RTN --ref earth --az 21.2deg --el 13.8deg --basis 1842 --revision 9
maneuver preview SC-37 --node N01 --frame RTN --ref earth --offset 120s --r 0m/s --t 98m/s --n 0m/s --isp 300s --basis 1842 --revision 9
```

机动预览先返回 `queued`。外部客户端用 `result A-12` 或下面的 JSONL 查询后续结果，查看回复中 `data.status`。完整预览通过后为 `preview_ready`，含预计耗油、节点时刻、方向和建议 ID。Godot 弹窗中玩家可确认执行或拒绝。定向建议为 `proposed`，同样需要玩家确认。机动令牌只在服务器内部使用。确认后的机动先为 `accepted`，实际点火后为 `executed`，带节点、时刻和剩余燃料。查询定向进度用 `observe` 的 `attitude` 组。

```jsonl
{"v":1,"request_id":"Q-09","op":"result","args":{"target_request_id":"A-12"}}
```

本局终端一次允许一条待处理建议。超过 120 秒、依据帧变化、换船、收回权限或令牌过期都需重新提议。收回接入会断开所有外部连接并封存旧回执。重复同一写请求 ID 可查当前回执，变更内容会返回 `request_conflict`。外部和玩家终端各保留 16,384 条写请求额度，达到上限后仍可在窗口中关闭接入。连接中断后先读状态和回执，客户端不会自动重放建议。

## 4. 玩家如何精确操作

```text
focus earth
reference SC-64
pilot SC-37
state SC-37 --ref earth
point SC-37 --frame RTN --ref earth --az 21.2deg --el 13.8deg
maneuver draft SC-37 --node N01 --frame RTN --ref earth --offset 120s --r 0m/s --t 98m/s --n 0m/s --isp 300s
maneuver preview SC-37 --node N01
result P-18
```

- **观察与接管。** `select`、`focus`、`reference`、`pilot` 和 `target` 对应五种独立选择。玩家终端的 `state` 是观测摘要，`--ref` 只指定此次读数的参考天体。终端、列表和右键菜单共用相同的动作定义。按 Tab 补全 ID 和参数，上下键浏览历史，`help point` 显示单位与示例。
- **指定方向。** 内置玩家命令 `point` 仅作用于已接管的船。沿用[天球轴约定](../../src/frontend/godot/flight/geometry.gd)，地球 RTN 下方位角从 +T 朝 +R 增大，仰角朝 +N 为正。按指定采样帧转换为惯性方向后保持。省略滚转沿用最短转动，需要时加 `--roll -7deg`。场景惯性系可用 `--frame inertial --vector x,y,z` 或 `--frame inertial --quat x,y,z,w`，其中字母替换为有限数值。三种表达互斥。四元数指定完整目标姿态，向量只指定舰首。外部 `propose.point` 产生待采纳建议。
- **输入约束。** 文本命令中带量纲参数显式写单位，数值框使用旁边标出的单位。机器接口固定用 SI 和弧度，以字段后缀标明。拒绝非有限数、零方向、零四元数、超出 ±90° 的仰角和退化的 RTN。合法向量、四元数归一化后回显。角度输入更新位置标记，阅读根数和能量不会改变物理状态。
- **机动**　三分量按 R、T、N 排列，模长为 Δv，非零时归一化为节点方向。`offset` 指相对方案生效时刻的理想脉冲时刻。本机终端编辑单个 RTN 手柄，按船型推力自动拟合持续点火。玩家核对点火时刻、时长、推力、偏差和耗油后才能确认。回执在整段完成后标为 `executed`。多节点草稿在「手动机动」里整体预览并确认。「高级 JSON」支持完整曲线，执行能力由对应的仿真服务决定。详见[原生机动协议](../native-maneuvers.md)。
- **回执。** `accepted` 只表示已接受。示例中 P-18 在暂停时被接受，继续后才会转向。目标到达、机动执行或失败由运行时另行回报。控制请求绑定会话、操控船和上下文。无权、换局、依据帧丢失、能力缺失或输入非法时给出可区分的错误。相同请求 ID、相同内容只取原结果，换内容则拒绝。丢失确认回执时按 `result` 查询，映射到现有 `maneuver.result` 或会话回执记录。断线后先重新获取状态，不自动重发写入。

## 5. 验收

1. 用独立进程只靠 `describe`、`list`、`observe`、`watch` 读取两艘船，不依赖窗口焦点或屏幕内容。核对同一帧完整数据和按组裁剪后的数据。命令行与界面复制的 JSON 使用同一数值，显示舍入不影响复制精度。
2. 用样例的位置和速度重建六根数、周期和比能，用质量核算总机械能。把两个四元数分别作用于 −Z，再转回 RTN，应得到当前 −18° / +5° 与目标 +21.2° / +13.8°。取反四元数后结果相同。验证缺失姿态、圆轨道、赤道面、逃逸轨道和无单位来源。
3. 同帧单击、角度、向量和命令行指定相同舰首。验证输入法回车、滚转、暂停恢复、拒绝建议、同 ID 重试、改主星、重开、断线和预览过期。验证百船订阅下慢读者不会阻塞积分或丢失命令回执。
4. 将节点前、节点后、指定时刻的 CLI 输出与同一预览的界面读数比对。覆盖多个目标、重复时刻、原轨迹和草稿、过期标识、缺失姿态与中断覆盖。不得影响实况订阅或改变已确认的机动。
5. 外部只读账户无法改变视图、选船、时钟、姿态或轨迹。授权建议后跑通「观测 → 预览 → 玩家采纳 → 明确确认 → 回读实际执行」。拒绝或过期路径的执行次数为零。
