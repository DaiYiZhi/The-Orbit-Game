# orbit_planner · 轨道转移库

独立 C++17 库，仅依赖 `orbit::engine`。可用 `find_package(orbit_engine 0.6.0 CONFIG REQUIRED COMPONENTS engine)` 后添加本目录，或单独作为 CMake 工程构建。公开入口在 [mission.hpp](mission.hpp)。

`solve(Request, budget)` 以已校验星历、当前飞船状态、质量、额定推力、有效喷气速度和目标时间为输入，返回动作与各次近飞的预定时刻。回调在时间预算耗尽时抛出异常。返回结果为草案，调用程序负责用原世界分支复核。官方游戏的接触、燃料和授权复核均在游戏 Mod 内。

- 先用 Lambert 解和近似双曲线评估窗口与借力条件，按代价筛选。自动途经搜索枚举一站或两站，手动可指定至多六站。飞行天数为搜索参考值，优化模式可调整出发相位和航程。
- 在不同星历试探粒子上同时计算差分，使用 IAS15 逐段修正到达位置、近拱点和可选捕获速度。有限推力使用恒比冲质量变化和额定推力，拟合出发及捕获燃烧。途经天体近飞时按原引力自由运动，离开近飞区后可另行修正。此方法不保证全局最优、完全无动力转向或任意目标可达。
- 官方游戏仅在单船远航关卡、控制器空闲及无待执行计划时开放。预览有 70 秒计算预算，最多试算四条排序后的候选。每个近拱点要求半径误差不超过 500 m、径向速度不超过 1 m/s，圆轨道捕获还校验相对圆速度。游戏复核分支包含 Jolt。无机动对照线只用于画面比较。
- `test_orbit_planner` 校验解析问题。可选 `test_journey <assets> journey moon 3.5 100000 --finite --execute` 和 `test_journey <assets> jovian ganymede 3 200000 --flyby --auto --finite --execute` 需要设置 `ORBIT_RAIL_DIR` 和 `THE_ORBIT_GAME_JOLT_EXECUTABLE`。最后的 `--execute` 在独立测试会话内明确确认并传播到达，不操作用户会话。
