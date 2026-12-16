# OrbitGame 1.0.0.0 · 可选游戏包

本包需要 Orbit Engine 1.0.0.0，C++ 应用 API 0x00060001，控制器 ABI v1。应用拥有整个会话，只安装可信来源的二进制与前端脚本。桌面入口由 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer) 提供。引擎 SDK 可单独安装。

## 安装二进制 Mod

发行号采用四段格式，写入 `mod.json` 的 `release` 字段和压缩包文件名。宿主按三段格式读取 `version` 字段。此版对应 `release=1.0.0.0` 和 `version=1.0.0`。

完整游戏压缩包包含 OrbitEngine、OrbitViewer、游戏 Mod 和配套资源。单独的 OrbitGame 压缩包用于已有的 Viewer 与 SDK 安装。两个包中的 `orbit_planner` 和 `orbit_constraints` 都静态链接到游戏后端，运行时无需单独启用。可在 `mods/orbit_game/linked-extensions.json` 中查阅后端文件和链接组件，配套源代码位于 `mods/orbit_game/extensions/`。旧版 0.7.0 二进制包只提供编入后端的扩展，源码包中两个库位于游戏目录旁。

选择与系统相符的 Windows x64 或 Linux x86-64 版本。解压到全新、可写的 Viewer 安装根目录，使 `mods/orbit_game/mod.json` 和 `frontend/mods/orbit_game/frontend/mod.json` 同时存在。包内的 `OrbitGame-SHA256SUMS` 用于核对文件内容。引擎自带的配置、动态库和已有扩展均不会被此包替换。卸载时移出这两个游戏目录即可。桌面整合包已经完成安装。

```sh
./orbit --engine "$ORBIT_ENGINE_ROOT" --application orbit_game
./orbit --engine "$ORBIT_ENGINE_ROOT" --application orbit_game --backend attitude --frontend attitude --backend sunlight --frontend sunlight
```

Windows 使用 `orbit.exe`。自检可以追加 `--headless --self-test`。运行实验台使用 `--sandbox`，完全关闭 Mod 使用 `--empty`。独立游戏包不会更改引擎默认启动项。

## 从游戏源码包构建

在游戏源码包根目录执行。SDK 指向相同平台、编译器及 C++ 运行库的独立安装。需要 CMake 3.20 及以上、Ninja 和 C++17 工具链。

```sh
cmake -S orbit_game -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$ORBIT_SDK"
cmake --build build --target orbit_game_package --parallel 4
```

生成的 Mod 压缩包在 `build/packages/`。源码包只包含游戏、两个可复用的静态库和经过选择的场景资产。控制器、求解器与宿主通过引擎 SDK 提供。跨平台构建可在单独的构建目录使用 SDK 中的 MinGW 工具链。若更改版本，更新 `sdk.lock.json`，编译时核对 C++ 应用和控制器 ABI。SDK 匹配失败时应按目标版本重编应用。

## 操作

- 近距交会可点“交会牛排图”比较出发与到达时刻，或点“自动选窗”按最低 Δv、最早到达、最短在途或均衡目标求解。图中只显示初估。后台交会预览带 `window_only=true` 时，`search.poll` 返回按到达行、出发列排列的 `window.cells` 和四种 `best` 格点索引。`search.cell` 接收原图 `search_id` 和零起算的 `index`，从后端保留的暂停快照条件启动独立复核。原图可重复选点，其他搜索、时间或输入版本变化使它失效。
- 普通远航开启自动选站后可设 `min_assists`、`max_assists`、`assist_bodies`、`beam_width` 和 `flyby_floor_m`。默认 1–2 站、宽度 4、中间站最低 100 km。选择 0–2 站可同时考虑直达。中间站实际高度由轨道求解，目的地高度单独指定。复核采用同一套燃料、接触与确认流程。

