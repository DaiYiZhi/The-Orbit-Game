# 自适应未来轨迹采样与 Hermite 渲染改造计划（供执行代理按阶段落地）

> **目标**：彻底解决短周期轨道、大离心率轨道（近心点）、双曲线飞掠、持续推力机动以及镜头大幅缩放时未来轨迹变成折线的问题；同时替代固定时间窗一刀切，支持按“累计绕转圈数 + 时间上下限”自适应控制预测长度。
>
> **范围与红线**：
> 1. 仅面向 `sim_core` 预测链路与 Web Dashboard；**不触碰 `src/frontend/godot/`**，保持旧 `rebound` / `rails` 流的 `CDE2FT1` 完全向后兼容。
> 2. 保持 `sim_core` C ABI v1 现有函数与结构体布局不变（新能力以新增入口函数/结构体扩展，`cde2_sim_abi_version()` 仍为 `1`）。
> 3. 所有内部物理计算严格使用 SI（m, s, kg, N）与 FP64；前端仅在完成相对参考系与聚焦点 FP64 减法后才写入 `Float32Array`。
> 4. 遵守 `AGENTS.md`：不在仓库根目录留构建产物或缓存；每阶段完成后从 Windows 源根目录 `D:\Code\cde2_web` 跑完 `.\the-orbit-game.ps1 build -Config Release`、`.\the-orbit-game.ps1 doctor`、`.\the-orbit-game.ps1 test -Config Release`（以及 C++ ASan+UBSan / TSan）。

---

## 0. 根因总结（现状代码锚点）

1. **统一等时间网格**：[src/the_orbit_game/sim_core/session.py](../src/the_orbit_game/sim_core/session.py) 的 `future_frame()` 使用单一 `np.linspace(t0, t0 + horizon, samples)` 给所有天体均匀采样。高离心率轨道近心点角速度是远心点的 $\left(\frac{1+e}{1-e}\right)^2$ 倍（$e=0.9$ 为 361 倍），短周期轨道在大 `horizon` 下每圈只有寥寥数点，必然成折线。
2. **已有可复用底座**：
   - C++ [src/native/sim_core/src/orbit_step.cpp](../src/native/sim_core/src/orbit_step.cpp) 已具备 DOPRI54 / DOP853 自适应积分与 DOP853 7 阶 Dense Output。
   - 线协议 `CDE2FT1`（[src/the_orbit_game/runtime/future_wire.py](../src/the_orbit_game/runtime/future_wire.py)）的 `encode_future_trails_arrays()` 已按天体独立存储 `(offset, count)` 和 `[t, x, y, z]`，天然支持不同天体拥有不同点数与非均匀时间戳。
   - 前端 Worker [src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts) 的 `createFutureFrameTransform()` + `futurePointForTrailAt()` 已支持对参考天体按时间戳二分对齐。
3. **前端两处隐性劣化**：
   - `sampleWindow()` 按固定下标 `stride` 二次抽稀，会破坏后端按曲率加密的非均匀采样点。
   - `interpolateFuturePoint()` 当前是线性插值；当参考天体（如公转中的地球/月球）点稀疏而目标船近心点高频采样时，参考天体的线性折线会叠加到相对轨迹上造成微折角。

---

## 1. 总体分阶段设计

拆成两个可独立验证与提交的阶段：

- **Phase A（自适应采样 + 扫过角截断 + `CDE2FT1` 端到端落地）**：
  - C++ 新增自适应预测接口（一次做好输出 `[t, x, y, z, vx, vy, vz]`，Phase B 无需重做 C ABI）；
  - 依据**相对主导引力源的速度转角 + 位置扫过角 + 弦高误差**自适应加密/抽稀，按**积分中实时累加扫过角 $\Phi$ + 时间上下限**截断；
  - 复用现有 `CDE2FT1` 打包每船独立非均匀轨迹，修复前端 `sampleWindow()` 等下标抽稀，并在 UI 增加“按圈数 / 固定时长”选项。
- **Phase B（`CDE2FT2` 三次 Hermite 节点 + 参考天体 Hermite 对齐 + 屏幕空间动态细分）**：
  - 新增 `CDE2FT2\0` 二进制格式，每点携带 7 个 FP64 `[t, x, y, z, vx, vy, vz]`；
  - 后端改按三次 Hermite 中点误差输出稀疏控制点（完整大离心率椭圆仅 ~24–64 节点）；
  - 前端 Worker 将参考天体插值升级为三次 Hermite，并在相对参考系 FP64 减法后按**相机缩放对应的屏幕像素弦高（< 0.5 px）**用 Bézier 平坦度上界动态细分，彻底消除“镜头无限拉近变折线”。

