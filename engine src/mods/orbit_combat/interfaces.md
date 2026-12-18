# 舰型 v1 与战斗扩展协议 v2

## 交付与版本

普通应用 `orbit_game` 是唯一的飞行会话所有者。它通过 Flight Add-on v1 将可选的 `orbit_combat` 后端和前端绑定到已载入的关卡。扩展本身使用现有 SDK 的应用二进制接口，由普通应用在固定的已安装扩展目录加载。版本见 [sdk.lock.json](sdk.lock.json)。前后端配套升级，旧 1.x 的独立战斗会话不可与 v2 混用。船型 JSON 保留 v1。

独立编辑器可以离线读写 JSON。面向编辑器的接口是 [ship.schema.json](assets/ship.schema.json)、`combat.catalog` 和 `combat.configure`。在现有 Viewer 的应用会话里可用 `app.query` 请求校验。无需执行部署，也不要另起客户端连接占用中的私有会话。其他战斗指令与读数由本包两端配套升级。

## 舰型定义

所有物理量为 SI，另注角度为度，角散布为毫弧度。船体轴 +X 为右舷，+Y 为背部，−Z 为舰首。长度沿 Z。字段范围和结构以 Schema 为准，运行时还会检查各字段之间的约束。实例用稳定 ID 引用，不以中文名或列表下标标识对象。

| 字段 | 意义 |
|---|---|
| `schema`、`role`、`id`、`name` | 固定版本 `orbit_combat.ship.v1`。角色为 `ship`、`missile`、`drone`。型号 ID 与战场船号相互独立。名称为 1 至 256 个 UTF-8 字节 |
| `hull` | 舰体 HP、激光损伤阈值 `laser_threshold_hp_s`、三个外廓尺寸和 Jolt 球半径。外廓用于概率投影，碰撞球只用于 Jolt |
| `drive` | 干质量、初始燃料、比冲、推力。舰船和无人机另填最大转速及角加速度。使用固定惯量估计和独立推进剂质量。没有主推力的型号可设零推力 |
| `parts` | 稳定部件键映射到 `{"hp": 数值}`。保留键 `hull` 由舰体字段给出。导弹至少一个部件，任意部件或弹体归零即毁。主舰和无人机本版仅结算总舰体 HP |
| `guns[]` | 每座炮塔的 ID、相对质心的 `position_m`、单位方向 `axis`、圆锥半角 `arc_deg`、转速、单轮发数、备弹、炮速、装填秒数、三个独立标准差和基础每发伤害。初速标准差必须小于标称炮速。允许空数组 |
| `lasers[]` | 每束独立的 ID、轴、半角、初始伤害速率 `power_hp_s` 和衰减周期 `period_m`。火炮与激光的 ID 不可重复 |
| `defense` | 供共享防空和舰体自卫使用的等效激光，填初始伤害速率和衰减周期。设功率为零禁用 |
| `bay` | 可选内置弹舱，仅主舰可带。总容量 `capacity`、单批上限 `salvo_limit`、准备间隔 `reload_s` 和混合库存 `cargo[]`。每枚或每架均占一个位置。没有额外的发射架 |
| `bay.cargo[]` | `count`、`eject_m_s`、`spacing_m` 及完整子船型 `craft`。同一舱内型号 ID 唯一，总数不超过容量，间距严格大于子船碰撞直径。无人机可配枪炮和激光，导弹使用 `warhead` 下的弹头参数，不可递归嵌套弹舱 |
| `extensions` | 可选的编辑器元数据字典，每个定义序列化后上限 8 KiB。建议以编辑器自己的命名空间存储模型引用、布局和批注。后端不执行其中的脚本，不解引用外部路径，也不以其覆盖物理量 |

实例见 [巡击舰](assets/ships/line.json)。嵌入式载荷自身也采用同一版本，编辑器可以先校验一份独立导弹或无人机定义，再嵌入母舰。新增型号无需给引擎、Viewer 或主舰代码增加型号判断。

