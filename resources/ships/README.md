# 本机飞行船型

每个船型使用一份 UTF-8 JSON 文件。文件名去掉末尾的 `.json` 即为船型名。
默认的 [flight.json](flight.json) 保留了原有硬件参数。旧安装缺少这份文件时，
默认船型可从 [catalog.json](catalog.json) 的 `flight` 字段读取。

## 详细船型 v2

在本机菜单选择[渡舟 · 船型试飞](../../examples/levels/ferry.json)，点击主图右侧「本船性能」。
初始接管的 SC-01 使用[单舱船型](ferry.json)。按 Tab 接管 SC-02 可查看[双舱船型](ferry-twin.json)。
两船的初始质心相同，俯仰 90° 并停稳的估计时间分别为 6.14 s 和 7.77 s。
接管后可从天球发出转向指令。点火仍需完整预览与明确确认。

复制样例时让文件名和 `id` 一致，保留 `schema=cde2.ship-type.v2`。型号、油箱和系统
ID 用小写英文字母开头，可含数字、下划线和连字符，显示名可以用中文。
[字段格式](../../docs/godot-flight/ships/ship-type.schema.json)和[计算示例](../../docs/godot-flight/ships/README.md)
供编辑时参考。安装时使用本目录下的 JSON。

| 分区 | 本机实现 |
|---|---|
| `hull` | `dimensions_m` 是全长、全宽、全高。船头 −Z，背部 +Y，右舷 +X。原点为船体外廓中心。球形碰撞代理独立提供中心和半径。配对部署可声明一个沿 −Z 的轴向对接口。 |
| `visual` | 可省略，缺省按实际尺寸绘制长方体。随 Godot 项目发布的 `res://art/ships/` 目录下可放自包含的 ArrayMesh、BoxMesh、PrismMesh、CylinderMesh 或 SphereMesh 文本资源。依次应用统一缩放、XYZW 旋转、米制偏移。 |
| `mass` | `endpoints.v1` 由干船与初装质心反推单舱位置。`tanks.v1` 按舱指定位置。干船与每千克燃料的自身惯量按船体 X、Y、Z 轴排列。 |
| `systems` | 至多一台等效 `main_engine.v1` 和一套 `torque.v1`。主机必须按 `feed_order` 恰好列出所有油箱。姿控力矩独立于主机燃料。没有主机或姿控时，对应能力不可用。 |
| `extensions` | 可选的命名空间对象，仅用于非物理元数据。未知物理模型会在加载时报告错误。 |

本版固定供油顺序，不支持抽回、补给或交叉供油。因此每艘船的总余量和该型号的供油顺序能唯一确定各舱余量。
同型号共用预计算的分舱质量与惯量参数。瞬时性能随余量更新，控制器按每次转向、制动或燃烧段的起始余量排程。
转向期间不积分流体晃动、变惯量陀螺耦合或反作用轮饱和。轴向转动使用该轴限速和力矩，
斜向转动按三轴额度的椭球约束分配。模型更换不修改 Jolt 碰撞形状。

## 关卡选择与旧格式

在 Rail 关卡中用 `ship_type` 指定默认船型，省略时使用 `flight`。
`ship_types` 按部署后的船只 ID 覆盖单船类型，ID 使用关卡的前缀和编号。
下例展示 [太阳系关卡](../../examples/levels/solar.json) 中可填写的字段。

```json
{
  "ship_type": "flight",
  "ship_types": {
    "SC-37": "flight"
  }
}
```

船型从应用的 `resources/ships/` 读取。新增船型时在源码目录放入独立的 JSON
文件，再走项目构建流程。个人关卡可以引用已安装的类型。关卡不能指定外部路径或
直接覆盖物理参数。

船型文件给出每艘船的初始硬件和装载量。同型号的船各自维护燃料账本。实际加速度、
可持续点火时间和剩余 Δv 使用本船当前质量与剩余推进剂重新计算。

| 硬件字段 | 含义 |
|---|---|
| `dry_mass_kg`、`fuel_mass_kg` | 初始干质量和推进剂质量，单位 kg |
| `thrust_n`、`isp_s` | 发动机满推力与比冲，单位 N 和 s |
| `turn_deg_s` | 船体最大转向速率，单位度/秒 |
| `radius_m` | 普通船体半径，单位 m |
| `docking_radius_m`、`port` | 配对船的船壳半径和对接接口，几何约定见默认船型。未配对的船可省略两项 |
| `turn_delay_s` | 可选的转向延迟，单位 s，可为零 |
| `gimbal_deg`、`gimbal_rate_deg_s` | 可选的喷管最大偏角和摆速。偏角在 0° 至 90° 之间，不含 90°。非零偏角需要正摆速，单位度/秒 |
| `torque_nm`、`dry_inertia_kg_m2`、`fuel_inertia_m2` | 可选的一组三项，分别为可用转矩、干船横向转动惯量和每千克推进剂的横向转动惯量。最后一项可为零 |

除表中允许为零的字段，硬件数值使用有限正数。配置末行的三项后，当前等效横向
转动惯量为 `dry_inertia_kg_m2 + fuel_mass_kg × fuel_inertia_m2`，其中
`fuel_mass_kg` 取实际剩余燃料。未提供这组三项时只使用船型的转向速率上限。