---

## 2. 核心数学规格（Phase A 与 Phase B 共用）

### 2.1 主导引力源（Dominant Gravity Source）选择
在时刻 $t$、航天器位置 $\mathbf{p}$ 下，遍历当前 `GravitySourcesSoA src` 中所有 $\mu_k > 0$ 的源：
$$r_k^2 = \|\mathbf{p} - \mathbf{p}_k\|^2 + \text{softening\_sq}, \qquad a_k = \frac{\mu_k}{r_k^2}$$
取 $k^* = \arg\max_k a_k$ 为当前主导引力源；若无 $\mu_k > 0$ 的源，记 $k^* = -1$（退化为惯性系，参考状态 $\mathbf{p}_{\text{ref}}=\mathbf{0}, \mathbf{v}_{\text{ref}}=\mathbf{0}$）。

**关键不变量**：
- 评估任意子区间 $[t_a, t_b]$ 的转角与弦偏时，两端点与中点必须**减去同一个参考天体 $k^*$ 在各自时刻 $t_a, t_m, t_b$ 的状态**（绝不能 $t_a$ 减地球、$t_b$ 减月球）。
- 当两个相邻积分步之间 $k^*$ 切换（跨 SOI 边界）时，强制在切换点落一个节点，不向累计扫过角 $\Phi$ 引入跳变。

### 2.2 步内零额外力学评估插值（Dense Output / 五次 Hermite）
对任意已接受的积分步 $[t_0, t_1]$（$h = t_1 - t_0$），端点状态 $(\mathbf{p}_0, \mathbf{v}_0, \mathbf{a}_0)$ 与 $(\mathbf{p}_1, \mathbf{v}_1, \mathbf{a}_1)$ 已由 RK 首尾阶段（FSAL）免费获得：
- **DOP853**：优先使用 [orbit_step.cpp](../src/native/sim_core/src/orbit_step.cpp) 现有的 7 阶致密输出多项式（仅在需要步内细分时惰性计算 13–15 阶段）。
- **DOPRI54（及闭环引导回退路径）**：使用 **五次 Hermite 插值**（$O(h^6)$ 位置精度、$O(h^5)$ 速度精度，**0 次额外引力求值**）。设 $u = (t - t_0)/h \in [0, 1]$：
  $$\begin{aligned}
  H_0(u) &= 1 - 10u^3 + 15u^4 - 6u^5, & H_3(u) &= 10u^3 - 15u^4 + 6u^5 \\
  H_1(u) &= u - 6u^3 + 8u^4 - 3u^5, & H_4(u) &= -4u^3 + 7u^4 - 3u^5 \\
  H_2(u) &= \tfrac{1}{2}u^2 - \tfrac{3}{2}u^3 + \tfrac{3}{2}u^4 - \tfrac{1}{2}u^5, & H_5(u) &= \tfrac{1}{2}u^3 - u^4 + \tfrac{1}{2}u^5
  \end{aligned}$$
  $$\mathbf{p}(t) = H_0 \mathbf{p}_0 + H_1(h\mathbf{v}_0) + H_2(h^2\mathbf{a}_0) + H_3 \mathbf{p}_1 + H_4(h\mathbf{v}_1) + H_5(h^2\mathbf{a}_1)$$
  $$\mathbf{v}(t) = \frac{1}{h}\big(H_0'\mathbf{p}_0 + H_1'(h\mathbf{v}_0) + H_2'(h^2\mathbf{a}_0) + H_3'\mathbf{p}_1 + H_4'(h\mathbf{v}_1) + H_5'(h^2\mathbf{a}_1)\big)$$
  其中导数：
  $$\begin{aligned}
  H_0'(u) &= -30u^2(1-u)^2, & H_3'(u) &= -H_0'(u) \\
  H_1'(u) &= 1 - 18u^2 + 32u^3 - 15u^4, & H_4'(u) &= -12u^2 + 28u^3 - 15u^4 \\
  H_2'(u) &= u - 4.5u^2 + 6u^3 - 2.5u^4, & H_5'(u) &= 1.5u^2 - 4u^3 + 2.5u^4
  \end{aligned}$$

