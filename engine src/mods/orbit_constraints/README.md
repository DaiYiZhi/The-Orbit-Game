# 双体近距接触与刚性连接

[English guide for mod authors](https://github.com/DaiYiZhi/OrbitEngine/blob/main/mods/orbit_constraints/README.en.md)

`orbit_constraints` 是一个供 C++ 应用选用的静态库。它只使用 Orbit Engine 1.0.2.0 的公开头文件与 `orbit::engine`，不要求游戏、界面、Python 或私有 Jolt 头文件。每个 `Rig` 管理一对自由漂移的刚体。小规模对接实验可独立使用，正常轨道场景不启用此扩展。

## 接入

在已经找到 `orbit::engine` 的工程中把本目录加入构建。

```cmake
find_package(orbit_engine 1.0 CONFIG REQUIRED COMPONENTS engine)
add_subdirectory(orbit_constraints)
target_link_libraries(my_application PRIVATE orbit_constraints)
```

用户提供已验证的 JoltConsumer 位置，或通过环境变量 `THE_ORBIT_GAME_JOLT_EXECUTABLE` 指定。以下示例从同一份初态比较授权锁定与弹开。

```cpp
#include <orbit_constraints.hpp>

int compare(orbit::constraints::Member first, orbit::constraints::Member second,
            const std::filesystem::path& jolt) {
    orbit::WorldSpec spec;
    spec.contacts = true;
    spec.jolt_executable = jolt;
    orbit::constraints::Rig rig(first, second);
    auto authorized = rig;
    authorized.set_armed(true);
    auto bounce = rig.advance_to(12., spec);
    auto capture = authorized.advance_to(12., spec);
    if (bounce.size()!=1 || capture.size()!=1 || !authorized.locked()) return 1;
    authorized.separate(.2);
    authorized.advance_to(17., spec);
    return 0;
}
```

内置算例使用两具 1,000 kg 刚体，初始质心相距 8.5 m，各以 0.1 m/s 接近。每具含一个半径 2 m 的船体球和一个半径 0.25 m 的接口球。接口球中心位于局部负 Z 方向 3 m。初始接口净距 2 m，理论首次接触时刻为 10 s。未授权时，默认恢复系数 0.5 对应法向冲量 150 N·s，反弹后相对速率 0.1 m/s。已授权且满足限值时，两具刚体连接。分离需要独立调用，设定两端相对法向速率，执行器向系统输入能量。

## 状态与数值约定

- `Member` 持有 `BodySpec` 和 1 至 128 个局部球。惯性质量必须为正，使用常量正定惯量张量。引力源质量必须为零，不允许分阶段质量。初始姿态和体轴角速度取构造时刻，姿态顺序为 XYZW。球的 `center_m` 是局部质心坐标系内的位置。只有标记为 `port` 的两个球同时接触才可能锁定。
- `advance_to` 接收绝对仿真秒。对每个球创建隔离的同运动 SDK 对象，在 SDK 的接受步和旋转细分区间请求 Jolt 扫掠，忽略同一成员内部的形状对。只有 Jolt 接触报告能触发后续响应。按时序重算至首次闭合接触，丢弃失效的未来段并重新查询。返回的 `Hit` 包含两个球名、时刻、闭合速率、是否锁定及未锁定时的法向冲量。起点已分离的重复通知、静止重叠和擦边零闭合速度不会产生二次冲量。
- `Policy` 给出恢复系数、摩擦系数、允许的闭合和横向速率、朝向偏差弧度。接触点速度包括角速度与力臂的叉积。正常响应在同一空间点施加大小相等、方向相反的冲量。摩擦沿当前滑动方向执行一次切向求解，受库仑摩擦上限和停止滑动所需冲量的共同限制。
- 锁定在命中姿态建立固定相对变换。组合惯量包括旋转后的两个惯量张量和平行轴项。用总角动量求组合角速度，再调用 SDK 推进组合体，重建两成员的位姿、角速度和切向速度。`bodies()` 始终返回原来的两个成员 ID，`center_m(i, shape_id)` 返回指定球的世界坐标。`totals()` 用于核对总质量、动量、绕惯性原点的角动量与动能。
- 一次调用最多前进 3,600 秒，最多接受 64 次冲击。整个命令在副本中演算，Jolt 失败或状态非法时保留调用前状态。应用需要同步其他状态时，应先复制 `Rig`，等新场景与回执均准备就绪后再整体切换。

## 范围与验收

适用于无外力的孤立双体和离散冲击。当前不处理自引力、第三方物体、持续堆叠、任意关节网络、接触面联立求解或初始穿透修复。多个同时接触点按 SDK 给出的顺序逐个处理，结果可能依赖顺序。请使用初始不重叠、局部米制的状态。Jolt 的局部球体形状投射使用浮点数，接触时刻有数值误差。扩展会为查询新建隔离世界，适合交互式步进，不代表千船吞吐。

独立配置本目录时可通过 `CMAKE_PREFIX_PATH` 指向 SDK，`ORBIT_JOLT_EXECUTABLE` 指向运行时工作程序。Linux 上启用 `ORBIT_BUILD_DIAGNOSTICS` 后，CTest 的 `orbit_constraints` 测试执行真实 Jolt 查询，检查对接授权、偏心碰撞、自旋、异质量组合、分离、摩擦耗散、失败回滚与重试。
