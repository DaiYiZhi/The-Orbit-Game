# 本机飞行船型

每个船型使用一份 UTF-8 JSON 文件。文件名去掉末尾的 `.json` 即为船型名。
默认的 [flight.json](flight.json) 保留了原有硬件参数。旧安装缺少这份文件时，
默认船型可从 [catalog.json](catalog.json) 的 `flight` 字段读取。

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