### 2.3 区间几何接受准则（加密与抽稀）
对候选输出区间 $[t_a, t_b]$，设相对主星 $k^*$ 的端点状态为 $(\mathbf{r}_a, \mathbf{v}_a), (\mathbf{r}_b, \mathbf{v}_b)$，中点 $t_m = \frac{1}{2}(t_a + t_b)$ 处的相对真实状态为 $(\mathbf{r}_m, \mathbf{v}_m)$：

1. **速度方向转角**（若 $\|\mathbf{v}_a\| > 10^{-9}$ 且 $\|\mathbf{v}_b\| > 10^{-9}$）：
   $$\Delta\theta_v = \arccos\!\left(\text{clamp}\!\left(\frac{\mathbf{v}_a \cdot \mathbf{v}_b}{\|\mathbf{v}_a\|\|\mathbf{v}_b\|}, -1, 1\right)\right) \le \theta_{\max}$$
2. **相对位置扫过角**（当 $k^* \ge 0$ 且 $\|\mathbf{r}_a\|, \|\mathbf{r}_b\| > 10^{-9}$）：
   $$\Delta\theta_r = \arccos\!\left(\text{clamp}\!\left(\frac{\mathbf{r}_a \cdot \mathbf{r}_b}{\|\mathbf{r}_a\|\|\mathbf{r}_b\|}, -1, 1\right)\right) \le \theta_{\max}$$
3. **相对中点误差**（尺度 $r_{\text{scale}} = \max(\|\mathbf{r}_m\|, \|\mathbf{r}_a\|, \|\mathbf{r}_b\|, 1.0)$）：
   - **折线模式（Phase A，`sampling_mode = 0`）**：
     $$\delta_{\text{chord}} = \left\|\mathbf{r}_m - \frac{\mathbf{r}_a + \mathbf{r}_b}{2}\right\| \le \epsilon_{\text{rel}} \cdot r_{\text{scale}}$$
     推荐默认值：$\theta_{\max} = 0.06\text{ rad}$ ($\approx 3.44^\circ$)，$\epsilon_{\text{rel}} = 5 \times 10^{-4}$。
   - **Hermite 控制点模式（Phase B，`sampling_mode = 1`）**：
     $$\mathbf{r}_{\text{hermite}}(0.5) = \frac{\mathbf{r}_a + \mathbf{r}_b}{2} + \frac{t_b - t_a}{8}(\mathbf{v}_a - \mathbf{v}_b)$$
     $$\delta_{\text{hermite}} = \|\mathbf{r}_m - \mathbf{r}_{\text{hermite}}(0.5)\| \le \epsilon_{\text{rel}} \cdot r_{\text{scale}}$$
     推荐默认值：$\theta_{\max} = 0.45\text{ rad}$ ($\approx 25.8^\circ$)，$\epsilon_{\text{rel}} = 1 \times 10^{-4}$（圆轨一圈约 16–24 节点，大离心率 $e=0.95$ 整轨约 36–64 节点，精度优于 $10^{-4} R$）。

**步内二分加密与多步合并抽稀**：
- **加密**：若单个积分步 $[t_0, t_1]$ 不满足上述三条准则，在步内递归二分（最大深度 `8`，且 $t_b - t_a > 10^{-9}\max(1, |t_a|)$），用步内插值直接求中点，不重新积分。
- **抽稀（防高精模式小步爆炸）**：维护“上一个已输出点”的状态 $(t_{\text{prev}}, \mathbf{p}_{\text{prev}}, \mathbf{v}_{\text{prev}})$ 以及区间内缓存的若干候选点（至少保留中点误差检查）。若当前积分小步非常短，从 $t_{\text{prev}}$ 到 $t_1$ 合并后仍满足全部 3 条准则且区间内未发生非光滑事件/切换主星，则延迟落点、继续推进；一旦某步导致合并超限，则把上一步端点落盘，再从该点重新开始合并。
- **强制落点（非光滑边界）**：
  - 起点 $t_{\text{start}}$ 与终点 $t_{\text{end}}$ 必落点；
  - 脉冲机动（Impulse）：在折线模式落 1 个精确点（位置连续），在 Hermite 模式落**左右极限双点** $(t^*, \mathbf{p}^*, \mathbf{v}^-)$ 和 $(t^*, \mathbf{p}^*, \mathbf{v}^+)$（时间戳相同、位置相同、切线独立，供前端无跳缝断开 Hermite 切线）；
  - 有限推力段起点/终点、燃料耗尽点、计划切换 epoch、主引力源切换点必落点。

