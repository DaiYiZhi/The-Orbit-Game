# 历史轨迹 Hermite 化、旧 Rail/REBOUND 未来轨迹升级与 `sim_core` 太阳系 Rail 接入计划

> **背景**：`sim_core` 自身的自适应采样 + `CDE2FT2` 三次 Hermite 未来轨迹已在 `ba015ee` / `05f00b4` 落地；但在太阳系 29 天体（`rails` 源）+ `Create body` 新建大离心率探测器（如 `a=18000 km, e=0.6`）+ 高倍速（`3600x @ 30 fps`，单帧跨 120 s）实测中，仍存在两类折线与一套架构割裂：
> 1. **历史轨迹（History Trail）** 丢弃了每帧状态自带的 `(vx, vy, vz)`，直接连折线，高倍速下近地点变成五边形；
> 2. **旧 `rails` / `rebound` 未来轨迹** 仍走等时间 `CDE2FT1` 且丢弃了已算出的速度，未复用前端 `CDE2FT2` 三次 Hermite 屏幕细分；
> 3. **`sim_core` 尚未接入太阳系 Rail 与 `add_body`**（尽管 Phase 1 早已实现零拷贝 mmap `RailAsset` + `set_rail_gravity`），导致太阳系场景被迫留在老 Python `rails.py` 链路；同时顺手修复 `adaptive_trail.cpp` 中多体太阳系卫星选错父星的隐藏 bug。
>
> **红线**：
> - 不触碰 `src/frontend/godot/`；保持 C ABI v1 现有函数与结构体向后兼容；保持 `CDE2FT1` 解码向后兼容。
> - 所有物理与相对参考系减法保持 FP64，仅写入 `Float32Array` 时落到单精度。
> - 每阶段均需在 Windows 源根目录 `D:\Code\cde2_web` 通过 `.\the-orbit-game.ps1 build -Config Release`、`.\the-orbit-game.ps1 doctor`、`.\the-orbit-game.ps1 test -Config Release`（含 Playwright、CTest、全量 Python、Jolt TCP e2e），且 C++ 修改需过 ASan+UBSan 与 TSan；涉及 Operator/运行时编排改动时额外验证 `start -NoBrowser` + 幂等 `stop`。

---

## Part 1：历史轨迹（History Trail）三次 Hermite 屏幕空间细分（全数据源通杀）

**目标**：让 `sim_core`、`rails`、`rebound` 所有数据源的历史轨迹在高倍速（如 `3600x`）与大倍率缩放（如贴脸看近地点）下均保持平滑弧线，同时不破坏脉冲断点、`trajectory_break` 与 10,000 船 / 512 渲染行帧率。

### 1.1 保留历史节点的速度分量
涉及文件：[src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts)
- `point3D(raw)`（或新增 `trailKnotFromBody(raw, t)`）：保留有限的 `vx, vy, vz`（当 `Number.isFinite(raw.vx) && Number.isFinite(raw.vy) && Number.isFinite(raw.vz)` 时写入，否则省略并回退到线性折线）。
- `applyState()` 中写入 `trajectory_events` 的 `left` / `right` 侧点时：检查 `event[side][id]?.[1]`，若为 3 元速度向量则一并写入 `vx, vy, vz`（保证脉冲机动前后左右极限切线精确断开、不产生过冲）。
- `maybeCompactHistory()` 保留点时原样保留其 `vx, vy, vz`，不要重建剥离速度的新对象。

### 1.2 历史参考系对齐升级为三次 Hermite
涉及文件：[src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts)、[src/frontend/src/domain/hermiteTrail.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/domain/hermiteTrail.ts)
- 升级 `interpolatePoint(a, b, time)` 与 `trailPointAtTime(trail, time, leftLimit = false)`：
  - 若相邻两点 `a, b` 均带有限 `vx, vy, vz`、`b.t > a.t`、且 `!startsHistorySegment(trail, lo)`：使用 `hermiteAt(a, b, time)` 返回带 `(t, x, y, z, vx, vy, vz)` 的插值结果；
  - 若 `trail[mid].t` 精确命中，当存在同时间戳事件双点（`left`/`right`）时，根据 `leftLimit` 选择左极限或右极限切线；
  - 否则回退到原线性插值。
