# 用 orbit_nbody 做有限质量多体实验

`orbit_nbody` 直接调用 C++ 的 `orbit::World`，使用项目随附的 REBOUND IAS15。每个物体的引力质量与惯性质量相同且严格为正。全体按牛顿引力相互作用，主星也会运动。这个程序关闭 Rail、外力、软化、Jolt、网络和画面，适用于孤立点质量系统。

## 开始实验

在已安装的引擎目录运行。下例采用 Linux 命令，Windows 可将程序名改为 `.\bin\orbit_nbody.exe`。输出目录需已存在，输出文件请选择新文件名。构建时打开 `ORBIT_BUILD_SCIENCE` 即可获得此目标，支持单独关闭游戏和宿主。

```sh
./bin/orbit_nbody --help
./bin/orbit_nbody --bodies 1000 --steps 100 --dt 0.05 --warmup 5 --sample-every 10 --verify --json disk.json --csv disk.csv
./bin/orbit_nbody --periods 100 --sample-every 4 --verify --json binary.json
./bin/orbit_nbody --fixture ring --bodies 17 --dt 60 --steps 40 --verify
```

| 参数 | 默认值和含义 |
|---|---|
| `--fixture` | 默认 `disk`，可选 `ring` 和 `binary` |
| `--bodies` | 总物体数，默认 64。disk 和 ring 支持 3 至 1000，指定 2 自动选择双星 |
| `--seed` | 仅用于 disk，默认 42，范围为无符号 32 位整数 |
| `--dt` | 两次请求停止时刻之间的仿真秒数，默认 0.05。IAS15 仍会自适应细分 |
| `--global-step` | 使用 IAS15 的 GLOBAL 自适应步长判据。对称环自动选用它，避免中心体近零加速度的舍入残差导致 PRS23 步长过小。星盘、双星和 CSV 默认保留 PRS23。复现环形 CSV 时也要加此选项。实际选择写入报告的 `adaptive_mode` |
| `--steps` | 测量的 `advance_to` 次数，默认 32，上限 1,000,000 |
| `--periods` | 双星整周期数，范围 1 至 10,000。与 `--dt` 互斥。默认每周期 16 次请求，可用 `--steps` 指定总次数，至少每周期 4 次 |
| `--warmup` | 在独立世界从相同初值预热，默认 4 次，范围 0 至 10,000。正式测量仍从原始初值开始 |
| `--sample-every` | 每隔多少次请求采一组物理量与轨迹，默认 1。始终包含初值和最终状态 |
| `--input` | 读取单个初值快照，取代内置初值。与 `--fixture`、`--bodies`、`--seed`、`--periods` 互斥 |
| `--json` | 写入完整的 `orbit.nbody.v1` 报告，标准输出只给摘要。省略时标准输出为完整 JSON |
| `--csv` | 写入各采样时刻每个物体的 SI 状态，顺序与初值相同 |
| `--verify` | 超出数值回归阈值时退出码为 2。输入或运行错误返回 1。正常结束返回 0 |

## 选择引力计算后端

默认 `--backend reference` 使用随项目发布的 REBOUND BASIC 直接求和。所有模式均由同一份 REBOUND 的 IAS15 推进。只替换引力求值，每个有质量的物体都向其他物体提供引力，调用者另加的力仍在引力之后求值。仅全 N 体世界接受这些可选后端。轨道星历外场沿用原路径。

```sh
./bin/orbit_nbody --bodies 1000 --backend reference --steps 64 --warmup 4 --dt 0.05 --sample-every 8 --verify --json reference.json
./bin/orbit_nbody --bodies 1000 --backend direct --threads 4 --steps 64 --warmup 4 --dt 0.05 --sample-every 8 --verify --compare --json cpu.json
./bin/orbit_nbody --bodies 1000 --backend opencl --steps 64 --warmup 4 --dt 0.05 --sample-every 8 --verify --compare --json gpu.json
./bin/orbit_nbody --bodies 1000 --backend cuda --steps 64 --warmup 4 --dt 0.05 --sample-every 8 --verify --compare --json cuda.json
```