### 2.4 实时扫过角截断（替代双体周期估算）
在每个接受子区间上，当 $k^* \ge 0$ 时累加相对主星的绕转角：
$$\Phi \mathrel{+}= \Delta\theta_r$$
设截断参数：
- `min_horizon_s >= 0`：最小预测时长（确保高威胁短周期飞船至少覆盖战术时间窗）；
- `max_horizon_s >= min_horizon_s`：最大预测时长（兜底逃逸双曲线、无引力直线、长周期轨道）；
- `max_turns >= 0`：目标圈数（`0` 表示禁用圈数截断、严格按 `max_horizon_s`；推荐默认 `1.25` 圈，即 $\Phi_{\text{stop}} = 2\pi \cdot \text{max\_turns}$）；
- `max_points >= 2`：单条轨迹点数硬上限（触发时提前停止并在 `truncated` 标志中回报，绝不越界写内存）。

**停止条件**：
在 $t \ge t_0 + \text{min\_horizon\_s}$ 之后，只要满足以下任一条件立即停止：
1. `max_turns > 0` 且 $\Phi \ge 2\pi \cdot \text{max\_turns}$（可直接在当前步内二分求精确到 $\Phi_{\text{stop}}$ 的时刻作为终点，避免最后一小步多出一截尾巴）；
2. $t \ge t_0 + \text{max\_horizon\_s}$；
3. 已输出点数达到 `max_points`（此时若未达目标终点，保留最终状态在最后一槽并置 `truncated = 1`）。

---

## 3. Phase A：C++ 自适应采样 + 扫过角截断 + `CDE2FT1` 端到端落地

### 3.1 C++ `sim_core` 接口与实现
涉及文件：
- [src/native/sim_core/include/the_orbit_game_sim/abi.h](../src/native/sim_core/include/the_orbit_game_sim/abi.h)
- [src/native/sim_core/include/the_orbit_game_sim/world.h](../src/native/sim_core/include/the_orbit_game_sim/world.h)
- [src/native/sim_core/src/orbit_step.h](../src/native/sim_core/src/orbit_step.h)
- [src/native/sim_core/src/orbit_step.cpp](../src/native/sim_core/src/orbit_step.cpp)
- [src/native/sim_core/src/integrator.cpp](../src/native/sim_core/src/integrator.cpp)（闭环引导回退路径）
- [src/native/sim_core/src/world.cpp](../src/native/sim_core/src/world.cpp)
- [src/native/sim_core/src/abi.cpp](../src/native/sim_core/src/abi.cpp)

新增 C ABI 结构体与入口（不改动任何现有 v1 结构体）：
```c
typedef struct {
    uint64_t entity_id;
    double min_horizon_s;        /* >= 0 */
    double max_horizon_s;        /* >= min_horizon_s */
    double max_turns;            /* 0 = disabled; > 0 = stop at 2*pi*max_turns after min_horizon_s */
    double max_angle_rad;        /* <= 0 uses default (0.06 polyline, 0.45 hermite) */
    double rel_chord_tol;        /* <= 0 uses default (5e-4 polyline, 1e-4 hermite) */
    uint32_t sampling_mode;      /* 0 = polyline chord, 1 = cubic hermite nodes */
    uint32_t coast;              /* 0 = current controller, 1 = thrust off */
    double* out_times_s;         /* [capacity] */
    double* out_states;          /* [capacity * 6]: x,y,z,vx,vy,vz */
    double* out_fuel_kg;         /* optional [capacity] */
    size_t capacity;             /* max points caller allocated (>= 2) */
    size_t out_count;            /* written point count */
    double out_swept_rad;        /* total accumulated primary swept angle */
    uint32_t truncated;          /* 1 if stopped by capacity or step budget */
    int32_t status;              /* Cde2SimStatus */
} Cde2AdaptivePredictionRequest;

CDE2_SIM_API int32_t cde2_sim_predict_adaptive_batch(
    Cde2SimWorld* world,
    Cde2AdaptivePredictionRequest* requests,
    size_t request_count);

CDE2_SIM_API int32_t cde2_sim_sample_gravity_body_adaptive(
    const Cde2SimWorld* world,
    uint32_t body_index,
    double t_start_s,
    double t_end_s,
    double max_angle_rad,
    double rel_chord_tol,
    uint32_t sampling_mode,
    double* out_times_s,
    double* out_states,          /* [capacity * 6] */
    size_t capacity,
    size_t* out_count);
```

