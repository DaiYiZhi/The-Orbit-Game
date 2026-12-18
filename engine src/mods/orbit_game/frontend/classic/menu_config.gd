extends RefCounted
const Catalog = preload("res://mods/orbit_game/frontend/text.gd")
## Only data and the actions below may be supplied by a personal menu file.
## Layout is built off-tree. The caller swaps it in only after validation.
const SCENE = preload("res://mods/orbit_game/frontend/classic/menu_layout.tscn")
const DEFAULTS := "res://mods/orbit_game/frontend/classic/menu.json"
const LIMIT := 524288
const ACTIONS := ["start","trial","live","settings","quit","previous","next","customize","reload","help"]
const CONDITIONS := ["always","errors","benchmark","regular","fleet_burn","regions","histogram","goals","empty"]
const META := ["action","when","ink","variant","art","benchmark_text","fleet_text"]
const TYPES := ["row","column","canvas","spacer","label","button","rule","image"]
const LIMITS := {
	"font_scale":[.6,2.],"button_size":[9,64],"button_padding":[0,32],"button_radius":[0,48],
	"selection_padding":[0,40],"selection_width":[0,20],"selection_alpha":[0,1],
	"panel_padding":[0,95],"panel_radius":[0,100],"blur":[.1,24],
	"image_alpha":[0,1],"radius":[.01,6],"seed":[0,2147483647],"area_per_star":[500,1.e8],"orbits":[0,24],
	"line_width":[.1,8],"orbit_alpha":[0,1],"orbit_fade":[0,1],"tilt_deg":[-360,360],
	"marker_phase":[0,1],"marker_spacing":[-1,1],"marker_speed":[-2,2],
	"logo_radius":[1,128],"globe_radius":[1,256],"globe_divisions":[2,36],"ticks":[0,360],
	"globe_tilt_deg":[-360,360],"ring_tilt_deg":[-360,360],"bins":[1,24],
	"altitude_step":[1,10000000],"chart_font_size":[8,64],"bar_width":[.1,15]
}
const NODE_LIMITS := {"width":[0,4096],"height":[0,2160],"gap":[0,200],"size":[8,128],"ratio":[.01,100]}
var root: MarginContainer
var items := {}
var values := {}
var bindings := {}
var error := ""
var textures := {}


static func number(v, bounds: Array) -> bool:
	return (v is int or v is float) and is_finite(v) and v>=bounds[0] and v<=bounds[1]


static func strings(v) -> bool:
	if not v is Array or v.size()>512:
		return false
	for item in v:
		if not item is String or item.is_empty() or item.length()>256:
			return false
	return true


static func color_code(v) -> bool:
	return v is String and v.begins_with("#") and v.is_valid_html_color()


static func action_ok(action: String) -> bool:
	if action in ACTIONS:
		return true
	return (action.begins_with("select:") or action.begins_with("launch:")) and action.get_slice(":",1)!=""


static func read(path: String) -> String:
	var f := FileAccess.open(path,FileAccess.READ)
	if not f or f.get_length()>LIMIT:
		return ""
	return f.get_as_text().trim_prefix("\uFEFF")


func parse(raw: String) -> bool:
	var json := JSON.new()
	if raw.is_empty() or raw.to_utf8_buffer().size()>LIMIT:
		error = Catalog.t("菜单为空、无法读取或超过 512 KiB")
	elif json.parse(raw)!=OK:
		error = Catalog.t("第 %d 行 · %s")%[json.get_error_line(),json.get_error_message()]
	elif not json.data is Dictionary:
		error = Catalog.t("菜单最外层应为 JSON 对象")
	else:
		values = JSON.parse_string(read(DEFAULTS))
		root = SCENE.instantiate()
		items.Layout = root
		# Only authored controls have owners. A scroll bar's anonymous
		# children are implementation details and must never be exported.
		for node in root.find_children("*","Control",true,true):
			items[str(node.name)] = node
		error = validate(json.data)
		if not error.is_empty():
			root.free()
	return error.is_empty()


func validate(data: Dictionary) -> String:
	if data.get("schema") not in [values.schema,"cde2.flight-menu.v1"]:
		return Catalog.t("需要 schema = ")+values.schema
	for section in data:
		if section=="schema":
			continue
		var fields = data[section]
		if not values.has(section) or not fields is Dictionary:
			return Catalog.t("无效的配置分组 ")+section
		if section in ["nodes","keys"]:
			values[section] = fields
			continue
		for key in fields:
			if not values[section].has(key) or not valid_field(section,key,fields[key]):
				return Catalog.t("配置项无效   ")+section+"."+key
			values[section][key] = fields[key]
	for pair in ["star_fade","star_alpha","star_radius"]:
		var limits: Array = values.background[pair]
		if limits[0]>limits[1] or (pair=="star_fade" and limits[0]==limits[1]):
			return Catalog.t("请按从小到大排列 ")+pair
	for name in values["keys"]:
		var key := KEY_KP_ENTER if name=="KP_ENTER" else OS.find_keycode_from_string(name)
		var action = values["keys"][name]
		if not key or key in [KEY_F5,KEY_F6] or not action is String or not action_ok(action):
			return Catalog.t("无效的快捷键或动作 ")+name
		bindings[key] = action
	return configure_layout(values.nodes)