- 新增 `toHistoryViewKnot(point, history = false)`：
  - 相对参考系与聚焦点均在 FP64 下完成位置减法 $\mathbf{p}_{\text{rel}} = \mathbf{p} - \mathbf{p}_{\text{ref}}(t) - \mathbf{p}_{\text{focus}}$；
  - 当两点与参考天体均有有限速度时，同步计算相对速度 $\mathbf{v}_{\text{rel}} = \mathbf{v} - \mathbf{v}_{\text{ref}}(t)$（惯性系下 $\mathbf{v}_{\text{ref}} = \mathbf{0}$）。

### 1.3 历史线段按屏幕像素误差动态细分（含防混叠保护与缓存）
涉及文件：[src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts)
- 复用 [hermiteTrail.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/domain/hermiteTrail.ts) 的 `flattenHermite(knotA, knotB, tolScene, slotBudget, emit)`：
  - 容差：`tolScene = 0.5 * config.tessellationUnitsPerPx`（屏幕误差 `< 0.5 px`）；
  - 坐标系变换：先在 FP64 完成相对位置/速度减法，再用 `toSceneAxes` 并乘以 `scale` 构造场景坐标 `TrailKnot`（位置再减去 `renderOrigin`，速度只做轴映射乘 `scale`）。
- **防极端倍速混叠保护（Aliasing Guard）**：
  - 当玩家把倍速拉到极端（例如单帧跳过半圈以上 $> 120^\circ$）时，三次 Hermite 可能发生反向回环。对每个相邻历史段 `[a, b]`（$h = b.t - a.t > 0$）：
    - 记弦长 $c = \|\mathbf{p}_b - \mathbf{p}_a\|$、端点平均弧长估计 $s = \frac{h}{2}(\|\mathbf{v}_a\| + \|\mathbf{v}_b\|)$、速度点积 $d = \mathbf{v}_a \cdot \mathbf{v}_b$；
    - 仅当**未触发混叠**（即不满足 `c > 0 && d < 0 && s > 2.5 * c`）且两端速度有限时调用 `flattenHermite`；触发混叠或缺少速度时直接连直线弦到 `b`，绝不画出失真大环。
- **顶点预算与缓存**：
  - 单条历史轨迹渲染顶点数设上限（如 `MAX_HISTORY_VERTICES = 8192`），按剩余段数公平预留预算（与未来轨迹 `flattenHermite` 相同策略），避免无限放大时 OOM 或拖慢 WebGL。
  - 为惯性系与相对参考系历史轨迹维护按 `(trail, count, lastPoint, scale, renderOrigin, referenceBodyIdx, refLength, focus, tessellationUnitsPerPx)` 缓存的 `Float32Array[]`，尾点未变且缩放档位未变时直接复用；追加新帧时尽量增量推进（或仅重算变化体），确保 10,000 船 / 512 渲染行 Chromium 验收帧率不下降。
  - 在 `set_tessellation_scale` 消息处理中：只要存在带速度的未来轨迹 **或** 存在带速度的可见历史轨迹，即触发 `scheduleViewer(!displayClock)` 重细分。

### 1.4 Part 1 验收标准
- 前端单元测试（补充进 [tests/frontend/orbital-future-transform.spec.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/tests/frontend/orbital-future-transform.spec.ts) 或新建 `history-hermite.spec.ts`）：
  1. 模拟 `probe_1`（$a=18000\text{ km}, e=0.6$，绕公转地球，地心参考系）以 **120 秒/帧（`3600x @ 30 fps`）** 写入历史轨迹：
     - 在 `zoom = 1` 与近地点贴脸大倍率缩放下，历史渲染顶点到解析椭圆的**最大屏幕弦偏 `< 0.75 px`**（且在近地点自动插出中间顶点，不再是五边形）；
  2. 脉冲机动事件（同时间戳 `left`/`right` 双点）与 `trajectory_break` 处准确断开切线、无回环、不跨断层插值；
  3. 极端跳帧（单帧跳过 $> 200^\circ$）触发防混叠保护，不产生越界回环。

---

## Part 2：旧 `rails` 与 `rebound`（`maneuvers/future.py`）未来轨迹升级为 `CDE2FT2` Hermite