实现要求：
1. `cde2_sim_predict_adaptive_batch` 通过 `pool_.parallel_for(request_count, 1, ...)` 并行执行，每条请求独立零竞争，输入参数（NaN/Inf/负数/`capacity < 2`/null 指针）严格校验并返回 `CDE2_SIM_INVALID_ARGUMENT`。
2. `cde2_sim_sample_gravity_body_adaptive` 用于采样引力源自身轨迹（例如公转中的月球/地球）：
   - 静止引力源（速度为 0 且位置不变）直接返回首尾 2 点；
   - 运动引力源按与航天器相同的转角/弦高准则（相对原点或首个更重天体）自适应递归细分，保证参考天体轨迹本身足够平滑，不会污染相对轨迹。
   - **重要**：在 `session.py` 中，参考天体的 `t_end_s` 必须覆盖本批次所有动态飞船中**最远的实际预测结束时刻** `max(p.times_s[-1])`！
3. `ClosedLoopGuidance` 实体在 `predict_adaptive_batch` 中同样走自适应采样回调（使用每步五次 Hermite），不得返回 `Unsupported`。
4. 步数上限防护：为单条预测设独立子步预算（如 `max(cfg.max_substeps_per_tick, 20000)` 或按 `max_horizon_s` 合理放宽），避免大周期多圈长预测被单 tick 的 `max_substeps_per_tick` 误杀。

### 3.2 Python 绑定与 `SimCoreSession` 接线
涉及文件：
- [src/the_orbit_game/sim_core/bindings.py](../src/the_orbit_game/sim_core/bindings.py)
- [src/the_orbit_game/sim_core/session.py](../src/the_orbit_game/sim_core/session.py)
- [src/the_orbit_game/dashboard/feed.py](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/cde2/dashboard/feed.py)（`allowed_fields` 放行新命令字段）

改动要点：
1. `SimCoreWorld` 增加：
   - `predict_adaptive_batch(entity_ids, *, min_horizon_s=0.0, max_horizon_s=3600.0, max_turns=1.25, max_angle_rad=0.0, rel_chord_tol=0.0, sampling_mode=0, max_points=512, coast=False) -> list[AdaptivePredictionResult]`
   - `sample_gravity_body_adaptive(index, t_start_s, t_end_s, *, max_angle_rad=0.03, rel_chord_tol=1e-4, sampling_mode=0, max_points=512) -> tuple[np.ndarray, np.ndarray]`
2. `SimCoreSession` 的 `future_settings` 命令兼容旧字段并新增可选字段：
   - `future_mode`: `"adaptive_turns"`（`sim_core` 默认）| `"adaptive_horizon"` | `"uniform"`（兼容保留）
   - `future_turns`: 浮点数，范围 `[0, 20]`，默认 `1.25`
   - `future_min_horizon`: 浮点数 `>= 0`，默认 `0`
   - `future_max_angle_deg`: 浮点数，范围 `[0.5, 45]`，默认 `3.5`
   - `future_horizon` 仍作为 `max_horizon_s`（上限保护，范围 `[0, 604800]`）；`future_samples` 作为每条船的 `max_points` 预算（受总点数预算上限约束，注意把总预算上限从 4096 合理提升到例如 `16384`，避免选 32 条船时每条只分到 128 点）。
3. `SimCoreSession.future_frame()`：
   - 动态船调用 `predict_adaptive_batch(...)`；
   - 计算所有成功预测的最大终点时间 `max_t_end = max(p.times_s[-1])`；
   - 被选中的引力源（以及前端 `reference_body_id` 对应的引力源）调用 `sample_gravity_body_adaptive(..., t_start, max_t_end, max_angle_rad=0.03, rel_chord_tol=1e-4)`（比普通飞船更紧一档，减少参考系线性插值误差）；
   - 使用 `encode_future_trails_arrays(...)` 打包成现有 `CDE2FT1` 二进制帧，写入 `metadata={"sampling_kind": "sim-core-adaptive-v1"}`，每条轨迹携带自己独立的非均匀 `[t, x*s, y*s, z*s]` 与独立 `count`。
   - **同时修复一个已有小缺陷**：`session.py` 的 `future_frame()` 务必把当前被选中的参考天体（若在 `self.refs` 中）包含在输出里，否则前端切参考系时会回退到 `currentReference` 静态点。