旧设计器导出的 `the_orbit_game.ship-type.v2` 可用 `class` 指定补全预设。读取 `tanks.v1`、推进系统、尺寸、球形代理半径、部件血量和船体激光阈值。仅启用的 `orbit.turret_lasers` 转成独立激光，旧半衰距离乘 2 得到新四分之一周期，整船激光合计不重复计入。动画接头没有声明武器射界，导入激光以全向初值供编辑。未定义的炮塔和弹舱沿用所选预设。导出为战斗定义，保留原 v2 文件供外观工程继续使用，当前程序不导入模型网格或多舱动力学。

### 导弹弹头

`bay.cargo[].craft` 中 `role=missile` 的子船型自带 `warhead`。旧 v1 的单字段 `damage_hp` 只用于碰炸，规范化时近炸字段补零。新增字段可逐项在面板修改，具体上限见 Schema。完整示例如下。

```json
{
  "damage_hp": 55,
  "proximity_m": 42,
  "intercept_proximity_m": 3,
  "fragment_count": 1280,
  "fragment_damage_hp": 1.5,
  "fragment_speed_m_s": 4500,
  "fragment_range_m": 320
}
```

前两种近炸距离为两物体中心的米制距离，分别用于对舰和反导。反导字段缺省继承对舰距离。0 表示该模式只碰炸。启用近炸时破片数量与扩张速度必须为正，最大扩张半径至少为两种近炸距离的最大值。弹头在进入设定范围的第一个时刻触发。球心继承起爆时的运动，随后由 SDK 推进。相对于球心，破片位于半径 `fragment_speed_m_s × 起爆后经过的秒数` 的均匀空心球面，到达 `fragment_range_m` 后移除。对每个未消耗的立体角计算本区间扫过的第一个椭球目标，按所占立体角分配期望片数，并按弹丸相同的相对速度倍率修正单片基础 HP。球壳是统计伤害，直接接触仍由 Jolt 确认。


## 编辑器调用

使用 `api.send("app.query", {"verb": "combat.catalog", "args": {}, "wait_for_frame":true})` 在普通飞行中获取 `protocol=2` 和完整的 `classes[]`。本地编辑器可以复制定义，按 ID 建立自己的列表。示例使用 Godot 面板 API 1。

```gdscript
var fields = {"verb":"combat.configure","args":{"class":"line","design":draft}}
var key = api.send("app.query", fields)
```

`class` 引用当前目录中的预设。传入完整战斗定义时可省略 `class`。只指定 `class` 时返回该预设，传入旧 v2 船型时须同时指定预设。成功返回 `result.design` 规范化定义、`wet_kg`、`dv_m_s` 与 `accel_m_s2`。调用方按 `request_id` 和本地草稿版本接收回执。返回空请求号表示未入队。错误时读取 `ok=false` 和 `error`，禁止把错误文案作为逻辑键。校验不会修改舰队或推进时钟。对未知 schema、载荷递归、非有限数、重复键、失效型号、非法数量、越界和错误结构明确拒绝。

## 普通飞行中的演习

由普通应用响应 `app.command` 和 `app.query`。使用当前会话和目录版本，Viewer API 自动管理 `metadata_revision`、帧确认与请求序号。实时调用附 `wait_for_frame=true` 以允许一条等待帧确认的请求，回执仍以 `request_id` 严格匹配。启动、结束、出舱、复核和确认均在暂停时执行。该包不拥有独立星图、场景选择或时钟。

`combat.start` 示例使用已经存在的两艘飞船。选舰只传稳定 ID，后端通过本局普通版名册验证代际和物理属性。将 `all` 改成 true 即在全场分队，`assist` 开启我方自动齐射。两方默认值和最多 64 个单舰覆盖都接受与 `combat.configure` 相同的定义。一个请求的 JSON 长度仍受协议 256 KiB 限制。

