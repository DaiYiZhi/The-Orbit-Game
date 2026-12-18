# C++ 后端扩展 · API v1

[English controller API](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/controller-api.md) · [Application tutorial](https://github.com/DaiYiZhi/OrbitEngine/blob/main/docs/application-mods.md)

[物理库](../include/orbit/engine.hpp)仅处理物理输入。[宿主](../include/orbit/host.hpp)是可独立链接的 `orbit::host`，在每个世界上创建独立的插件实例，管理时钟、来源、代际、分支和回滚。[本机协议](../server/README.md)提供可选的 WebSocket 接口。Windows 和 Linux 都可以无窗口运行。Windows 后端使用 `<id>/backend/windows-x86_64/<id>.dll`，定义 `ORBIT_BUILD_MOD` 导出入口。前端挂载见[桌面文档](desktop.md)。

## 使用

```cpp
#include <orbit/host.hpp>
#include <filesystem>

int main(int argc, char** argv) {
    if (argc != 2) return 1;
    const std::filesystem::path root = argv[1];
    orbit::Host host;
    host.load({root/"sunlight", root/"propulsion", root/"attitude"});
    orbit::BodySpec b;
    b.id = "probe";
    b.inertial_mass_kg = 1000.;
    b.inertia_kg_m2 = orbit::Tensor{1., 1., 1., 0., 0., 0.};
    auto h = host.spawn_many({b}).front();
    host.command("sunlight", "force", h, {0., 100., 0.});
    host.command("attitude", "hold", h, {0., 0., 0., 1., 2., 1.});
    const auto budget = host.command("propulsion", "preview", h,
                                     {1000., 0., 0., 300., 900., 5.});
    // A caller can present budget[1] as the predicted final mass.
    // This example leaves the proposal unarmed.
    auto trial = orbit::Host::fork(host.checkpoint());
    trial.step_ticks(20);
    return budget[1] < 1000. && host.time_s() == 0. ? 0 : 1;
}
```

只有用户明确确认时才调用 `host.command("propulsion", "confirm", h, {budget[0], 1.})`。示例插件的预览是质量预算，原游戏的正式机动预览和授权流程仍由原有程序负责。母世界的预览不能在检查点分支上确认。分支拥有独立实例和对象句柄，保留已确认的物理输入与控制器状态。每次建世界选择要加载的目录集合，允许为空。停用后若要重新启用，在新世界重新加载。

## 示例命令

| 包 | 更新周期 | 命令和 SI 数值参数 |
|---|---|---|
| [sunlight](../mods/sunlight/mod.cpp) | 1 仿真秒 | `enable [area_m2, pressure_at_1au]` 需要名为 sun 的参考体。按日距平方反比取值，假设固定投影面积、无遮挡。也支持 `force [fx, fy, fz]` 固定惯性系向量和 `disable []` |
| [propulsion](../mods/propulsion/mod.cpp) | 1 仿真秒 | `preview [fx, fy, fz, isp_s, dry_kg, duration_s]` 返回一次性令牌和预计结束质量。明确确认后用 `confirm [token, 1]`，提前停止用 `stop []`。首个确认固定本代物体的干质量 |
| [attitude](../mods/attitude/mod.cpp) | 0.05 仿真秒 | `hold [x, y, z, w]` 用当前惯量张量和角速度计算力矩，包含陀螺项补偿。也可用 `hold [x, y, z, w, kp, kd]` 按力矩单位指定 PD 增益。`stop []` 解除控制，保留当时的转动状态 |

三个包的 `status []` 都返回当前目标的启用标志、该实例累计控制批次数和收据次数。应用在处理周期之间改变配置时，下一次物理推进会从当前时刻重新计算该包全部通道。`host.disable(id)` 在当前提交边界立即移除整个实例及其未来输入，依赖方仍在使用时会拒绝。一次插件控制只读取一份宿主共享的只读物理状态，按自己的控制周期生效，禁止在积分子步回调脚本。

## 开发约定

- 参考 [清单示例](../mods/sunlight/mod.json)、[C ABI](../include/orbit/mod.h) 及 [示例实现](../mods/example.hpp)。构建 Linux x86-64 共享对象放到 `<id>/backend/linux-x86_64/lib<id>.so`，清单放到 `<id>/mod.json`。插件不得跨 ABI 传 STL 对象、异常或由对方释放的内存。宿主提供的指针和回调仅本次调用有效。
- 由宿主显式选择可信目录。创建时解析完整依赖图，按依赖顺序及字典序加载，检查结构大小、ABI、状态版本和声明的能力。插件代码和清单摘要随内存检查点固定，分支保持原库映射。原生动态库具有进程权限，能力检查不构成安全沙箱。
- 每个实例从 `create` 获得状态。只读的 `status` 不得改变可保存状态。`preview` 可保存提案但不得安排实况输入。其他命令成功会更新宿主修订并重启该模块的控制周期。插件用 `save/restore` 保存全部可变状态和随机数进度，最多 1 MiB。宿主在提交前核对是否可保存，恢复失败时拒绝继续运行。
- `on_control` 为本次区间完整声明该来源的通道，每个物体和通道限一条输入，实际身份由宿主注入。惯性系力和体轴力矩允许叠加。一次控制区间只能有一方提供惯性质量，质量必须连续、有限、正值。不得向 Rail 背景写入。宿主在调度边界回收已结束的控制段，按实际物理时间继续结算。
- `after_commit` 接收通过物理和 Jolt 校验的批次。为实现原子回滚，在所有实例确认收据和状态可保存前，仍处于本次事务中。回调只能更新实例内部状态，文件与网络等不可回滚输出应由宿主在成功返回后处理。插件收据序号延续自检查点，分支对外事件日志从 1 开始。
- `events(after)` 可按序号读取已提交事件。长期运行的消费者应在处理完成后调用 `discard_events_through(sequence)`。宿主还会等待模块收取相应事件，已清理区间的旧游标会被拒绝。

## 力矩和偏心力

无分段质量时用 `BodySpec::inertia_kg_m2` 指定固定正定惯量。有 `mass_stages` 时，在填好全部阶段后调用 `enable_profile_rotation()`，它把首段的基准张量写入显式惯量字段，构造时校验匹配、物理可实现性、正定性和阶段连续性。初始姿态和体轴角速度都取创建时的值。未启用的物体保持原有恒体轴角速度，Rail 背景不接收力矩。

用 `Torque` 指定惯性系或体轴系力矩与变化率。偏心力用牛顿输入，在 `Force.application_point_m` 给出局部坐标。引擎计算力臂叉乘外力，不应再提交同一力矩。省略作用点的普通力通过质心。

| `Frame` | 力的方向 | 作用点的原点 |
|---|---|---|
| `Inertial` | 惯性轴 | 当前质心 |
| `Body` | 随船体转动 | 当前质心 |
| `MountedInertial` | 惯性轴 | 固定船体基准，与 `shape_center_m` 同源，必须提供作用点 |
| `MountedBody` | 随船体转动 | 同上，力臂为安装位置减当前质心 |
| `RTN`、`VNB` | 随轨参考系 | 仅支持通过质心 |

固定张量路径用 RK4 积分惯性系角动量和四元数。分段路径采用共转质量流近似，质量进出时携带其局部共转角动量，体轴方程为 `I(t) dω/dt = τ − ω × (I(t) ω)`。各 RK4 子步按同一条质量曲线求瞬时质心和张量，在油箱切换和质量极值处分段。质量跳变保持四元数与角速度连续，输出的角动量按新张量计算。此假设适合顺序消耗的固定油箱，不含液体晃动、内部输运或喷流的额外角动量。额外力矩须显式给出。

REBOUND IAS15 负责平动。体轴推力在每次试算时查询对应时刻姿态，Jolt 的偏置球扫掠也使用该轨迹，角行程上限为 0.1°。纯力矩不提供平动加速度。只提交通过接触和控制器检查的时间前缀。

## 控制器额定值

宿主通过 `Host::set_rotation_limits(handle, limits)` 设置三轴力矩、角速度和启动延迟，单位为 N·m、rad/s 和 s。零值表示该轴没有给定额定值。参数随分支保存，删除物体后新一代不继承。姿态控制器按三轴力矩椭球限制输出，并按控制周期限制指令角速度。外部扰动仍可让实际转速超出额定值。延迟只在从停用切换到保持时计入，连续更新目标不重复计时。

需要读取这些参数的插件在清单声明 `state.rotation.v1` 并申请 `world.read`。仅协商成功时可将回调中的 `OrbitModView*` 转回 `const OrbitModRotationView*`，按与 `base.bodies` 相同的索引读取 `rotations`。指针只在本次回调内有效。原控制器 ABI v1 的视图前缀和物体数组步长不变。新版姿态插件使用状态版本 2，旧宿主会拒绝未知服务。

直接链接 `World` 的用户可设置 `Channel{source,name}`，按句柄调用 `replace_channel_at` 或 `cancel_channel_at`。旧的 `replace_at/cancel_at` 只处理未具名的默认通道。所有这些修订接口均要求严格未来边界。

验收步骤见 [三种 mod 的验证流程](mod-validation.md)。

## 可选应用

[应用接口](../include/orbit/application.hpp) 供可信、同构建版本的 C++ 应用接管会话。应用 API 0x00060001 要求用 1.0.2.0 头文件和匹配的 C++ 运行库重编应用。控制器 C ABI 仍为 v1。`Host::schedule_many` 对整批输入标注同一通道后一次校验，`replace_channel_at` 可按物体句柄修订后缀。应用不能占用加载中的控制器来源。`specification()` 提供布局与初始参数，实时状态请用 `state()`。

控制器可导出可选的 `orbit_mod_passive_v1` 布尔查询。返回真表示当前没有持续或未来输出，遗漏调度不会自发改变物理行为。宿主仍检查上一批控制输入的有效期。仅当所有控制器都满足条件时，`fork_forecast` 才能省去实例，`coast_to` 才能直接推进物理。外部控制器缺少查询时按完整图调度。需精确保留控制调用计数及收据时使用 `fork` 与 `advance_to`。

停止最后一个活动控制时，宿主在同一提交时刻撤销尚未完成的输出。被动滑行只略过空收据。已确认的事件，包括分支继承的待交付前缀，仍先交给控制器，再允许外部消费者回收。

### 大型 Rail 世界

`WorldSpec::gravity_threads` 包含调用线程，默认 1。Rail 将互不产生引力的动态行分块，每个工作线程只写入自己的粒子和校正系数，持有独立的星历插值缓存。同一 IAS15 校正轮结束后合并误差极值，统一接受或拒绝积分步。推力若引用另一动态行，则该区间串行求解。全 N 体仍由原有引力后端处理。普通接触筛选只证明某段不可能相交，未能排除时仍走 Jolt。

`Host::coast_orbit_to(target_s)` 是明确选择的单次免接触推进。它不会改动宿主允许 Jolt 复核的能力，也不会记录该段的稠密轨迹。切回 `coast_to` 后从当前状态重新检查接触。只读轨迹可以通过无控制器、无接触的独立分支调用 `sample_window`，按升序在已接受的窗口取样，边界脉冲按右值返回。返回 false 表示窗口已推进但尚未覆盖请求时刻，调用方可以在重试前检查取消标志。

新接口通过独立的 `QueryBlocks` 和 `OrbitAdvance` 扩展协商，保留原应用接口布局和控制器 ABI。启用这些功能需要一起更新 SDK、游戏和 Viewer。

调用 `Host::fork_forecast(point, ContactQuery{"a", {"b","c"}})` 可将新分支内的接触查询限定为动态物体 a 对 b 和 c。查询对象按 ID 指定，目标集合内部不互相检测。空查询 `ContactQuery{}` 关闭该分支的接触检测。显式查询从分支起点重新检查重叠，普通 `fork_forecast(point)` 继承原范围和重叠历史。查询不移除物体、不改变质量或引力，也不改动原世界。依赖接触事件的控制器可能因事件范围不同而产生不同输出。调用方可用 `Host::fixed_mass(id)` 查询原世界中质量固定的对象。