### 3.3 前端 Worker 与 UI（Phase A）
涉及文件：
- [src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts)
- [src/frontend/src/stores/workspace.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/stores/workspace.ts)
- [src/frontend/src/types/dashboard.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/types/dashboard.ts)
- [src/frontend/src/components/TrajectoryPanel.vue](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/components/TrajectoryPanel.vue)

改动要点：
1. **停止破坏非均匀采样点**：
   - 在 `applyFutureTrailsBinary()` 中保存 `adaptive: header.sampling_kind?.startsWith("sim-core-adaptive")`（或直接按 `sampling_kind` 标记到每个 trail）。
   - 在 `projectedForecast()`（[streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts#L923-L986)）中：
     - 当 `trail.adaptive` 为真时，**跳过 `sampleWindow()` 的等下标 `stride` 抽稀**，直接使用 `[first, last]` 区间内的全部原始自适应点（点数已由后端严格控预算）；
     - 同时若前端处于 `adaptive_turns` 模式，不要用过小的 `settings.futureHorizon` 把后端刚算好的 1.25 圈截断（用 `Math.max(settings.futureHorizon, trailLastTime - start)` 或直接以 `trail` 实际终点为准，按用户配置的 `futureMode` 控制）。
2. **UI 控制项（最小增量，不破坏已有 Playwright 选择器与默认值）**：
   - 在 `TrajectorySettings` 中新增可选字段 `futureMode?: "horizon" | "turns"`、`futureTurns?: number`（旧配置缺省兼容原行为，不破坏现有前端测试！）。
   - 在 `TrajectoryPanel.vue` 的 Future 区域仅在 `sim_core` 协议激活（或通用折叠项）时提供 `Turns`（圈数，默认 `1.25`）输入与模式切换，随 `sendFutureSettings()` 下发 `future_mode` 与 `future_turns`。

### 3.4 Phase A 验收标准（必须全部写进自动化测试并实跑通过）
1. **C++ CTest（新增 `sim_core.adaptive_predict` 测试套件，在 Release + ASan+UBSan + TSan 下全绿）**：
   - **短周期低轨测试**（$r=6600\text{ km}$, $T \approx 5336\text{ s}$）：给定 `max_horizon_s = 86400`, `max_turns = 1.0`, `max_angle_rad = 0.06`, `rel_chord_tol = 5e-4`：
     - 实际输出终点在 $t \approx T$（误差 $< 1\%$），**不会画满 16 圈**；
     - 任意相邻三点的速度夹角与相对位置夹角 $\le 0.065\text{ rad}$，任意线段中点相对真实轨道的弦高误差 $\le 6 \times 10^{-4} r$；
     - 输出点数在合理范围（如 `80 <= count <= 180`），远小于预算上限。
   - **大离心率轨道测试**（$e = 0.92$, 近心点 $6800\text{ km}$, 远心点 $163200\text{ km}$）：
     - 完整 1 圈下，近心点半轨（真近点角 $|\nu| < 30^\circ$）的采样密度（点/秒）必须比远心点（$|\nu| > 150^\circ$）高出至少 **50 倍**；
     - **全轨最大弦高误差（含近心点）** $\le 6 \times 10^{-4} r(t)$，肉眼与几何均无折线；
     - 总点数 $\le 220$。
   - **双曲线逃逸轨测试**（$e = 1.5$）：
     - 设 `max_turns = 1.25, max_horizon_s = 7200`：不会出现 NaN/死循环，正常在 `t = 7200 s` 处停止且近心点平滑。
   - **公转参考天体 + 脉冲机动测试**：
     - 地月系统或运动地球下的卫星，以地球为主导引力源采样，近地圈在地球参考系下圆滑无折线；
     - 含 Impulse 机动的轨道，脉冲时刻精确落点，脉冲前后无平滑畸变。
   - **多体并行 + 确定性**：16 线程批量预测 32 条不同周期/离心率轨道，与单线程输出**逐 bit 完全一致**。
2. **Python & Web 端到端测试**（补充进 [tests/sim_core/test_bindings.py](../tests/sim_core/test_bindings.py) 与 [tests/sim_core/test_streamer.py](../tests/sim_core/test_streamer.py)）：
   - 验证 `SimCoreSession.future_frame()` 输出的 `CDE2FT1` 中不同周期轨道拥有独立非均匀 `count` 与时间戳；
   - 验证前端 Worker 在接收到 `sim-core-adaptive-v1` 时不会被 `sampleWindow` 等下标抽稀，且参考系切换后相对轨迹无折角。

---

## 4. Phase B：`CDE2FT2` 三次 Hermite 节点 + 屏幕空间动态细分

> 仅在 Phase A 全部通过并提交后再执行。

### 4.1 二进制线协议 `CDE2FT2\0`
涉及文件：
- [src/the_orbit_game/runtime/future_wire.py](../src/the_orbit_game/runtime/future_wire.py)
- [src/the_orbit_game/dashboard/feed.py](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/cde2/dashboard/feed.py)（放行 `FUTURE_MAGIC_V2`）
- [src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts)

格式定义（与 `CDE2FT1\0` 对称，零破坏兼容）：
- Magic：`b"CDE2FT2\x00"`（8 字节）；
- Header Prefix：`struct.Struct("<8sII")` -> `(magic, header_len, data_offset)`（8 字节对齐，与 `CDE2FT1` 完全相同）；
- JSON Header：与 `CDE2FT1` 相同，每条 trail 记录 `{idx, id, kind, offset, count}`，其中 `offset` 为**节点下标**（每个节点占 7 个 `<f8` = **56 字节**）；
- Binary Payload：连续 little-endian `Float64` 数组，每节点 `[t, x, y, z, vx, vy, vz]`（已按 `position_scale` 缩放位置和速度！注意时间未缩放，故位置和速度同乘 `position_scale`）。
- **切线断点约定（Impulse）**：同一 trail 中若 `t[i] == t[i - 1]`，表示 `i-1` 为左极限 `(t*, p*, v-)`、`i` 为右极限 `(t*, p*, v+)`。细分循环遇到 `dt <= 0` 时直接跳过该零长度段，但**不拆断连续顶点数组**（只要 `p[i] == p[i-1]`），从而在脉冲点形成零缝隙的精确尖角；若位置也跳变则拆断为两条独立线段。

### 4.2 后端切换到 Hermite 模式
- `session.py` 的 `future_frame()` 调用 `predict_adaptive_batch(..., sampling_mode=1)` 与 `sample_gravity_body_adaptive(..., sampling_mode=1)`，通过新函数 `encode_future_trails_hermite_arrays(...)` 打包为 `CDE2FT2\0`。
- 节点数预期：每条完整椭圆轨道（含 $e=0.95$）仅 **24–64 节点**，在 32 条选中轨迹下总包体仅 ~80–120 KB，比密集折线更小。

### 4.3 前端 Worker：参考天体 Hermite 插值 + Bézier 平坦度屏幕空间细分
涉及文件：
- [src/frontend/src/workers/streamStore.worker.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/workers/streamStore.worker.ts)
- [src/frontend/src/stores/workspace.ts](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/stores/workspace.ts)
- [src/frontend/src/components/ThreeOrbitView.vue](https://github.com/DaiYiZhi/The-Orbit-Game/blob/7b277fcb562d6752e0ca9a4992ec1c7c482bcb25/src/frontend/src/components/ThreeOrbitView.vue)

核心算法：
1. **参考天体三次 Hermite 对齐**：
   - 在 `futurePointForTrailAt(trail, time)` 中，若 `trail` 来自 `CDE2FT2`（包含速度分量 `vx, vy, vz`），对区间 $[t_0, t_1]$（$h = t_1 - t_0, u = (t - t_0)/h$）使用**三次 Hermite 同时插值位置和速度**：
     $$\mathbf{p}(t) = (2u^3 - 3u^2 + 1)\mathbf{p}_0 + (u^3 - 2u^2 + u)(h\mathbf{v}_0) + (-2u^3 + 3u^2)\mathbf{p}_1 + (u^3 - u^2)(h\mathbf{v}_1)$$
     $$\mathbf{v}(t) = \frac{1}{h}\big((6u^2 - 6u)\mathbf{p}_0 + (3u^2 - 4u + 1)(h\mathbf{v}_0) + (-6u^2 + 6u)\mathbf{p}_1 + (3u^2 - 2u)(h\mathbf{v}_1)\big)$$
   - `createFutureFrameTransform()` 同时返回相对位置与相对速度：
     $$\mathbf{p}_{\text{rel}} = \mathbf{p} - \mathbf{p}_{\text{ref}} - \mathbf{p}_{\text{focus}}, \qquad \mathbf{v}_{\text{rel}} = \mathbf{v} - \mathbf{v}_{\text{ref}}$$
     （若聚焦点是运动目标且参考系未锁定到该目标，按既有 `focus` 语义平移位置即可；当参考系本身即为主星/目标时，速度差 $\mathbf{v} - \mathbf{v}_{\text{ref}}$ 严格精确）。
2. **屏幕像素容差传递（防高频抖动）**：
   - `ThreeOrbitView.vue` 将量化后的 `tessellationUnitsPerPx`（按 2 的幂次量化：`2^floor(log2(unitsPerPixel / zoom))`，避免轻微拖动/滚轮导致每帧重算）及可选的相机视口包围半径同步给 Worker。
   - Worker 的容差阈值设为 `tolScene = 0.5 * tessellationUnitsPerPx`（屏幕误差 $< 0.5\text{ px}$）。
3. **Cubic Bézier 平坦度细分（覆盖 S 形拐点）**：
   - 将每个相对参考系后的 Hermite 段 $[t_a, t_b]$（$h = t_b - t_a > 0$，已转为场景坐标 `Float64`）转为等价三次 Bézier 控制点：
     $$\mathbf{B}_0 = \mathbf{p}_a, \quad \mathbf{B}_1 = \mathbf{p}_a + \frac{h}{3}\mathbf{v}_a, \quad \mathbf{B}_2 = \mathbf{p}_b - \frac{h}{3}\mathbf{v}_b, \quad \mathbf{B}_3 = \mathbf{p}_b$$
   - 计算精确最大弦偏上界（同时捕捉弧线与 S 形拐点）：
     $$d_1 = \left\|\mathbf{B}_1 - \left(\tfrac{2}{3}\mathbf{B}_0 + \tfrac{1}{3}\mathbf{B}_3\right)\right\|, \qquad d_2 = \left\|\mathbf{B}_2 - \left(\tfrac{1}{3}\mathbf{B}_0 + \tfrac{2}{3}\mathbf{B}_3\right)\right\|$$
     $$\delta_{\text{bound}} = \frac{3}{4}\max(d_1, d_2)$$
   - 若 $\delta_{\text{bound}} \le \text{tolScene}$ 或达到递归上限 `maxDepth = 8` 或已达单轨顶点数上限（如 `4096`），直接输出终点 $\mathbf{B}_3$；否则用 de Casteljau 中点劈分递归细分左右两段。
   - **可选视锥/范围剪枝**：若某段的控制点包围盒与当前相机可视范围完全不相交，可直接降级为不细分（直接连弦），把所有顶点预算留给屏幕内放大的近心点！
   - 保留 `forecastLines` 缓存机制，缓存键追加量化的 `tessellationUnitsPerPx`；只要缩放档位不变，零重算开销。

### 4.4 Phase B 验收标准
1. **协议与数值测试**：
   - `CDE2FT2` 编码/解码往返测试 + `CDE2FT1` 遗留包回归测试（确保 REBOUND / Rails 模式零回归）；
   - 参考天体 Hermite 插值精度测试：公转地球（32 节点/圈）在任意中点时间戳上的插值误差比线性插值降低至少 **3 个数量级**；
   - 脉冲双节点测试：同一时间戳左右极限切线生成精确尖角，无过冲回环、无线段断裂。
2. **大倍率缩放视觉与性能测试（Playwright + Worker 单元测试）**：
   - 对 $e = 0.92$ 大离心率轨道，在 `zoom = 1` 与 `zoom = 1000`（近心点贴脸）两档下：
     - `zoom = 1` 时渲染顶点数保持精简（例如 $< 200$）；
     - `zoom = 1000` 时近心点段自动加密，输出折线相对解析椭圆的**屏幕空间最大弦偏 $< 0.75\text{ px}$**；
     - 生产 10,000 船 / 512 渲染行 Chromium 验收（[tests/sim_core/test_streamer.py](../tests/sim_core/test_streamer.py)）帧率不回归。

---

## 5. 执行与交付清单

每个阶段（先 Phase A，再 Phase B）完成时必须满足：
1. C++ `sim_core` 在 Release、ASan+UBSan、TSan 三套配置下 CTest 100% 通过。
2. 在 Windows 源根目录 `D:\Code\cde2_web` 跑完完整门禁：
   ```powershell
   .\the-orbit-game.ps1 build -Config Release
   .\the-orbit-game.ps1 doctor
   .\the-orbit-game.ps1 test -Config Release
   ```
3. 汇报时给出真实测得的：短周期/大离心率轨道的点数、最大相对弦高误差、近/远心点密度比、（Phase B）`zoom=1` vs `zoom=1000` 屏幕像素误差，以及全量门禁结果。