```json
{
  "protocol": 2,
  "all": false,
  "lead": "SC-01",
  "target": "SC-02",
  "blue": {"class": "line"},
  "red": {"class": "picket"},
  "teams": {"SC-01": true, "SC-02": false},
  "roster": {"SC-01": {"class": "arsenal"}},
  "enemy_active": true,
  "assist": false,
  "auto_pause": true
}
```

返回 `sortie` 和 `participants`，后续战斗指令携带本轮 `sortie`。同一关卡下反复开启演习时旧令牌失效。换关后由新的目录版本隔离旧请求。主舰的物理参数继续取自飞行应用。演习不会更改已确认的机动和质量。

| 操作 | 语义 |
|---|---|
| `combat.nearby` 查询 | 未开战且暂停时，按全场主舰当前三维距离返回最近的一对，字段为 `lead`、`target`、`distance_m` |
| `combat.status` 查询 | 未开战返回 `active=false`。活动时返回 `sortie`、`t`、`packet_time_s`、`rows`、`ships`、`packets`、`events`、`stats` 和 `result`。`stats.blocked` 统计被天体挡住的弹云与单枚导弹的次数。`stats.friendly_hp`、`stats.neutral_hp` 为已结算的误伤 HP。`collateral` 每行按船号、代际、HP、最大 HP 给出受损中立船。`rows` 和 `participants` 仍只包含两方主动参战者。每条紧凑行依次为船号、代际、我方标志、HP、最大 HP、当前战斗目标、激光输出、激光照射对象。用 `detail` 最多指定 16 艘船读取明细，`since` 提供事件序号下界 |
| `combat.solve` 查询 | `ship`、`target`、可选 `gun`、`horizon_s`。提供单位方向 `direction` 时查看指定弹道，否则搜索固定速率提前量。返回 `valid`、`in_arc`、`traverse_s`、`flight_s`、`sigma_m`、`expected` 和相对 `origin_m` 的路径。无解时 `valid=false`，实际开火时重新检查 |
| `combat.order` | `ships` 是己方船号数组。`kind=target` 用 `target` 集火。`kind=guns` 采用 `mode=hold/economy/single/barrage/bearing`，可指定单炮 `gun`。自由射向附 `direction`。用 `kind=missiles`、`craft`、`count`、`target` 齐射，`kind=cancel` 取消待发 |
| 其他 `combat.order` | `defense` 采用 `mode=screen/self/attack` 和 `priority=seeker/drive/warhead/hull/weakest`。缺少指定部件时瞄准弹体。`mission` 为无人机选 `screen/strike/manual`。`pause_rule` 仅需 `enabled` |
| `combat.deploy` | `ships`、`craft`、`count`、`target`、`mission=screen/strike`。返回 `deployed` 和 `ids`，追加名册后更新目录版本。重取代际，失效旧预览，保留原实况时间和机动账本 |
| `stations.preview` | 普通版飞行指令。最多 64 艘同主星的 `members:[{id,generation}]`、绝对 `effective_s`、`duration_s`、`rtn_m_s`。变阵另传相对于首船的 RTN `slots_m`。返回 120 秒有效的一次性令牌、逐舰耗油、相对路径和站位误差 |
| `stations.confirm` | `members`、`token` 和显式 `confirmed=true`，整批通过普通飞行规划器执行，时间、代际、选择、状态或参数变化需重新复核 |
| `combat.end` | 结束演习。保留已确认运动、飞船和已释放无人机。换关时整个扩展随原场景重建 |

弹群 `row` 为在 `packet_time_s` 采样的 FP64 XYZ 米和 XYZ 米/秒。C 为弹云，S 为共享航迹，M 为独立导弹。三列 `cloud_m` 为位置协方差平方根的列向量。共享时 `members[].offset_m` 是相对于共享中心的惯性系偏移。成员编号、血量与各部件状态跨分离保留。每轮序号只在当前会话、目录和 `sortie` 中有效。`laser_target` 和紧凑行中的激光照射对象都指向实际受照对象的 ID。照射尚未分离的导弹时，用 `members[].id` 对应到具体一枚，再叠加其偏移。

