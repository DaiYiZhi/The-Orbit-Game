# 本机物理会话

[English protocol reference for mod authors](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/mod-protocol.md)

[Orbit 桌面启动器与 Godot 视口](../docs/desktop.md)会为每次运行创建独立服务。Windows 使用 Winsock 和 BCrypt，Linux 使用 POSIX 套接字和 OpenSSL。实时推进失败时服务器发送带 `error=step_failed` 的暂停消息及最后成功状态，允许停用错误来源后继续。

`orbit_server` 是单客户端、单写入者的独立 C++ 服务。仅绑定 `127.0.0.1` 上的系统分配端口。每个成功认证的连接获得一个初始暂停的空 N 体世界。关闭连接会释放世界及其模块实例，服务随即允许另一个连接。新连接不能继续旧世界，也不会重放旧操作。

## 启动与认证

启动程序通过私有管道读取服务标准输出的首行 JSON，其中有 `port`、`path`、`protocol` 和 `key`。这个密钥在本进程存活期间有效。避免将整行转发给日志、网页、公开控制台或其他用户。进程收到 SIGINT 或 SIGTERM 时退出。

| 可选参数 | 用途 |
|---|---|
| `--mod <目录>` | 明确授权一个可信的后端包，可重复。连接方不能传库路径或请求加载其他包 |
| `--application <目录>` | 加载一个与宿主版本匹配的可信应用。启动器把用户选定的 ID 解析为安装内的目录 |
| `--jolt <JoltConsumer 路径>` | 启用独立的 Jolt 接触查询。省略时世界不生成接触事件 |
| `--allow-disable` | 特许当前私有客户端停用本会话内的包，默认关闭 |

客户端连接 `ws://127.0.0.1:<port>/flight`，在 5 秒内发送第一条文本消息。将示例中的占位符替换为本次启动的数据。

```json
{"auth":"<key>","protocol":"orbit.sandbox.v1"}
```

服务先发 `init`，再发零行的二进制 `TOG_KIN1` 首帧。认证失败时不会发送物理数据。此服务与原 Godot 客户端共用二进制帧布局和部分消息约定。完整的启动、角色、关卡及玩法协议独立于本服务。

## 可协商扩展

未声明扩展时沿用原 v1 流程。服务端的 `init` 可以声明以下能力。

- `frame_wait=1` 允许普通请求显式设置 `wait_for_frame=true`，等待当前已发帧的有效确认。场景中连续推进时，客户端可以在确认帧 N 后提交读数请求，服务端却已经发布帧 N+1。原来只能在帧追过请求时拒绝，客户端无法靠本地空闲判断消除竞争。在已有的设定值等待槽中至多保存一条请求，收到确认后再按正常顺序验证身份、版本、权限和回执。槽满返回 `frame_pending`，不会覆盖待执行请求。控制序列和时钟仍走各自原有路径。等待不会延长 6 秒帧期限，断线丢弃。未设置该字段时保留原来的拒绝语义。独立协议测试用空世界步进验证等待、失效确认、重放与重连，应用协议用普通单舱船查询验证，不需要加载额外玩法。

- `control_stream=1` 允许时钟设定和应用明确批准的高频设定值使用独立序号。每次传入递增正整数 `control_sequence=N` 和 `request_id=control-N`。只保留最后一条回执，同号相同内容重放回执，旧号拒绝。姿控目标可等待上一帧确认后生效。机动确认、编队提交和其他普通命令继续使用持久回执表。表满后仍允许只含暂停意图的时钟命令。
- `seek_reports=1` 允许发起 `runtime_timing` 的 `until_s` 请求时也传入 `seek_reports=1`。长步进途中可以收到轻量 `seek_progress`，其中 `t` 只供进度提示，不能据此移动物体或生成接触。约每 400 毫秒的计算窗口之后，以及暂停、到达和失败时，均发布完整 KIN1 并等待帧确认。
- `query_blocks=1` 允许 `app.query` 设置 `accept_block=true`。应用可返回单帧二进制回执。前 8 字节为 `TOG_QRY1`，接两个小端 uint32，分别为 JSON 头长度和按 8 字节对齐的数据偏移。JSON 是标准 `command_ack`。Viewer 检查会话、目录、请求和长度，再把载荷交给应用。只有进度时仍用普通 JSON 回执。单帧上限仍为 8 MiB。