func valid_field(section: String, key: String, v) -> bool:
	var default_value = values[section][key]
	if section=="palette":
		return color_code(v)
	if key in ["titles","summaries"]:
		return v is Dictionary and v.values().all(func(title): return title is String)
	if key=="image":
		return image_name(v)
	if key in ["fonts","order","hidden"]:
		return strings(v) and (key!="fonts" or not v.is_empty())
	if default_value is Array:
		var limits := [0.,1.] if key in ["star_alpha","star_fade"] else [0.,12.] if key=="star_radius" else [-8.,8.]
		return v is Array and v.size()==2 and number(v[0],limits) and number(v[1],limits)
	if default_value is float or default_value is int:
		return LIMITS.has(key) and number(v,LIMITS[key]) and (key not in ["orbits","ticks","bins","globe_divisions"] or v==floorf(v))
	return typeof(v)==typeof(default_value) and (not v is String or v.length()<=4096)


static func image_name(value) -> bool:
	return value is String and (value.is_empty() or (value.is_valid_filename() and value.length()<256 and value.get_extension().to_lower() in ["png","jpg","jpeg","webp"]))


func load_images(directory: String) -> String:
	# Personal files are plain raster data, not Godot resources or scripts.
	var files := [values.background.image]
	for node in items.values():
		if node.has_meta("image"):
			files.append(node.get_meta("image"))
	for name in files:
		if name=="" or textures.has(name):
			continue
		var path := directory.path_join(name)
		var file := FileAccess.open(path,FileAccess.READ) if directory!="" else null
		if not file or file.get_length()>16777216 or textures.size()>=12:
			return Catalog.t("图片无法读取、超过 16 MiB 或多于 12 张 · ")+name
		file.close()
		var image := Image.new()
		if image.load(path)!=OK or image.get_width()>8192 or image.get_height()>8192:
			return Catalog.t("图片无效或长宽超过 8192 像素 · ")+name
		textures[name] = ImageTexture.create_from_image(image)
	return ""


func configure_layout(nodes: Dictionary) -> String:
	if nodes.size()>160:
		return Catalog.t("菜单节点过多")
	# Register new controls before moving anything. This also makes a full
	# exported configuration independent of JSON property order.
	for id in nodes:
		var spec = nodes[id]
		if not spec is Dictionary or not id.is_valid_identifier() or id.length()>64:
			return Catalog.t("无效节点名 ")+id
		if not items.has(id):
			if spec.get("type") not in TYPES or not spec.get("parent") is String:
				return Catalog.t("新增节点需要 type 和容器 parent · ")+id
			var node: Control
			match spec.type:
				"row": node = BoxContainer.new()
				"column":
					node = BoxContainer.new()
					node.vertical = true
				"canvas":
					node = Control.new()
					node.mouse_filter = Control.MOUSE_FILTER_IGNORE
					node.set_meta("canvas",true)
				"label": node = Label.new()
				"button": node = Button.new()
				"image":
					node = TextureRect.new()
					node.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
					node.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
					node.mouse_filter = Control.MOUSE_FILTER_IGNORE
				"rule": node = ColorRect.new()
				"spacer": node = Control.new()
			node.name = id
			root.add_child(node)
			items[id] = node
		elif spec.has("type"):
			return Catalog.t("内置节点不能替换类型 · ")+id
	for id in nodes:
		var spec: Dictionary = nodes[id]
		var item: Control = items[id]
		if spec.has("parent"):
			if not spec.parent is String: return Catalog.t("无效的父容器 · ")+id
			var parent = items.get(spec.parent)
			if not parent or not (parent is BoxContainer or parent.has_meta("canvas") or parent==root) or item==root or parent==item or item.is_ancestor_of(parent):
				return Catalog.t("无效的父容器 · ")+id
			if item.get_parent()!=parent:
				item.owner = null
				item.reparent(parent,false)
				item.owner = root
		for key in spec:
			if not apply_field(item,key,spec[key]):
				return Catalog.t("无效属性 nodes.")+id+"."+key
		if item is Button and not item.has_meta("action"):
			return Catalog.t("按钮缺少 action · ")+id
		if item is TextureRect and not item.has_meta("image"):
			return Catalog.t("图片节点缺少 image · ")+id
	for id in nodes:
		if not nodes[id].has("children"):
			continue
		var parent: Control = items[id]
		var order: Array = nodes[id].children
		var used := {}
		for key in order:
			if not items.has(key) or items[key].get_parent()!=parent or used.has(key):
				return Catalog.t("子节点缺失、重复或不属于 ")+id+" · "+key
			parent.move_child(items[key],used.size())
			used[key] = true
	return ""


