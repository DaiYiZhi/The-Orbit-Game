# orbit_planner · 轨道转移库

[English guide for mod authors](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/orbit_planner/README.en.md)

独立 C++17 库，仅依赖 `orbit::engine`。可用 `find_package(orbit_engine 1.0.1.0 CONFIG REQUIRED COMPONENTS engine)` 后添加本目录，或单独作为 CMake 工程构建。公开入口在 [mission.hpp](mission.hpp)。

## 多圈转移

[lambert.cpp](lambert.cpp) 使用 Izzo 的无量纲飞行时间函数。零圈使用单调区间，近抛物线处使用超几何级数。多圈先求飞行时间极小点，再分别求左右两根。根重合时只返回一个相切解。参考文献为 D. Izzo, [Revisiting Lambert’s problem](https://doi.org/10.1007/s10569-014-9587-y)。

```cpp
orbit_planner::LambertOptions options;
options.min_revs = 1;
options.max_revs = 4;
options.retrograde = true;
options.minimum_radius_m = radius_m + clearance_m;
auto arcs = orbit_planner::solve_lambert(r1, r2, angular_momentum, elapsed_s, mu, options);
```

位置、速度和引力参数使用 SI。未给定最大圈数时，时间、弦长、半周长和最低允许半径给出上界。每条弧带有起终速度、时间残差、方向、圈数、根分支、近拱点半径和实际弧段最低半径。对向共线使用指定法向量定义平面。同向共线需要单独处理，交会模块在接近同点返回时会生成调相轨道。兼容接口 `lambert` 仍只返回顺行零圈解。

[relative.hpp](relative.hpp) 提供交会初值生成、轨道周期、轨道平面交点时间及调相采样。近距使用自然漂移与 Clohessy–Wiltshire 方程，远距使用三维 Lambert 和调相轨道。游戏按完整物理分支的末端状态修正初值，并可将脉冲拟合为一至两段额定推力燃烧。

## 搜索和复核

持续推进由 [torch.cpp](torch.cpp) 提供。设置 `torch=true` 并选择一组输入。固定时长使用 `flight`、`burn_duration_s` 和 `brake_duration_s`。自动换向时分别使用 `thrust_n` 或 `acceleration_m_s2`，此时 `flight` 为最长航程。时间一律用秒。每段给出惯性系推力，`end_thrust_n` 允许线性节流。求解器用移动终点和 IAS15 有限差分修正两个推力矢量，限于单次换向的直达候选。实际可执行性由调用方的 `Review` 复核。

`solve(Request, budget)` 以已校验星历、当前飞船状态、质量、额定推力、有效喷气速度和目标时间为输入，返回动作与各次近飞的预定时刻。回调在时间预算耗尽时抛出异常。返回结果为草案，调用程序负责用原世界分支复核。官方游戏的接触、燃料和授权复核均在游戏 Mod 内。

- 先用 Lambert 解和近似双曲线评估窗口与借力条件。开启优化后，`wait` 指定等待范围，`min_flight` 与 `max_flight` 给出在途秒数范围。分别采样行星日期、停泊轨道相位和飞行时间。预算按 `max_dv`（m/s）与 `reserve`（kg）共同约束。`earliest` 在预算内按抵达时刻排序，默认按估算 Δv 排序。`search.objective` 可选择最低 Δv、最早到达、最短在途或均衡。
- 应用通过 `assists.center` 和 `assists.bodies` 提供中心和可选中间站，自动搜索支持 0–6 站，每层按天体、时间和前一站保留不同的状态。`search.beam_width` 与返回条数独立。每次出发的轨道状态和 Lambert 转移弧在搜索期间复用。用非均匀时间采样和转移椭圆周期构造初值，再在同一 Lambert 分支上联合调整相遇日期，降低相邻航段的双曲余速失配。
- `match_flyby` 按所需偏转角反求近心点，半径下界含中间站高度、船体和 500 m 复核余量，上界取当地作用球近似。只对无法自然消除的矢量差定价。各后续航段默认比较 12%、20%、38%、60%、82% 五个深空修正位置。调用方可用 `replay` 在与最终复核相同的时刻表上重新传播已确定的动作。近飞仍为自由滑行，后续点火实际消耗推进剂。
- 在不同星历试探粒子上同时计算差分，使用 IAS15 逐段修正到达位置、近拱点和可选捕获速度。有限推力使用恒比冲质量变化和额定推力，拟合出发及捕获燃烧。途经天体近飞时按原引力自由运动，离开近飞区后可另行修正。此方法不保证全局最优、完全无动力转向或任意目标可达。
- `Request.search` 控制每段的圈数范围、方向、分支、最低高度及采样密度。多段路径按到达分支保留较优前缀，候选按途经天体和分支分组。开启 `continuous` 会继续修正候选，普通模式先按估算代价筛选。离散扫描和前缀筛选都可能漏解。调用方用 `Review` 收集通过复核的候选，`solve` 兼容返回第一条通过的方案。预算由调用方的检查回调执行。
- `solve_parallel` 供能隔离复核世界的 Lambert 后台任务使用。初筛和结果发布在调用线程进行。每个 `Attempt` 在工作线程同步调用一次 `Shooter`，在私有分支复核并返回 `Publish`。发布按候选顺序进行。回调不得保留试算器、检查点函数或工作线程中的局部引用。预算检查可在多线程同时执行，耗时的复核也要定期调用传入的检查点。单条不可行使用 `std::invalid_argument`，停止和超时使用运行时异常。函数返回前等待全部工作线程退出。
- 官方游戏的 `search.workers` 默认 0，按逻辑核心数的一半自动选择 1 至 8 路，手动可填 1 至 16，受逻辑核心数限制。填 1 使用原顺序求解。单独调用 `solve` 和火炬推进保持串行。交会的差分试算由应用调度。已启动的并行尝试可能多于按顺序取得足够方案所需的条数。
- 官方游戏远航使用已校验的 Rail，要求实时控制器空闲且当前驾驶船没有待执行机动。游戏后端按避碰选项选择复核范围，只有“全部避碰”会同时推进其他船的已确认计划。关卡的 `transfer` 仅提供面板初值。可填写计算预算，0 表示不限时。直接航线可通过 `correction_fraction` 和 `DepartureState` 回调从真实初态传播到途中修正点。每个近拱点要求半径误差不超过 500 m、径向速度不超过 1 m/s，圆轨道捕获还校验相对圆速度。游戏复核分支检查绕行角，按应用选择的范围进行 Jolt 接触查询。
- `test_orbit_planner` 校验解析问题。可选 `test_journey <assets> journey moon 3.5 100000 --finite --execute` 和 `test_journey <assets> jovian ganymede 3 200000 --flyby --auto --finite --execute` 需要设置 `ORBIT_RAIL_DIR` 和 `THE_ORBIT_GAME_JOLT_EXECUTABLE`。最后的 `--execute` 在独立测试会话内明确确认并传播到达，不操作用户会话。