OrbitGame 的分页预测用 `packed=1` 标识块。首个回执给出 `columns`，首列为预测锚点。每块先给 `count` 个 FP64 时刻，再按物体逐列存放 `count` 行 FP64 的 `t,x,y,z,vx,vy,vz` 和 `count` 个 FP64 质量。末尾的 `gaps` 个 uint32 表示不可插值区间的右端，索引为本页时刻行号乘列数加列号。节点与脉冲元数据独立于状态列。由单个后台分支顺序生产，最多排队两块，切换会话或取消时丢弃未交付的结果。

## 帧、回执与命令

`init` 提供 `stream_instance_id`、`metadata_revision`、`bodies`、单位、`mods` 和限定名称的 `commands`。例如 `sunlight.force` 对应 `mod_id` 为 `sunlight`、`verb` 为 `force`。物体按目录顺序排列，长期引用用 `body_id` 与 `generation`，目录索引只在当前版本有效。

状态帧的可选布尔字段 `trajectory_break` 指示从上一张已发布状态帧以来是否发生了速度脉冲。进度通知不消耗这个标记。为真时，显示端不能用前一帧和当前帧跨跳变做连续插值。目录变化始终重建显示缓存。同一物理时刻的回执仍使用新的帧序并需确认，运动数据相同时可保留播放进度。旧服务没有此字段，按原有版本检查处理。

KIN1 保持小端 24 字节前缀。前 8 字节是 `TOG_KIN1`，其后依次是四个无符号 32 位整数，分别表示目录版本、物体数、JSON 头字节数和数据偏移。JSON 头包含 `frame_sequence`、`t`、质量、姿态、体轴角速度和惯性系角动量。数据区按 8 字节对齐，每行六个 FP64，依次为以米和米每秒计的 XYZ 位置与速度。客户端检查目录版本、行数以及完整长度后，对每一帧发送以下回执，空帧也要确认。

```json
{"type":"kinematic_received","stream_instance_id":"<session>","frame_sequence":1}
```

每次只保留一帧未确认数据。未收到正确回执时，服务暂停推进并拒绝修改物理世界的请求，仍可处理暂停命令。回执等待时间为 6 秒。实时模式按 50 ms 发布节奏和目标倍率调度，慢客户端与计算开销会限制实际速率。所有物理时间均为相对秒。

以下请求应依次发送，每条完成后等待并确认返回的 KIN1。删除时使用实际返回的代际。

```jsonl
{"type":"command","stream_instance_id":"<session>","request_id":"a","command":"body.spawn","body":{"id":"probe","radius_m":1,"inertial_mass_kg":2,"velocity_m_s":[1,0,0]}}
{"type":"command","stream_instance_id":"<session>","request_id":"b","command":"clock.step","ticks":20}
{"type":"command","stream_instance_id":"<session>","request_id":"c","command":"body.remove","body":{"id":"probe","generation":1}}
```

| 命令 | 附加字段 |
|---|---|
| `body.spawn` | `body.id` 必需。可选 `position_m`、`velocity_m_s`、`gravity_mass_kg`、`inertial_mass_kg`、`radius_m`、`shape_center_m`、`orientation_xyzw`、`angular_velocity_rad_s` 和 `inertia_kg_m2`。惯量顺序为 xx、yy、zz、xy、xz、yz。接受力矩需显式惯量 |
| `body.remove` | `body` 包含 `id` 和 `generation` |
| `clock.step` | 仅暂停时可用，`ticks` 为 1 至 200 的整数 |
| `runtime_timing` | 可单独发送 `paused` 或正有限数 `time_scale`。暂停时可发 `until_s` 以分段推进至指定仿真时刻，到时自动暂停，期间可再次发暂停命令。返回 `paused`、`time_scale` 和 `until_s`，无目标时后者为 0 |
| `subscribe` | 版本号 `version`、完整的 `topics` 数组和可选的 `angular` 布尔值。配置成功后，下一条状态帧起采用新的订阅 |
| `mod.command` | `mod_id`、`verb`、包含 `id` 和 `generation` 的 `body` 以及最多 64 项的数值数组 `args`。结果在 `command_ack.result` |
| `mod.disable` | `mod_id`，仅当启动方显式授权时生效 |

每条命令可附带 `basis_frame_sequence`、`basis_context_revision`、`metadata_revision` 校验操作依据。服务先返回 `command_ack`，再按顺序发出 `flight.event`，目录有变化时发送新 `init`，最后发送完整 KIN1。失败时检查 `ok` 和实际返回的时刻。一次请求跨多个物理窗口，失败前已成功提交的时间仍然有效。模块事件通过 `event.channel.source` 和 `event.channel.name` 标识来源。

