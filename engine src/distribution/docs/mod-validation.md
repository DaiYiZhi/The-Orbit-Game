# 验证控制器

1. 依照 [构建说明](../README.md) 执行完整 CTest。检查空世界、控制器的所有启用组合、撤销、预测、失败窗口回滚、重复命令和事件顺序。
2. 按 [检查工具](../sdk_check/README.md) 验证清单、依赖和本机二进制。检查程序不执行库，实际的 ABI、状态恢复、受力和性能仍需单独验证。
3. 使用 [模板](sdk.md) 在全新目录配置、安装和运行第三方包，另测缺少前端和非法清单。
4. 安装后可执行 `./build/orbit_mod_fleet ./install/mods ./install/bin/JoltConsumer`，在无引力条件下核实 1,000 个物体、3,000 个控制器和 Jolt。单独记录配置、预热与步进时延。
5. 用 [科学实验](../science/README.md) 验证有限质量全 N 体的守恒和误差。客户端接入测试在独立的 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer) 中运行。
