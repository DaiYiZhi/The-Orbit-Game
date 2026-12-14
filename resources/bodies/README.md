# 天体外观

在 `<DataRoot>/bodies/<body_id>/` 下新建 `visual.json` 和它引用的文件。使用与关卡完全相同的 ID，例如 `earth`、`moon`。个人目录优先于随游戏发布的同名目录。运行中的窗口会检查保存的改动。移走个人目录可恢复默认外观。

## 球面

```json
{
  "mode": "globe",
  "albedo": "albedo.jpg"
}
```

用 2:1 等距柱状投影的 JPEG 或 PNG，北极在上。远景和近景都按同一套经纬度采样，沿场景 +Z 取北极，由场景中的太阳方向决定明暗。贴图方向固定，仅用于辨认天体，不表示指定历元的实际自转和地理经度。

## 不规则外形

```json
{
  "mode": "mesh",
  "model_path": "model.glb",
  "reference_radius": 1
}
```

原点放在天体中心。`reference_radius` 表示实况半径对应的模型长度，归一化模型用 1。支持与[飞船](../ships/README.md)相同的相对路径、静态网格和校正字段。天体渲染采用基础颜色和底色贴图。主图的鼠标拾取和视线遮挡按三角面计算，接触和轨道继续使用原有 Jolt 与 Rail 数据。没有这个天体的关卡不会新增天体。

[火卫一模型](phobos/model.glb)是为游戏绘制的低面数示意模型，无测绘精度。默认渡舟关卡的星历中没有火卫一。

## 图像来源和许可

下列两张图片来自 [Solar System Scope 的 Solar Textures](https://www.solarsystemscope.com/textures/)，作者为 Solar System Scope，使用 [Creative Commons Attribution 4.0 International](https://creativecommons.org/licenses/by/4.0/) 许可。分发的原图只改了文件名，游戏在渲染时叠加方向光照和轮廓。

| 文件 | 原图 |
|---|---|
| [earth/albedo.jpg](earth/albedo.jpg) | [Earth Day Map 2K](https://www.solarsystemscope.com/textures/download/2k_earth_daymap.jpg) |
| [moon/albedo.jpg](moon/albedo.jpg) | [Moon 2K](https://www.solarsystemscope.com/textures/download/2k_moon.jpg) |
