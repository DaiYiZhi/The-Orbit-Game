# 检查后端控制器包

`orbit_mod_check` 检查使用 `orbit/mod.h` ABI v1 的原生控制器。它与宿主共用清单校验、平台入口选择和依赖排序。检查期间只把所选文件作为数据读取，不调用控制器代码。应用包（例如 `orbit_game`）和 Godot 前端包有各自的接口，不能作为控制器传给这个工具。

## 检查一个或多个包

在安装后的 SDK 根目录下运行。每个路径指向含有 `mod.json` 的包目录。需要显式列出依赖，同一个包只传一次。支持相对路径、空格和 Unicode。下面的示例使用可选的官方控制器。

Windows x86-64 发行包的 PowerShell 示例

```powershell
.\bin\orbit_mod_check.exe .\mods\sunlight
.\bin\orbit_mod_check.exe --json .\mods\propulsion .\mods\sunlight .\mods\attitude
```

Linux x86-64 发行包的示例

```sh
./bin/orbit_mod_check ./mods/sunlight
./bin/orbit_mod_check --json ./mods/propulsion ./mods/sunlight ./mods/attitude
```

开发中的包可以位于 SDK 外。加 `--manifest-only` 即可在编译前核对当前平台的入口声明、能力和依赖关系。该模式不会打开原生模块文件，`package_sha256` 为 JSON 的 `null`。路径以连字符开头时，在路径列表前加 `--`。

默认模式同时检查当前平台的库文件是否存在、类型和大小是否合规，并输出 SHA-256。摘要覆盖原始清单字节、一个零字节和当前平台库文件字节。更改空白、换行或当前平台库文件都会改变摘要。摘要不含安装路径、资源或所依赖模块的内容。每个包应分别保存摘要。

工具返回码为 0 表示通过，1 表示校验失败，2 表示命令行用法错误。`--json` 返回一个带有 `schema: "orbit.controller-check.v1"` 的对象。成功时读取 `controllers` 列表，失败时读取 `error`。依赖先于依赖它的包，同一时刻可装载的包按 ID 字典序排列。遇到缺包会列出依赖两端，遇到循环会给出一条完整链路，例如 `alpha -> zulu -> alpha`。

**通过静态检查仍需单独验证运行行为。** 工具没有验证库的导出符号、调用约定、依赖库可用性、回调实现和作者身份。它也不会缓存或授权以后加载的文件。仅对已确认可信的代码调用 `Host::load`，加载时会重新读取并校验整个包集合。

## 从 C++ 读取同一份信息

包含 `<orbit/host.hpp>` 并链接 `orbit::host`。下面两个查询均返回独立的值副本。它们不给调用者提供插件指针、写权限或控制器的私有状态。

```cpp
#include <orbit/host.hpp>
#include <iostream>

void inspect(const std::vector<std::filesystem::path>& packages,
             const orbit::Host& running) {
    const auto planned = orbit::Host::inspect_controllers(packages);
    for (const auto& item : planned)
        std::cout << item.id << " " << item.version << " " << item.digest << '\n';

    for (const auto& item : running.controllers())
        for (const auto& command : item.commands)
            std::cout << item.id << " " << command << '\n';
}
```

静态检查失败时抛出异常。传入第二个参数 `true` 对应 `--manifest-only`。`running.controllers()` 只列出当前实例仍启用的控制器，无需重新打开文件，也不会触发插件回调。

| C++ 字段 | 报告中的对应字段 |
|---|---|
| `id`、`version`、`host_api`、`state_version` | 同名，分别描述包标识、包版本、接口版本及状态布局版本 |
| `platform`、`entry`、`period_s`、`prediction` | 同名，平台入口为包内相对路径，控制周期单位为仿真秒 |
| `dependencies`、`commands` | 同名，命令包含完整包名前缀 |
| `services`、`capabilities` | `requires`、`requests`，分别声明所需宿主服务与请求权限 |
| `digest` | `package_sha256`，仅检查清单时 C++ 返回空字符串 |
