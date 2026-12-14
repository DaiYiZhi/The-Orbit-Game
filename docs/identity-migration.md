# The Orbit Game 内部标识迁移

## 本机升级

旧版本仍在运行时，先通过原来的启动终端退出。保留已有的安装目录和数据目录。
首次切换到新 WSL 工作区要按[安装指南](windows-wsl-install.md)准备依赖。如果已经有
可用的旧版 Conda 环境，可以复用。新工作区仍需执行该指南中的 `bootstrap-frontend`。
完成后从 Windows 源码根目录运行 `.\the-orbit-game.ps1 build -Config Release`。

| 范围 | 现用名称 | 迁移方式 |
|---|---|---|
| Windows | `the-orbit-game.ps1` | 旧脚本已移除。将快捷方式、计划任务和自动化脚本指向新入口，保留原有参数。 |
| Python | `src/the_orbit_game/`、`python -m the_orbit_game.operator` | 把脚本中的包名 `cde2` 改成 `the_orbit_game`。发行包名为 `the-orbit-game`。 |
| WSL | `the-orbit-game-wsl`、`the-orbit-game/<source-path-hash>` | [工作区说明](wsl_development.md)列出新位置。新建工作区不继承旧构建、PID 或令牌。 |
| 环境变量 | `THE_ORBIT_GAME_*` | Windows 根入口优先使用显式参数，再读新变量。未设置新变量时兼容旧版 `CDE2_*` 的路径、WSL 选择和构建选项。直接调用内部组件时使用新变量。 |
| C/C++ | `the_orbit_game_sim/`、`TheOrbitGame*`、`THE_ORBIT_GAME_*` | 使用新头文件、库和函数名重新构建外部调用者。数据结构和数值单位不变。 |
| 操作台 | `X-The-Orbit-Game-Operator-Token` | 重新打开启动器以建立会话。只迁移已知外观和界面偏好，新设置优先，不复制旧认证令牌。 |

## 已有文件

- `<DataRoot>` 下的机动计划、个人关卡和菜单仍按原路径读取。已支持的
  `cde2.*` 文件版本继续执行原有校验。明确保存后，机动计划和菜单使用
  `the_orbit_game.*` 标识。加载计划不会确认或执行机动。
- `CDE2TRK1`、`CDE2TRK2` 和 `CDE2EPH1` 可直接读取。新的 Rail 和星历缓存使用
  `TOG_TRK1`、`TOG_TRK2` 和 `TOG_EPH1`。文件头参与 SHA-256，不能直接替换旧文件中的字节。
  已采用的 Rail、关卡引用和原始内核保持不变。
- 默认工作区首次安装时，只有旧同步清单指向同一 checkout，才从旧安装状态读取
  Operator 配置。新目录有配置时保留现状。自定义状态目录不会从其他目录导入配置。

## 实况与原生接口

随游戏发布的前后端一起升级。自有客户端应按[运行协议](runtime-protocol.md)
更新订阅格式和八字节标识。新客户端与旧实时服务不能混用。

| 用途 | 新标识 |
|---|---|
| TCP 帧头 | `TOG_BIN1` |
| 运动学和位置帧 | `TOG_KIN1`、`TOG_POS1` |
| 预测轨迹 | `TOG_FT1`、`TOG_FT2`、`TOG_FT3`，各追加一个 NUL 字节 |
| 本机飞行连接 | `TOG_FLT1` |
| 实况订阅 | `the_orbit_game.live-state.v1`、`the_orbit_game.kinematics.v1`、`the_orbit_game.rail-window.v1` |
| 原生模拟 | `libthe_orbit_game_sim_core.so`、`the_orbit_game_sim_*` |
| 原生飞行 | `libthe_orbit_game_flight_core.so`、`the_orbit_game_fc_*` |

历史报告和指向历史提交的链接保留当时的标识。当前构建和运行以
[构建说明](build-test.md)和[快速指南](../QUICKSTART_zh-CN.md)为准。