### 导弹扩展 v1

OrbitGame 1.0.5.0 与 OrbitCombat 2.1.0 通过 `missile_api=1` 协商单弹能力。扩展前后端一起升级。前端与后端声明不一致时不挂载战斗面板，普通飞行仍可用。普通版按 `pick_round(pixel, focus)`、`selected_round()`、`focus_round()`、`clear_round()` 与 `predict_round()` 调用扩展，并提供只更新界面的 `round_changed()`、`show_paths()`。星图坐标使用当前飞行视口的局部像素。

- `combat.predict_missile` 是暂停时的查询。传入 `sortie`、`version`、`missile`（单枚 ID）和 `horizon_s`（0.01 到 120 秒）。导弹、演习或版本失效时拒绝。返回 `time_s`、最近弹群采样 `epoch_s`、主星 `primary`、起点 `origin_m`、相对于起始时刻的 `times_s`、扣去主星平移的相对米制 `path` 与 `target_path`、最近距离及时间、末端燃料和 `reason`（horizon、fuse、pass、budget）。时间上限 750 毫秒按步检查。只传播观测到的目标和制导链，预测交会不生成碰撞事件。
- 若预计发生近炸，预报另含 `shell`。字段 `delay_s` 为炸后首批破片的预计加权抵达延迟，负值表示预测范围内没有命中。`expected` 和 `damage_hp` 分别为预计命中片数和伤害。`center_m`、`radius_m`、`receiver_m` 描述首批抵达时的球心、壳半径和目标中心，坐标与弹道使用同一原点。`truncated` 表示预测时间早于球壳寿命终点。近场预报采用相对匀速外推、当前椭球姿态，不预先结算遮挡或伤害。实况的 `combat.status.shells` 返回活跃球壳的 ID、来源弹号、载舰、创建时刻、当前六分量、扩张速度、半径、最大半径和未消耗期望片数。
- `combat.order` 的 `kind=intercept` 接受己方 `ships`、敌方单枚 `missile`、弹舱型号 `craft` 与每舰 `count`。不改变对舰目标。对舰发射与手动反导可附 `contact_only=true`。使用 `kind=guard` 与 `craft` 让所选舰自动反导，空型号表示关闭。出舱前重新查找弹号，过期取消。手动和自动都受真实库存、准备时间和在途上限约束。
- `combat.status` 的导弹批次含 `interceptor`、`fuse_m` 和破片参数。单枚身份只由当前演习的 `members[].id` 确定。统计含 `bursts`、`fragments`、`fragment_hits`、`interceptors` 和 `missile_kills`。命中数为期望值。近炸没有叠加直击，受击归零只移除该枚。单弹轨迹预报不写回状态或改变剩余库存。

### 名册增量

`combat.status` 不传 `rows_since` 时，`rows` 默认仍为完整参战名册。拿到完整基线后，可传当前 `sortie` 和最后应用的 `version` 作为 `rows_since`。回复中的 `rows_since=0` 表示替换完整基线。其他情况必须匹配本地版本和演习编号，按船号与代际替换变动行，保留其余行，再把本地版本更新为回执的 `version`。未命中当前演习版本、请求超前或出舱更换目录后自动返回全量。收到陌生船号、代际或数量不匹配时，接收方丢弃该次增量并重新取全量。这个机制只减少名册重复传输。弹群、受损的中立舰、所选船详情和累计值仍按当前帧提供，事件另用 `since` 取近期记录。

### 射解和遮挡数据

`combat.solve` 的 `expected` 只对本次指定的目标做统计，不查其他舰船。每次火控批量只复用同一帧的天体和零引力质量运动采样。导弹的物理接触由 Jolt 确认。其他飞船不会影响指定射向、选择根或添加规避动作。伤害由实际交汇决定。未分配的中立舰可以接受 `roster` 的单舰覆盖，不能被选作指令目标。激光按第一个遮住光束的舰体判定阈值。

