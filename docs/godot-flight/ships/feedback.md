# 船型部件目录与状态回传 v1

本机 Rail 会话提供按船查询的部件状态。[双船靶场与激光结算](../../../examples/levels/README.md#双船靶场与激光结算)通过该接口报告配置部件的初始血量和受损结果。未报告的部件保留「未知」状态。反馈不会改变推力、质量、碰撞、接管权限或机动计划。

## 哪些数据可以提前准备

| 生命周期 | 内容 | 责任归属 |
|---|---|---|
| 船型发布 | 稳定 ID、名称、设备与油箱声明 | 船型作者编辑船型 JSON |
| 本次部署 | 已装部件目录、按 ID 排序后的目录版本 | 会话首次需要该目录时构造并复用 |
| 单艘船运行中 | 部件最新状况、最后一次报告序号、最近的变更 | 会话内的独立反馈存储 |
| 读者连接中 | 当前船号、目录版本和已读序号 | 各读者独立保存 |

在 [v2 船型](../../../resources/ships/README.md) 顶层可选填以下字段。目录数据不会增加船体质量或自动创建设备。

```json
{
  "components": {
    "left_panel": { "name": "左侧散热板" },
    "right_panel": { "name": "右侧散热板" }
  }
}
```

现有船型不必补填。部件键使用小写英文字母开头，可含数字、下划线和连字符。名称可以用中文。以下 ID 整体作为字符串传递，无需解析显示名、模型路径、节点顺序或面组索引。

| 来源 | 回传 ID 举例 |
|---|---|
| 所有船体 | `hull` |
| v2 的 `systems` | `system.drive`、`system.control` |
| v2 的 `mass.tanks` | `tank.fore`、`tank.aft` |
| 已装对接口 | `port.bow`。旧格式使用 `port.main` |
| 可选 `components` | `part.left_panel`、`part.right_panel` |

同一船型可有装接口和不装接口两种部署。两者分别缓存。目录版本取排序后的 ID 和名称对的 SHA-256。客户端只作相等比较。它只标识这份目录，不能用来证明模型或其他资源未改变。热更新外观不重建部件状态，新的船型定义在下一次部署读取。

## 计算模块如何接入

```text
已接受的会话状态 → FlightFeedback.capture → 不可变 ShipSample
                                                ↓
                                     独立模块产生 Condition
                                                ↓
会话线程检查身份与版本 ← FlightFeedback.report_conditions
        ↓
FeedbackStore → 只读 flight.feedback → Godot 或其他本机会话读者
```

[数据类型与端口](../../../src/the_orbit_game/ship_feedback/model.py)和[状态存储](../../../src/the_orbit_game/ship_feedback/store.py)只依赖 Python 标准库。[本机会话适配器](../../../src/the_orbit_game/game/flight_feedback.py)负责映射已部署船型、读取仿真帧、校验结果和编码回复。轨道积分器、Jolt、外观加载器、UI 都无需实现反馈接口。

以下是模块测试中的调用方式。[激光结算适配器](../../../src/the_orbit_game/game/flight_combat.py)由会话所有者按关卡配置接入，客户端没有对应的写命令。

```python
from the_orbit_game.ship_feedback import Condition, FeedbackPort

def example(port: FeedbackPort) -> int:
    sample = port.capture("SC-02")
    assert "tank.aft" in sample.catalog.ids
    result = (Condition("tank.aft", "damaged", 0.75),)
    return port.report_conditions(sample, result)
```

- 只有会话线程调用端口。独立工作进程可以接收可序列化的 `ShipSample`，返回原样本与只包含值的结果。不能把会话、物理句柄或 Godot 节点传给它。当前没有额外线程、工作进程或按帧轮询。
- 会话使用会话 ID、船号、船型、目录、帧号、仿真秒、原点、运动、控制修订和单船序号核对返回时机。过期结果整批拒绝。并发生产者要在同一快照上汇总后提交，或重新取样。v1 没有迟到事件回填。
- 一批内不接受重复或未知部件。单项状态为 `unknown`、`intact`、`damaged` 或 `offline`。可选完整度 `integrity` 是 0 到 1 的有限数值，缺失为 `null`，`unknown` 要求 `null`。不根据完整度推断状态。没有报告也不能推断部件完好。
- 未改变的状态不会递增序号。没有模块报告的船不分配历史。每艘有报告的船只保留最新值及最近 64 次部件变化，关闭会话后释放。没有持久化、历史回放或自动扣减机制。
- 仅反馈已提交的状态。隔离机动预览、临时步进世界和客户端推测都不能成为写入方。碰撞事实仍由 Jolt 提供，接触本身不会被解释成损伤。若未来某种状态要改变动力，需另行设计可确认、可复算的物理变更通道。

## 本机只读接口

在现有鉴权 WebSocket 的 `init.ship_feedback` 中检查 `schema=the_orbit_game.ship-feedback.v1`、`command=flight.feedback` 和 `history_limit`。不增加监听端口。共享实况、月轨教学及外部 CLI 未开放该接口。

首次请求示例，发送时替换会话 ID 和请求 ID。省略 `body_id` 默认查询当前接管船。未接管时可以显式指明本局任一动态飞船。步进计算期间不可读。

```json
{
  "type": "command",
  "target": "streamer",
  "command": "flight.feedback",
  "request_id": "read-1",
  "stream_instance_id": "example-session",
  "body_id": "SC-02"
}
```

成功的 `command_ack.feedback` 包括 `schema`、`stream_instance_id`、`frame_sequence`、`t`、`origin_revision`、`motion_revision`、`context_revision`、`body_id`、`ship_type`、`catalog_revision`、`sequence` 和 `mode`。回复记录的是请求被处理时的实飞状态。网络延迟可能让它与显示帧不同。不要把当前读数标为预测或回放时刻的读数。

| 返回模式 | 读者操作 |
|---|---|
| `snapshot` | 用 `parts` 全量替换。每行含 `part_id`、`name`、`status`、`integrity`。首次查询 `reset=false`。 |
| `delta` | 只在同一会话、船号、目录版本且 `after` 等于本地序号时接收。按 `changes` 顺序处理每个 `{sequence, frame, condition}`，校验整批连续后一次替换。没有变化时为空数组。 |
| `snapshot` 且 `reset=true` | 目录不符、序号超前或已超出保留范围。丢弃旧基线，使用完整快照。从此处继续，不补造已丢失的事件。 |

后续请求同时带回上一包的 `catalog_revision` 和整数 `after=sequence`。请求号应唯一。切换船、断开连接或重新部署后重新取完整快照。拒绝未知请求字段，不接受客户端提交状态。KIN1 沿用现有流控，读操作不消耗 KIN1 帧回执，也不刷新预测。

[Godot 可选读者](../../../src/frontend/godot/flight/ship_feedback.gd)的使用示例。读者由调用方持有，每次显式请求一艘船，最多一个未完成请求。

```gdscript
var reader = preload("res://flight/ship_feedback.gd").new(feed)
reader.received.connect(on_parts)
reader.rejected.connect(on_error)
reader.request("SC-02")
```

`received(snapshot, changes)` 中的 `snapshot.parts` 已按 ID 建表。读者在会话切换时自动清空，发现序号缺口时保留上一次有效值并在下次请求完整快照。没有自动修改界面或执行物理动作。

验证见[独立存储测试](../../../tests/unit/test_ship_feedback.py)、[真实本机会话与 WebSocket 测试](../../../tests/integration/test_flight_feedback.py)和 [Godot 接收测试](../../../tests/godot/flight_scene.gd)。