**目标**：让仍在使用的 `CDE2TRK1 标准 Rail`（如 29 天体太阳系 + `Create body`）与 `REBOUND` 数据源也能直接受益于前端已有的 `CDE2FT2` 三次 Hermite 屏幕细分与参考天体 Hermite 对齐，并解决短周期/大离心率动态船近心点欠采样问题。

### 2.1 `future_wire.py` 支持从带速度轨迹直接打包 `CDE2FT2`
涉及文件：[src/the_orbit_game/runtime/future_wire.py](../src/the_orbit_game/runtime/future_wire.py)
- 检查 `packet_from_prediction(preview, indices, factor, *, binary)`：
  - 当 `binary=True` 且 `preview["_trajectory"]` 中的 `states` 具有 6 列 `(x, y, z, vx, vy, vz)`（目前本来就是 `(T, N, 6)`！）且无不兼容遗留要求时：
    - 打包 7 列 `[t, x*factor, y*factor, z*factor, vx*factor, vy*factor, vz*factor]`，通过现成的 `encode_future_trails_hermite_arrays()` 输出 `CDE2FT2\0`（保留 `trajectory_events` 等全部元数据；对非 binary JSON 模式仍保持原样兼容）。
  - 注意：`dashboard/feed.py` 已经放行 `FUTURE_MAGIC_V2`（`CDE2FT2\0`），确认 `delivery.py` 与 `dashboard/server.py` 对 `CDE2FT2` 透传无障碍。

### 2.2 `rails.py` 输出 `CDE2FT2` 并对动态船做近心点转角加密
涉及文件：[src/the_orbit_game/streams/rails.py](../src/the_orbit_game/streams/rails.py)
1. **Rail 天体轨迹（`rail_future_arrays_for_indices`）**：
   - `table.sample_selected(sample_t, indices)` 已经返回 6 元组 `(x, y, z, vx, vy, vz)`！改为写入 7 列 `(sample_t, x*scale, y*scale, z*scale, vx*scale, vy*scale, vz*scale)`。
   - 当以二进制输出时（`should_write_binary_future(...)`），用 `encode_future_trails_hermite_arrays(...)` 打包 `CDE2FT2\0`。
2. **动态叠加体（`dynamic_future_trails_for_bodies`，如 `probe_1`）**：
   - `dynamic_state_at(body, sample_t)` 已经返回 6 元组 `(x, y, z, vx, vy, vz)`，改为输出 7 列节点；
   - **解决近心点单步跨角过大（Hermite 混叠）**：在从 `last_dynamic_t` 推进到 `sample_t`（均匀大步长 `dt`）时，检查该动态体相对其参考天体（或主导引力源，优先 `frame_idx` / 最大引力源）的速度方向转角 $\Delta\theta_v$ 与位置扫过角 $\Delta\theta_r$：
     - 若单步转角超过 `0.45 rad`（$\approx 25.8^\circ$，Hermite 控制点精度阈值），递归二分时间步（如最大深度 `6`，受总点数预算上限约束）插入中间状态点；
     - 这样即使 `horizon = 86400 s`、大离心率 `a=18000, e=0.6` 或更低轨 `a=7000`，近心点也绝不会出现超过 $25^\circ$ 的大跨度，配合前端 `flattenHermite()` 即可在任意缩放下达到亚像素级丝滑！
   - 若前端把 `sampling_kind` 标记为 `"rail-hermite-v2"`（并在 worker 中允许所有 `width === 7` 的非 `uniform` 轨迹跳过等下标 `sampleWindow` 抽稀），请确认 [streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts) 不会把 `rails` 发来的自适应 `CDE2FT2` 点再按 `stride` 抽掉！

### 2.3 Part 2 验收标准
- 新增/补充测试（如 `tests/unit/test_future_wire.py`、`tests/integration/test_rails_future_hermite.py`）：
  1. `rails.py` 加载太阳系 Rail + 通过 `add_body` 添加 `probe_1`（地心、`a=18000 km, e=0.6`），请求 `horizon=86400 s` 未来轨迹：
     - 输出为合法 `CDE2FT2\0`（width=7），`probe_1` 近心点区间任意相邻节点相对地球速度转角 $\le 0.48\text{ rad}$，且节点数自动在近心点加密；
     - 送入前端 `hermiteAt` / `flattenHermite` 后，地心参考系下近地点相对解析椭圆误差 `< 1e-3 * r_p`；
  2. `maneuvers/future.py`（REBOUND）的 `packet_from_prediction(..., binary=True)` 输出 `CDE2FT2\0` 且所有既有机动/轨迹测试（包括 `test_orbital_*`、Playwright 95 项）全绿。