- `direct` 按受力物体划分目标块。每个目标按原始顺序累加所有源，独立目标间无需并行归约。x86-64 运行时检测 AVX2，每个向量对应四个目标。数量不足四个时走标量路径。没有 AVX2 时保留同一求和次序的标量实现。全程双精度，使用平方根和除法，不采用近似倒平方根。默认 1 个线程，可用 `--threads 1` 至 `--threads 64` 指定总数，含发起线程。线程随世界常驻且不会超过目标块数。增加线程会引入唤醒和同步开销，建议实测不同物体规模与线程数。
- `opencl` 动态载入宿主的 OpenCL 运行库，在首个满足条件的 GPU 上编译 OpenCL C 1.2 双精度求和内核。要求设备支持双精度、非规格化数、无穷与 NaN、最近舍入及运行时编译。需要安装厂商驱动与平台加载器。无兼容设备、程序编译失败或设备失效时明确报错。没有自动切换到 CPU。每次积分器求值都要上传当前坐标和质量，读回加速度，传输及同步时间计入步进耗时。启动阶段的探测和编译不计入。小规模任务可能在 CPU 上更快。reference 和 opencl 仅允许 `--threads 1`，后者表示单线程提交 GPU 工作。
- `cuda` 通过 NVIDIA 驱动动态编译内嵌 PTX，选择计算能力至少 6.0 的首个设备。每个世界持有独立上下文，逐个目标按源顺序进行双精度求和。无需安装 CUDA Toolkit。每次求值上传位置并读回加速度，传输和同步均计入测量，启动探测、创建上下文和首次编译不计入。使用 `--threads 1` 或省略线程参数。用 `-DORBIT_TEST_CUDA=ON` 要求实际设备对照。关闭 `ORBIT_BUILD_GPU` 可以完全移除两个 GPU 后端。
- `--compare` 在计时结束后另用默认后端、相同初值和相同停止网格复算。适用于 direct、opencl 和 cuda。报告的 `reference_comparison` 包含所有采样时刻所有物体的最大位置误差、速度误差和数值严格相等标志。位置误差除以 R*、速度误差除以 P*/M。启用 `--verify` 时还要求这些归一化误差均不超过 10⁻⁸。比较缓存最多一百万个物体采样行，超出时增大 `--sample-every`。这里对比的是共享积分器的两种力实现，内置双星另有解析参考。
- `simulation.backend`、`implementation`、`device`、`threads_requested`、`threads` 分别记录请求的后端、选用的实现、设备、请求和实际使用的 CPU 线程数。报告的 `pairs` 只计无序物体对。直接并行算法为每个目标独立计算，两个正质量物体会分别作为对方的源。线程数相同也不能由该字段推出 FLOPS。
- C++ 用户可选 `WorldSpec::gravity_backend` 和 `gravity_threads`。枚举值为 `GravityBackend::Reference`、`Direct`、`CUDA` 或 `OpenCL`。调用 `gravity_info(spec, body_count)` 查看实现名与能力。设备探测成功后仍须通过实际建世界、推进与数值对照验证。可选 `-DORBIT_TEST_OPENCL=ON` 将 OpenCL 比较纳入支持本机执行的 CTest，缺少合格设备时该档位失败。默认验收不要求 GPU。

## 自定义初值

把下面三行保存为 `initial.csv`。这是一个带 3 m/s 整体平移的双体例子，初始时刻为 100 s。

```csv
time_s,id,mass_kg,x_m,y_m,z_m,vx_m_s,vy_m_s,vz_m_s
100,A,2e15,-50000,0,0,3,0,0
100,B,2e15,50000,0,0,3,0,0
```

```sh
./bin/orbit_nbody --input initial.csv --steps 60 --dt 1 --verify --json result.json --csv states.csv
```

CSV 使用逗号分隔，首行及列顺序固定，文件最多 1 MiB，数据行 2 至 1000 行。只接受无引号单行字段和有限实数。ID 只用 ASCII 字母、数字、点、下划线与短横线，不能以短横线开头，长度 1 至 96，必须唯一。所有行的 `time_s` 为同一非负时刻，坐标和速度相对同一个惯性系。输出 `time_s` 保留输入的时间原点，每行给出完整时刻值，不含 UTC 或历法换算。需要重放时，取导出 CSV 中同一时刻的全部数据行，带上表头即可。CSV 重启会重置积分器历史。若进程异常退出，已写入的部分 CSV 不代表完整运行。

