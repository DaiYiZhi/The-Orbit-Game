# 可选的桌面视口

从 [主构建说明](../README.md) 完成安装后，运行 `./install/orbit --godot /absolute/path/to/godot`。也可配置 `ORBIT_GODOT_EXECUTABLE` 在安装时将可执行文件放入 bin。需要 Godot 4.6 和支持 OpenGL 3.3 的桌面。发行时另附对应的许可证。

- 默认载入实验台和三个示例控制器。左键旋转，右键平移，滚轮缩放，双击跟随。
- `--empty` 启动空世界，`--frontend workbench` 只启用实验台。
- `--backend attitude --frontend attitude --frontend workbench` 加载实验台和姿态控制器。
- `--headless --self-test` 自动运行一次验证并退出。客户端与物理服务通过本机回环接口通信。

安装目录的 `mods/<id>` 保存后端包，`frontend/mods/<id>/frontend` 保存前端脚本。模板见 [SDK](sdk.md)。二者均为可信代码。