- 暂停后点“星体轨迹”。可按公转周期或时间设置长度，按每圈段数或总段数设置密度，支持单个天体覆盖全局默认。后台 `sky.paths` 使用独立、只读的星历分页查询，保留飞船预测游标和机动预览。地图上的星体和参考星取自相同的采样时刻。
- 在“快捷机动”选择轨道交会或远航，展开“搜索设置”控制最少和最多圈数、方向、多圈分支、近地点、采样密度、计算预算及返回数量。计算预算 0 表示不限时。手动停止后保留已复核的候选，切换方案后需重新确认。
- “规划时避碰”默认“只避天体”。选择“全部避碰”可同时检查船间接触，选择“关闭”跳过规划接触检测。实飞仍检查全部接触。远航可设置同时计算的航线数，交会可设置并行试算数。0 为自动，1 为单线程。
- 星历远航选择“只避天体”或“关闭”时，游戏后端用当前驾驶船的状态和已验证星历单独推算出发、途中修正、借力与到达。此时 `search.poll` 和预览中的 `omitted_ships` 是略过的飞船数，`reference_states` 仅包含天体。需要复核其他船的轨迹时选“全部避碰”。实飞始终推进全船队。
- 此版后端需要带 `ContactQuery`、`Host::fixed_mass` 和过滤预测分支接口的配套 SDK。请将本次构建的引擎和应用一起使用。应用后端通过关卡响应中的 `planning` 提供模式、默认值和并行上限，前端在 `preview` 中提交 `contact_mode` 与 `workers`，并显示复核返回的范围。物体分类、避碰规则和执行授权由应用后端管理。
- 后端使用 `preview` 加 `background=true` 启动独立搜索。通过 `app.query` 的 `search.poll` 查看进度，使用 `app.command` 的 `search.stop` 提前停止、`search.select` 选取零起算的候选索引。只有选定后才发放预览令牌，确认仍需 `commit` 和 `confirmed=true`。每个会话同时保留一次搜索，世界时间、输入版本、驾驶船代际和新预览都会影响令牌有效性。
- 火炬远航和深空远航共用 `expedition-2026-05-22.trk`。在快捷机动里选择固定总航程与两段燃烧时长，或给定推力、目标加速度来求直达翻转时刻。手动机动也可以按天输入。火炬规划只处理惯性推力换向，姿态翻转耗时尚未计入。

- Tab 打开名册，选中不会自动接管。2 天球，3 对接，4 参考系，F2 专业遥测，F3 终端。整合包默认加载 `attitude`，支持渡舟单舱、双舱和网页导入的分舱船型。单独加载游戏时追加 `--backend attitude` 才能定向。
- 点天球定向，推进时间观察转向。手动机动的持续推力支持船体系，−Z 向前。新游戏需要带 `state.rotation.v1` 服务的 SDK 及配套姿态插件。更换姿态目标后须重新预览。
- 船型由独立网页设计器编辑。将导出 ZIP 解压到 Viewer 根目录的 `ships/`，使 `ships/<型号 ID>/ship.json` 和 `model.glb` 位于同一个型号目录。也可设置绝对路径 `ORBIT_SHIP_DIR`。重启后在“渡舟 · 船型试飞”选择个人型号。支持具备球形碰撞体、单主机、顺序供油和姿控参数的 v2 型号。

- “双船对接”中可以直接步进观察回弹。重新开始后点击“允许接触时锁定”，再推进通过接触时刻。确认分离后继续步进。该练习只处理局部自由漂移的一对恒质量刚体，锁定由 Jolt 接触、接口朝向与速度共同决定。
- “渡舟”中用 M 打开计划。设置手动节点、双脉冲圆轨道转移或近距交会，再预览、确认和步进。
- 每关可通过主菜单“星历与时长”选择 .trk 文件，设置从 T+0 到自动暂停的时长。通用目录可供所有关卡查找外部星历。默认远航文件为 `journey-730-20260521.trk`、`expedition-2026-05-22.trk` 和 `jovian-2030.trk`，需另行提供。
- 源码的 `levels.json` 和 `ships.json` 管理关卡顺序、默认船型与可用型号。各项定义在 `levels/` 和 `ships/`。安装后对应 `mods/orbit_game/assets/levels/index.json` 和 `mods/orbit_game/assets/ships/index.json`。新关卡可通过 `extends` 继承已有配置。
- 木星巡游可试选 `ganymede`、3 天、200 km，开启自动搜索途经天体、出发时间搜索和额定推力拟合，关闭到达捕获。规划后检查途经天体、净高、速度和推进剂。确认以后可以停在下一站，也可以按天连续步进至终点。保存航线只记录搜索选项和目标，加载后需重新复核与确认。
- 运行结束不会保存整个物理世界。模组中的点质量星历、球形接触代理与三维模型有不同用途，模型外观不能用于推断接触。

地月贴图由 Solar System Scope 以 CC BY 4.0 许可提供，来源和署名见随附 bodies/README.md。