弹幕的 `emitted` 为初始发数，`count` 为当前剩余期望发数，`footprints` 为保留的遮挡记录数。查询 `combat.status` 传 `packet` 并指定一个当前弹云 ID，可在该弹云下取得 `shadows`。记录数大于 96 时省略这个显示字段。每条记录为 `[u,v,x,y,a,b]`，前两项是正交的三维向量。对标准误差向量 z，若 `((z·u-x)/a)^2 + ((z·v-y)/b)^2 <= 1`，该条弹道已被遮住。显示的点集不参与计算。`screened` 事件以 `amount` 返回剩余可命中的期望发数，`detail` 表示本次被前方投影遮挡的期望发数。

## Flight Add-on v1 边界

普通后端依据 `mod.json`、SDK 应用 API、`flight_addon=1` 与 `protocol=2` 加载受信任二进制。内部通道只对 OrbitGame 开放。用 `flight.bind` 传入公开 AppContext、世界配置、时间上界和单位为 SI 的物理属性，`flight.roster` 在开战前同步新名册。用 `flight.tick` 提供已完成物理推进的事件游标和当前节拍。仅当 `flight.manual` 允许时，自动无人机才能交给普通手动规划器。无人机出舱在隔离 fork 中进行，普通应用通过 `describe` 读取新增船型并逐项验证原有船只保持原状态，`flight.accept` 或 `flight.reject` 决定是否接纳该分支。以上指令均不对网络调用方暴露。

前端入口由普通版校验，入口节点 `mount(services,drawing)` 接收命名操作和专用的透明绘图层。普通版通过 `context` 发送当前选择、驾驶船、比较对象、时刻和控制可用性；`snapshot`、`roster_changed` 与 `receive` 对应已确认状态、新目录和本包的请求回执。普通应用可调用 `designate`、`marker`、`engaged`、`running`、`owns` 和 `operation` 获取值或提交目标选择。只有测试入口可通过 `test_entry` 运行包内验收。退出关卡调用 `unmount`，断开绘图并销毁本场面板，未完成回执不再交付。

| 服务 | 输入与输出 |
|---|---|
| `unit`、`pose`、`nearest` | 以稳定 ID 查只读副本、实况 FP64 六分量或最近舰船 ID。未知对象返回空结果。最近查询可排除 ID 数组 |
| `viewport`、`visible_units`、`project` | 当前视图几何、按原图可见性筛选的 ID 到屏幕点映射、物理坐标加可选局部偏移到屏幕点。回看时视图为空，不可见时返回无穷点 |
| `frame`、`choose_pair`、`follow`、`release` | 按 ID 组取景、选中最近一对、通过载舰与米制位置跟随弹群、撤销跟随。均不修改物理状态 |
| `send`、`idle` | 命名指令与参数字典，返回请求号或空串。普通版决定允许的查询与操作，`idle` 只表示可请求，入队不表示成功 |
| `notify`、`event`、`panel`、`roster_refresh` | 简短消息、带时刻的事件、打开普通面板、请求更新原名册显示。均不暴露普通版 game、模型、输入队列或节点树 |

### 显示时间与跟踪

`follow(anchor_id, xyz_m, height_m, sample)` 使用已有飞船作浮动原点，位置参数为当前显示时刻的三维惯性坐标。正高度启动跟踪，后续同一目标传零保留缩放。成功时返回 true，用户已经切换视图或选择不可用时返回 false。可选的 `sample(display_s)` 是只读函数，按普通星图显示时刻返回三维坐标或空数组。调用时不得提交命令或修改 UI。普通星图在绘制前用 FP64 扣除同一显示时刻的原点。调用 `release()`、用户更换取景或卸载扩展都会解除采样。轨道回看期间不采样弹群，也不使用显示位置计算命中。
