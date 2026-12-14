# 自定义 Godot 主菜单

本页适用于打开飞行窗口后看到的场景选择页。飞行中的仪表、暂停面板、共享实况确认、机动确认和设置对话框有各自的行为。主菜单只决定入口及显示，不修改仿真数据或确认要求。

## 在游戏里改

1. 点击主菜单「自定义」或按 **F6**。左侧可改常用项，右侧可直接编辑 JSON。先试「填入示例」，再点「预览」。预览不写盘，按 F6 可以继续编辑。
2. 「展开配置」会把当前布局和默认值展开到右侧，可查找所有节点名、按钮动作、配色和默认参数。只想改几处时，使用下面的短配置更方便，后续升级时其他项会继续采用新版默认值。
3. 「保存并应用」把 UTF-8 文件写到 `<DataRoot>/ui/menu.json`。默认 Windows 位置是源目录旁边的 `The Orbit Game Runtime\data\ui\menu.json`。启动器使用当前数据目录，换安装位置无需改文件内的路径。保存前会检查外部修改，先写临时文件再替换。
4. 用外部编辑器改文件后，关闭自定义面板，在主菜单按 **F5** 重新读取。F5 会放弃未保存的面板内容。「撤销本次修改」恢复开始编辑时的菜单，「恢复内置」填入最小配置，确认保存后下次启动也会使用默认值。
5. 格式错误会显示提示。启动时回退到内置布局，重新加载失败时保留当前布局。即使隐藏了菜单、按钮或修改了快捷键，**F6** 仍能打开编辑器。也可将个人文件移走，按 F5 恢复。F5 和 F6 保留给配置操作。

从 Operator 打开的本机场景窗口支持保存。在没有个人数据目录的单独 Godot 测试窗口中可以预览，保存按钮会禁用。个人菜单仅作用于本机，其他订阅者的菜单不受影响。

## 最小示例

下例交换列表和详情的位置，设置默认选中项并增加一个月轨教学入口。另有可直接使用的[薄荷色菜单](../examples/menus/mint.json)。

```json
{
  "schema": "the_orbit_game.flight-menu.v1",
  "scenes": {
    "first": "tutorial",
    "order": ["tutorial", "solar"],
    "titles": {"solar": "自由飞行"}
  },
  "palette": {"accent": "#95f2d4"},
  "nodes": {
    "Layout": {"margins": [42, 32, 42, 32]},
    "Body": {"children": ["Card", "Browser"], "gap": 36},
    "Browser": {"width": 340},
    "Heading": {"text": "选择任务", "size": 30},
    "Lesson": {"type": "button", "parent": "Header", "text": "月轨练习", "action": "launch:tutorial"},
    "Live": {"parent": "Footer", "variant": "flat"}
  }
}
```

## 字段说明

`schema` 必填。其余分组可省略。除 `keys` 以外，配置只覆盖指定的属性。内置值见 [menu.json](../src/frontend/godot/flight/menu.json)。文件上限 512 KiB。

| 分组 | 可改内容 |
| --- | --- |
| `scenes` | `first` 指定初选 ID，`order` 中的场景排在最前，其余按目录排列。`hidden` 是要隐藏的 ID 列表。`titles` 和 `summaries` 是按 ID 覆盖的标题和简介。至少保留一个场景。添加、部署和修改实际关卡见[关卡说明](../examples/levels/README.md)。 |
| `nodes` | 覆盖内置节点或新建行、列、文字、按钮、图片、分隔线及空白。节点名区分大小写。 |
| `palette` | 字体、按钮、玻璃面板、描边、星空、轨道与标记的颜色。使用 `#RRGGBB` 或 `#RRGGBBAA`。 |
| `style` | `fonts` 是按优先级排列的系统字体名。`font_scale` 为菜单字号倍率，`button_size` 为通用字号。可调按钮和选中项内边距、圆角、选中线宽、面板内边距和模糊强度。`glass` 控制磨砂，「减少透明效果」优先。 |
| `background` | `planet` 和 `stars` 可单独关闭。坐标用窗口宽、高的比例，`radius` 以窗口高度为单位。可调星点密度、随机种子、轨道数量、间距、角度、标记位置和速度。`orbits: 0` 可移除轨道。 |
| `art` | 标志、地球仪和高度分布图。可改半径、倾角、格线、刻度、图表行数和字号。两个分组的 `marker_speed` 均按每秒经过的路径比例计，0 为静止，负数为反向。「减少动效」会暂停动画。 |
| `text` | 场景目标、区域行、基准项目说明、海拔区间等动态文案。可使用 `{goal}`、`{label}`、`{count}`、`{low}`、`{high}`。 |
| `keys` | 整组替换快捷键。键名按 Godot 键名填写，例如 `{"Up":"previous","Down":"next","Enter":"start","KP_ENTER":"start","H":"help"}`。若改按键，也可同步改 `Hint.text`。 |