func apply_field(node: Control, key: String, v) -> bool:
	if key in ["parent","type"]:
		return true
	if key in NODE_LIMITS and not number(v,NODE_LIMITS[key]):
		return false
	if key in META:
		if not v is String:
			return false
		match key:
			"ink":
				if not values.palette.has(v) and not color_code(v): return false
			"action":
				if not node is Button or not (action_ok(v) or (v=="choose" and node==items.SceneItem)): return false
			"when":
				if v not in CONDITIONS: return false
			"variant":
				if not node is Button or v not in ["normal","primary","accent","flat"]: return false
			"art":
				if v not in ["logo","globe","histogram","none"]: return false
			_:
				if not (node is Button or node is Label): return false
		node.set_meta(key,v)
		return true
	match key:
		"rect":
			if not node.get_parent() or not node.get_parent().has_meta("canvas") or not v is Array or v.size()!=4:
				return false
			for i in 4:
				if not number(v[i],[0.,1.]): return false
			if v[0]>=v[2] or v[1]>=v[3]: return false
			for i in 4:
				node.set_anchor(i,v[i],false,false)
				node.set_offset(i,0.)
		"image":
			if not image_name(v) or not (node is TextureRect or node is Button or node.has_meta("art")): return false
			node.set_meta("image",v)
		"children": return (node is BoxContainer or node.has_meta("canvas") or node==root) and strings(v)
		"visible","expand_x","expand_y","wrap":
			if not v is bool: return false
			match key:
				"visible": node.set_meta("enabled_in_menu",v)
				"expand_x": node.size_flags_horizontal = Control.SIZE_EXPAND_FILL if v else Control.SIZE_FILL
				"expand_y": node.size_flags_vertical = Control.SIZE_EXPAND_FILL if v else Control.SIZE_FILL
				"wrap":
					if not node is Label: return false
					node.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART if v else TextServer.AUTOWRAP_OFF
		"text":
			if not v is String or not (node is Label or node is Button): return false
			node.text = v
		"tooltip":
			if not v is String: return false
			node.tooltip_text = v
		"align":
			if not v is String: return false
			var align := ["left","center","right"].find(v)
			if align<0: return false
			if node is Button: node.alignment = align
			elif node is Label: node.horizontal_alignment = align
			else: return false
		"width": node.custom_minimum_size.x = v
		"height": node.custom_minimum_size.y = v
		"ratio": node.size_flags_stretch_ratio = v
		"size": node.add_theme_font_size_override("font_size",int(v))
		"gap":
			if not node is BoxContainer: return false
			node.add_theme_constant_override("separation",int(v))
		"vertical":
			if not node is BoxContainer or not v is bool: return false
			node.vertical = v
		"margins":
			if not node is MarginContainer or not v is Array or v.size()!=4: return false
			for i in 4:
				if not number(v[i],[0,300]): return false
				node.add_theme_constant_override("margin_"+["left","top","right","bottom"][i],int(v[i]))
		_: return false
	return true


func describe() -> Dictionary:
	# Export resolved properties, keeping the same stable node names and
	# dynamic text tokens used by the scene. A partial file is also valid.
	var data := values.duplicate(true)
	var nodes := {}
	for id in items:
		var item: Control = items[id]
		var spec: Dictionary = data.nodes.get(id,{})
		spec.visible = item.get_meta("enabled_in_menu",item.visible or item.has_meta("when"))
		spec.width = item.custom_minimum_size.x
		spec.height = item.custom_minimum_size.y
		spec.expand_x = bool(item.size_flags_horizontal & Control.SIZE_EXPAND)
		spec.expand_y = bool(item.size_flags_vertical & Control.SIZE_EXPAND)
		spec.ratio = item.size_flags_stretch_ratio
		if item is Label or item is Button:
			spec.text = item.text
			spec.size = item.get_theme_font_size("font_size") if item.has_theme_font_size_override("font_size") else values.style.button_size
			spec.align = ["left","center","right"][item.horizontal_alignment if item is Label else item.alignment]
		if item is Label:
			spec.wrap = item.autowrap_mode!=TextServer.AUTOWRAP_OFF
		if item is BoxContainer:
			spec.gap = item.get_theme_constant("separation")
			spec.vertical = item.vertical
			spec.children = item.get_children().map(func(child): return str(child.name))
		if item is MarginContainer:
			spec.margins = ["left","top","right","bottom"].map(func(side): return item.get_theme_constant("margin_"+side))
		if not item.tooltip_text.is_empty():
			spec.tooltip = item.tooltip_text
		for key in META:
			if item.has_meta(key):
				spec[key] = item.get_meta(key)
		nodes[id] = spec
	data.nodes = nodes
	return data
