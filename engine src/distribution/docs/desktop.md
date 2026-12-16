# 连接独立客户端

原生 SDK 提供 `bin/orbit_server` 和 [WebSocket 协议](../server/README.md)。桌面入口、相机和 Godot 宿主由 [OrbitViewer](https://github.com/DaiYiZhi/OrbitViewer) 提供。仓库内的[可选 Mod](../mods/README.md)包含控制面板和轨道飞行界面源码。引擎可以在没有客户端的环境中编译和运行。桌面使用者可以将两个包分别解压，在 Viewer 根目录执行以下命令。

```sh
./orbit --engine "$ORBIT_ENGINE_ROOT" --sandbox
./orbit --engine "$ORBIT_ENGINE_ROOT" --empty
```

Windows 使用 `orbit.exe`。引擎根目录包含 `bin/orbit_server` 和原生控制器。客户端使用 127.0.0.1，通过私有管道传递端口和凭据。若已有宿主负责进程生命周期，传入 `--connect` 并通过私有标准输入提供服务端的就绪行，外部服务的退出由其创建者管理。