### 排版与控件

常用节点包括外框 `Layout`、纵向根容器 `Home`、标题栏 `Header`、主体 `Body`、列表区 `Browser`、详情卡 `Card`、详情内容 `Detail`、按钮栏 `Footer` 和场景按钮模板 `SceneItem`。控件尺寸使用逻辑像素，跟随全局缩放。

- `children` 指定行或列内的显示顺序，未列出的子项追加在后。用 `parent` 将控件移到另一行或列。`vertical` 改变排列方向，`gap` 改间距。`Layout.margins` 按左、上、右、下排列。
- `visible` 控制可见性，`width` 和 `height` 为最小尺寸。`expand_x`、`expand_y` 表示占用剩余空间，`ratio` 控制伸展权重。过大的尺寸和过长的文案可能挤出窗口，请先预览。
- 新增控件填写唯一名称，以及 `parent` 和 `type`。支持 `row`、`column`、`canvas`、`label`、`button`、`rule`、`spacer`、`image`。例如 `"Bar":{"type":"rule","parent":"Footer","width":2,"ink":"accent"}`。
- 自由定位时，先在 `nodes` 里加 `"Overlay":{"type":"canvas","parent":"Layout"}`。再加 `"Help":{"type":"button","parent":"Overlay","rect":[0.7,0.8,0.95,0.9],"text":"帮助","action":"help"}`。四个数是相对父画布的左、上、右、下边界，范围为 0 到 1。画布也可以放在行或列中，搭配 `width`、`height` 或伸展设置使用。
- `text`、`tooltip`、`size`、`ink`、`align` 和 `wrap` 分别调整文本、悬停说明、字号、颜色、对齐和标签换行。`ink` 可以填调色板名字或色值。`align` 取 `left`、`center`、`right`。按钮 `variant` 支持 `normal`、`flat`、`primary`、`accent`。
- `when` 支持 `always`、`benchmark`、`regular`、`fleet_burn`、`regions`、`histogram`、`goals`、`errors`、`empty`。可用 `benchmark_text`、`fleet_text` 分别替换基准和全队点火时的按钮或标签文案。
- 可用占位符有 `{number}`、`{id}`、`{title}`、`{summary}`、`{count}`、`{epoch}`、`{reference}`、`{regions}`、`{route}`、`{stop_s}`、`{metric}`、`{goals}`、`{errors}`。场景列表模板按每个场景替换，其他控件跟随当前选择。
- `action` 决定按钮和键盘动作。可选 `start`、`trial`、`live`、`settings`、`help`、`quit`、`previous`、`next`、`reload`、`customize`、`select:场景ID`、`launch:场景ID`。列表模板另支持 `choose`。动作只调用游戏现有入口，连接和机动等操作的确认流程保持不变。JSON 不执行脚本。
- `art` 取 `logo`、`globe`、`histogram` 或 `none`。个人图片与 `menu.json` 放在同一目录，文件名可含中文与空格。用 `"background":{"image":"背景.jpg","image_alpha":0.8}` 以居中裁切铺满窗口。用 `"Logo":{"image":"徽标.png"}` 替换标志，按钮加 `image` 设置图标，也可以新建图片控件并指定宽高。支持 PNG、JPEG、WebP，最多 12 张，每张不超过 16 MiB、长宽分别不超过 8192 像素。

## 在 Godot 编辑器里排版

打开 [Godot 项目](../src/frontend/godot/project.godot) 和 [menu_layout.tscn](../src/frontend/godot/flight/menu_layout.tscn)，在场景树里拖动控件，调整容器、外边距和最小尺寸。运行时按节点名绑定控件，保留现有节点名称、类型和功能元数据。列表中的 `SceneItem` 是重复生成按钮的模板，`Trial`、`Warning` 等条件控件仅在符合条件时出现。编辑器中展示模板，实际场景、图表、背景、字体和磨砂在运行时加载。

修改源场景或内置配置后按[构建说明](build-test.md)更新安装版。普通用户编辑个人 JSON 无需重建。