---

## Part 3：`sim_core` 接入太阳系 Rail + `add_body` 动态生船 + 修复多体卫星父星判定

**目标**：让用户可以直接在 `sim_core` 数据源下加载 `data/rails/solar_system_de440.trk`（28 个太阳系天体，C++ 零拷贝 mmap `RailAsset`），用现有 Dashboard 左下角的 `Create body`（`SpawnPanel.vue`）自由创建测试船/舰队并运行 C++20 DOP853 + `CDE2FT2` 自适应未来轨迹 + 机动规划。

### 3.1 修复 `adaptive_trail.cpp` 多体太阳系卫星选错父星的 Bug
涉及文件：[src/native/sim_core/src/adaptive_trail.cpp](../src/native/sim_core/src/adaptive_trail.cpp)（第 240–246 行）
- **现状 Bug**：`sample_body_trail()` 查找 `parent` 时取了 `src` 中**第一个**满足 `src.mu[i] > mu` 的天体并立即 `break`。在 28 天体太阳系 Rail 中，`src[0]` 是太阳，导致月球、火卫一、木卫一/二/三/四、土卫六全部把太阳当成父星，在行星参考系下采样不足！
- **修复**：在所有满足 `src.mu[i] > mu` 且 `src.body_index[i] != body` 的源中，选择对当前天体引力加速度最大者：
  $$g_i = \frac{\mu_i}{\|\mathbf{p}_{\text{body}}(t_{\text{start}}) - \mathbf{p}_i(t_{\text{start}})\|^2 + \text{softening\_sq}}$$
  取 `parent = argmax g_i`（地球 → 太阳，月球 → 地球，木卫一 → 木星，火卫一 → 火星，土卫六 → 土星）。
- 补充 C++ CTest（`sim_core.adaptive_predict`）：构造 3 体分层系统（太阳 + 木星 + 短周期木卫一，或太阳 + 地球 + 月球），断言 `sample_gravity_body_adaptive` 对卫星选中行星而非太阳作为父星，在行星参考系下近距离圆滑无折线。

### 3.2 `sim_core_streamer` 支持 `--rails` 加载标准 Rail 星历
涉及文件：
- [src/the_orbit_game/streams/sim_core_streamer.py](../src/the_orbit_game/streams/sim_core_streamer.py)
- [src/the_orbit_game/sim_core/web_bridge.py](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/cde2/sim_core/web_bridge.py)
- [src/the_orbit_game/sim_core/session.py](../src/the_orbit_game/sim_core/session.py)

实现要点：
1. `sim_core_streamer.py` 新增可选参数 `--rails <path>`（默认空，空时保持原有 10,000 船地心星座行为零变化）：
   - 指定 `--rails` 时，用 [src/the_orbit_game/streams/rail_table.py](../src/the_orbit_game/streams/rail_table.py) 的 `RailTable` 读取 `.trk` 元数据（只读 header，取各天体 `body_id`、`display_name`、`mass` / `gm`、`radius`、`tags`、`visual`、`units`、`epoch_utcgregorian`、`duration_seconds`），随后关闭 `RailTable` 并调用 `world.set_rail_gravity(rails_path, rail_sources, meters_per_unit=0.0)` 让 C++ `RailAsset` 直接 mmap（自动按文件 units 转为 SI 米/秒）。
   - 注意计算 SI $\mu_i = G_{\text{SI}} \cdot m_i$（若 header 已有 SI `gm` 优先用 `gm`，否则按文件 units 与 `G` 换算到 SI $\text{m}^3/\text{s}^2$，保证与 `rails.py` 数值严格一致；参考 `rail_table.py` 现有单位转换工具，绝不手写错单位！）。
   - 当 `--rails` 指定时，允许 `--entities 0`（纯太阳系天体起跑，待用户通过 `Create body` 实时生成飞船）；若 `--entities > 0`，则在太阳系地球附近生成指定数量轨道壳层航天器（叠加在地球当前 Rail 位置与速度之上！）。
   - 若 `--t-end == 0` 且加载了 Rail，默认在到达 Rail 覆盖终点 `t_end` 时优雅结束（避免 `world.step` 越界抛 `OutOfRange`）；若未显式传 `--epoch-utcgregorian`，自动继承 Rail header 的 `epoch_utcgregorian`。
   - **高倍速推进**：当 `--realtime` 开启且 `clock.time_scale` 很大（如 `3600x`）而活跃动态船数量很少（如 $\le 64$ 艘）时，单次外层循环步长可按 `min(max(args.dt, clock.time_scale / clock.output_fps), 60.0)` 推进（因为 C++ `orbit_step.cpp` 内部自带 DOPRI54/DOP853 自适应子步，1 步 60 秒同样保持 $10^{-12}$ 精度），防止 `3600x` 被默认 `dt=0.1` 拖慢成龟速；大舰队（>64 艘）或非 realtime 模式仍严格按 `args.dt` 步进。