请求号必须在会话内唯一。用同一请求号逐字节重发相同命令时，服务只返回首次回执，不再次执行，也不重新发帧。同号不同内容返回 `request_conflict`。被拒绝的命令如需更正后重试，应使用新请求号。会话最多保留 4,096 个命令回执，满后拒绝新命令。最多 4,096 个物体。单条客户端文本消息上限 256 KiB，单个服务器帧上限 8 MiB。WebSocket 客户端必须掩码，支持文本分片、ping 和 pong，不协商压缩。

这是可信本机实验接口。原生包以服务进程权限执行。无访问控制的远端转发、任意第三方脚本和网页不应取得会话密钥。

## 应用会话

支持分批读取的应用可用 `app.query` 返回只读数据。请求必须带当前目录版本、递增的正整数 `query_sequence` 和对应的 `request_id`（如 `query-1`）。该前缀专用于只读请求。应用需明确允许查询的 `verb`。查询仅回复 `command_ack`，不会追加物理帧或占用修改命令的回执空间。重复或过期序号会被拒绝。官方应用的 `forecast` 和 `ephemeris` 支持 `paged=true`。当 `more=true` 时用 `forecast.next` 与返回的 `cursor` 取下一批，或用 `forecast.cancel` 丢弃分支。计算中可能只返回 `progress` 与游标信息。

`init.application` 为空字符串或当前应用 ID。存在应用时，每条命令都必须带当前 `metadata_revision`。应用命令格式示例见下方。处理时保留请求号、帧信用和回执去重。累计回执达到 64 MiB 后也会拒绝新命令。前端应保持会话有界。

```json
{"type":"command","stream_instance_id":"<session>","request_id":"load-1","metadata_revision":1,"command":"app.command","verb":"load","args":{"level":"ferry"}}
```

通过 `command_ack.result` 取应用结果。成功换世界后，服务器清空旧订阅，增加目录版本，重新发送完整目录和状态。连接内帧号与事件号继续递增。显示名取 `id`，跨帧选择取 `body_id`、代际和目录版本。姿态元数据还包含每个物体的 `centers_m`。回执为失败时不要将草案视为已执行。应用可拒绝直接的物体增删、控制器命令和卸载操作。

## 可选的模块状态订阅

先读 `init.subscription` 获取可用版本、主题名称和数量上限。默认发送姿态、体轴角速度、惯性系角动量，省略模块读数。下面的请求在已创建第一代 `probe`、已启用 `sunlight` 和 `propulsion` 的会话中，订阅两项状态并省去三列角运动元数据。角运动计算和 KIN1 的六个 FP64 位置速度分量不受影响。

```json
{
  "type": "command",
  "command": "subscribe",
  "request_id": "observe-1",
  "stream_instance_id": "<session>",
  "version": 1,
  "angular": false,
  "topics": [
    {"topic": "mod.status", "mod_id": "sunlight", "body": {"id": "probe", "generation": 1}},
    {"topic": "mod.status", "mod_id": "propulsion", "body": {"id": "probe", "generation": 1}}
  ]
}
```

每次请求整体替换现有订阅。版本 1 每个会话最多 16 项，只接受已启用且声明了 `<mod_id>.status` 的包，绑定具体物体代际。拒绝未知版本、失效代际、重复主题或附加动作，并保持旧配置。发送 `topics: []` 清空订阅，省略 `angular` 会恢复角运动字段。物体删除或模块停用会自动移除对应项。重新创建同名物体需重新订阅。

应用会话的状态头包含 `controllers_active`，表示控制器整体是否需要参与推进。开启角运动字段且存在分段动态旋转物体时，`inertia_kg_m2` 按物体 ID 给出当前质心处的体轴张量，顺序为 xx、yy、zz、xy、xz、yz。固定惯量物体不重复发送该字段。姿态插件接受四元数目标 `hold [x,y,z,w]`，保留显式增益的六参数形式。

配置成功的 `command_ack` 携带 `version`、`topic_count` 和 `angular`。之后每个已提交的 KIN1 帧，在 JSON 头内附带 `subscription.version` 和 `subscription.topics`。各项按请求顺序返回原主题、模块与物体句柄以及 `ok` 和数值数组 `result`。空订阅不附带 `subscription`，不额外发包。单项读取失败时该项返回 `ok: false` 与 `error: "status_unavailable"`。示例模块的三个数值依次表示此物体的功能是否启用（0 或 1）、该模块的控制调用次数和提交次数。

订阅只调用无参数的 `status`。模块作者应确保它只读、低开销，且不会修改预览令牌、触发控制或改变其他状态。该接口面向少量关注对象，暂不适合全体物体的高频记录。