## 初值与可复现性

- **binary** 的两颗星等质量，总引力参数为 10¹⁰ m³/s²，相距 10⁶ m，相对速度为 100 m/s。每个采样点独立计算两颗星的解析位置和速度。相位为从起点起的秒数乘 10⁻⁴ rad/s。
- **ring** 在可运动的主星周围布置半径 10⁶ m 的规则正多边形。每个卫星质量为主星的 10⁻¹⁰。初始向心加速度同时计入主星和其余卫星的引力。主星引力参数为 10¹⁰ m³/s²。
- **disk** 将 n 颗卫星放在不同轨道半径上，第 j 颗的半径为 10⁶ × (1 + j/n) m，j 从 0 开始。每颗依次消耗三个 MT19937 原始输出，除以 2³² 得到 u、v、w。质量比为 10⁻¹⁰ × (0.5 + u)，初相为 2πv，倾角为 0.1 × (w − 0.5) rad。初速按各自与主星的二体圆轨道估计。整体消除初始质心位移与速度，再开始多体积分。

`build` 给出引擎与 REBOUND 版本、平台、编译器、三个关键源码文件的 SHA-256 和诊断浮点精度。摘要对应构建前的原始源码文件，未涵盖全部构建工具或生成的二进制文件。`simulation` 给出引力常数、积分策略、请求网格与实验参数。完整报告含按实际顺序记录的 `initial_conditions`。跨平台数学库和浮点舍入可能导致位级差异，建议比较误差和收敛情况。

## 误差与计时

完整 JSON 的 `advance_ms` 保留按请求顺序排列的单次物理步进耗时。`timing_ms.over_50_ms` 为超过 50 ms 的调用次数，只有 `--dt 0.05` 时才直接对应 20 Hz 时间预算。`simulation.pairs` 为不同有限质量物体构成的无序对数，不含积分器重试或每步求值次数。

诊断使用带补偿的长双精度求和。K 为质心系动能，U 为所有无序对的引力势能，E = K + U。P 为输入惯性系线动量，L 为绕质心的角动量，R 为质心位置，M 为总质量，τ 为从实验起点经过的时间。

归一化使用初始尺度 D = K₀ + |U₀|，P* = √(M D)，R* 为相对初始质心的质量加权均方根半径，L* = R* P*。这样即使总线动量、总角动量或总机械能接近零，也无需除以接近零的守恒量。具体数值见 `normalization`。

| 字段 | 数值定义 |
|---|---|
| `energy_relative` | 机械能变化绝对值除以 D |
| `linear_momentum_normalized` | ‖P − P₀‖ / P* |
| `angular_momentum_normalized` | ‖L − L₀‖ / L* |
| `com_m`、`com_normalized` | ‖R − R₀ − τP₀/M‖，以及该值除以 R* |
| `binary_position_m`、`binary_velocity_m_s` | 仅内置双星，分别取两颗星对解析解的最大位置与速度误差 |

`samples` 保存每个采样点的原始量与误差，`maximum_error` 汇总各自最大值。`--verify` 要求四项归一化误差不超过 10⁻⁹，内置双星另要求位置误差不超过 0.01 m 且速度误差不超过 10⁻⁶ m/s。这些是本工具的回归检查值。守恒量接近常数本身不足以证明轨迹准确，尤其需要独立检查长期相位漂移、混沌敏感性与近遇。各预设初值互不重合，采样点最小中心距只统计离散时刻，不能排除两次采样之间的相遇。

`timing_ms` 的均值、最近秩分位数、最大值和总耗时只测量公开的 `World::advance_to`。其中包含事务检查点与轨迹记录。`simulation.realtime_factor` 是仿真时长除以这些调用的总墙钟秒数。`loop_including_samples` 另外包含循环内状态复制、守恒量计算和 CSV 写入，不含初始化、预热与最终 JSON 格式化。势能诊断本身是 O(N²)，性能实验可适当增大采样间隔。未测量游戏渲染、Jolt 接触或网络延迟。