2. `WebDisplayBridge` 支持完整天体元数据（star/planet/moon/radius/visual/mass）：
   - `gravity_sources` 可携带可选元数据（`display_name`, `tags`, `visual`, `rail_body_index`），在 `_catalog_for()` 中透传真实 `group`（`star`/`planet`/`moon`）与 `radius`/`mass`/`visual`，确保 Dashboard 太阳系视图与 `SpawnPanel` 的中心天体 GM 计算（`G * mass`）完全准确。
   - **注意 `source_index` 与 `rail_body_index`**：对于 Rail 引力源，`sample_gravity_body(rail_body_index, ...)` 与 `sample_gravity_body_adaptive(rail_body_index, ...)` 按 `rail_body_index` 采样；`self.refs` 映射 `body_id -> rail_body_index`（同时兼容 `display_name` 小写查找）。
   - 新增 `bridge.pinned: list[int]`（用户 `add_body` 创建的飞船实体 ID 列表），在 `_select_dense_indices()` 中与 `focus`/`flagship` 同属最高优先级，确保用户新建的 `probe_1` 永远留在展示名册中不被 LOD 挤掉；同时支持 `bridge.entity_meta: dict[int, dict]` 存储用户自定义的 `display_name`、`group`、`visual`。

### 3.3 `SimCoreSession` 实现 `add_body` 与 `set_visual` 命令
涉及文件：[src/the_orbit_game/sim_core/session.py](../src/the_orbit_game/sim_core/session.py)、[src/the_orbit_game/streams/sim_core_streamer.py](../src/the_orbit_game/streams/sim_core_streamer.py)
1. **`add_body` 命令**（兼容 [src/frontend/src/stores/runtime.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/stores/runtime.ts#L275-L299) `sendAddBody()` 的完整载荷）：
   - 校验所有数值有限（`x, y, z, vx, vy, vz, radius >= 0, dry_mass_kg > 0, fuel_mass_kg >= 0`）；
   - 按 `frame_mode`（`""`/`"inertial"` vs `"body"`）解析参考系：
     - 查 `frame_body_id` 或 `frame_idx`：若命中引力/Rail 天体，调用 `world.sample_gravity_body(ref_idx, [world.time_s])[0]` 取其当前 SI `(p, v)`；若命中已有动态实体，读其 SoA `(x..vz)`；未找到则报错拒绝；
   - 按 `1 / bridge.position_scale` 将前端传来的显示坐标 `(x, y, z, vx, vy, vz)` 和 `radius` 转为 SI，叠加参考系 `(base_p, base_v)`；
   - 调用 `world.spawn(SpawnDesc(...))` 生成实体（默认 `dry_mass_kg=850`, `fuel_mass_kg=100`, `max_thrust_n=200`, `isp_s=300`），记录 `display_name`（如 `probe_1`）、`group`（`ship`/`probe`/`debris`）、`visual` 到 `bridge.entity_meta[eid]`，将 `eid` 加入 `bridge.pinned`；
   - 设置 `self.dirty_display = True` 且**在 `direct()`（控制通道）与逆向 TCP 通道中，一旦 `add_body` 成功且 `dirty_display` 为真，即使处于暂停态也立刻向 Dashboard 推送最新 `create_bodies` + `state` 帧**（与 `runtime_timing` 暂停刷新的做法一致！），并自动刷新未来轨迹（`self.next_future = 0.`）；
   - 回复中保持 `ok: True`, `entity_id: body_id(eid)`, `body_id: body_id(eid)`, `display_name: ...`, `revision: 1`，并受既有 `command_id` 幂等收据保护（重复提交同 `command_id` 不会生成第二艘船！）。
2. **`set_visual` 命令**（轻量支持，让 Dashboard 外观面板在 `sim_core` 下也不报错）：
   - 更新 `bridge.entity_meta` 或引力源 `visual`，广播 `body_visuals` 包。

### 3.4 Operator 配置与界面支持 `sim_core` 加载 Rail
涉及文件：
- [src/the_orbit_game/operator/models.py](../src/the_orbit_game/operator/models.py)
- [src/the_orbit_game/operator/commands.py](../src/the_orbit_game/operator/commands.py)
- [src/the_orbit_game/operator/controller.py](../src/the_orbit_game/operator/controller.py)
- [src/frontend/src/operator/types.ts](../src/frontend/src/operator/types.ts)
- [src/frontend/src/operator/pages/RunPage.vue](../src/frontend/src/operator/pages/RunPage.vue)
- [src/frontend/src/operator/pages/ComponentsPage.vue](../src/frontend/src/operator/pages/ComponentsPage.vue)

改动要点（极简、不破坏已有配置持久化与验证契约）：
- `StreamerConfig` 在 `source == "sim_core"` 下：
  - 允许 `sim_entities >= 0`（当启用 `sim_use_rails=True` 时可为 `0`；未启用 Rail 时仍要求 `>= 1`）；
  - 新增可选布尔项 `sim_use_rails: bool = False`（默认 `False`，保持旧 `config-v4.wsl.json` 与所有既有测试 100% 兼容）；
  - 当 `source == "sim_core"` 且 `sim_use_rails == True` 时：
    - `_preflight_streamer()` 校验 `rails_path` 文件存在；
    - `CommandFactory.streamer()` 向 `sim_core_streamer` 追加 `--rails <resolved_rails_path>`；
    - `RunPage.vue` / `ComponentsPage.vue` 在 `sim_core` 选项下提供“加载标准 Rail 星历（太阳系）”勾选框与 `PathField`（复用 `draft.streamer.railsPath`）。

### 3.5 Part 3 验收标准
1. **C++ CTest（Release + ASan+UBSan + TSan）**：
   - `sim_core.adaptive_predict` 新增分层 3 体（太阳+行星+短周期卫星）测试，验证卫星选行星为父星、行星系下无折线；全部 CTest 100% 通过。
2. **Python 集成测试（补充进 [tests/sim_core/test_streamer.py](../tests/sim_core/test_streamer.py)）**：
   - 使用测试 Rail（或太阳系 Rail fixture）启动 `sim_core_streamer --rails ... --entities 0`，验证：
     - `create_bodies` 包含全部 Rail 天体及其正确 `group` / `mass` / `radius`；
     - 发送 `add_body`（地心轨道 `a=18000 km, e=0.6`），验证幂等性、立即出现 `probe_1`、未来轨迹返回 `CDE2FT2\0` 且近心点与解析椭圆一致；
     - 在 `probe_1` 上执行一次 `maneuver.preview` → `maneuver.commit` → `step`，验证脉冲执行与事件回放全部正常。
3. **全量门禁与运行编排**：
   - Windows 源根目录 `D:\Code\cde2_web` 跑完：
     ```powershell
     .\the-orbit-game.ps1 build -Config Release
     .\the-orbit-game.ps1 doctor
     .\the-orbit-game.ps1 test -Config Release
     ```
   - 验证 `.\the-orbit-game.ps1 start -NoBrowser` 就绪、停止与二次 `.\the-orbit-game.ps1 stop` 幂等。

---

## 执行建议

建议按 **Part 1 → Part 2 → Part 3** 顺序实现（也可每 Part 做独立小 commit 方便回溯），最终在全部通过 Windows Release 全量门禁 + C++ ASan/TSan + `start -NoBrowser`/`stop` 验收后汇报每项实测指标。
