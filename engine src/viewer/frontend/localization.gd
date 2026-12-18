extends RefCounted
## Viewer owns preference and discovery. Each enabled Mod owns a separate
## gettext domain, including any panels it reparents into a shared container.
signal changed(locale: String)
const PREFERENCE := "user://orbit_viewer_locale.json"
const DEFAULT := "zh_CN"
const VIEWER := "_viewer"
const MAX_BYTES := 4*1024*1024
var current := DEFAULT
var languages := {DEFAULT:"简体中文"}
var packages := {}
var attached := {}
var _host: Node
var _cache := {}
var _format := RegEx.new()
var _filename := RegEx.new()


static func domain_id(id: String) -> StringName:
	return StringName("orbit."+id)


func setup(host: Node, mods: PackedStringArray) -> void:
	_host = host
	_format.compile("%[-+0]*[0-9]*(?:[.][0-9]+)?[sdifcouxX%]|\\{[a-z_]+\\}")
	_filename.compile("^[a-z]{2,3}(_[A-Z][a-z]{3})?(_[A-Z]{2}|_[0-9]{3})?[.]po$")
	_discover(VIEWER,"res://i18n")
	for id in mods:
		if host._valid_id(id):
			_discover(id,"res://mods/"+id+"/frontend/i18n")
	var wanted := OS.get_environment("ORBIT_LOCALE")
	if wanted=="" and FileAccess.file_exists(PREFERENCE):
		var data = JSON.parse_string(FileAccess.get_file_as_string(PREFERENCE))
		if data is Dictionary and data.get("locale") is String:
			wanted = data.locale
	if languages.has(wanted):
		current = wanted
	attach(VIEWER,host)


func _discover(id: String, folder: String) -> void:
	var files := {}
	packages[id] = files
	if not DirAccess.dir_exists_absolute(folder):
		return
	for file in DirAccess.get_files_at(folder):
		if not _filename.search(file):
			continue
		var code := file.get_basename()
		files[code] = folder.path_join(file)
		if not languages.has(code):
			var name := TranslationServer.get_locale_name(code)
			languages[code] = "English" if code=="en" else (name if name!="" else code)


func _tokens(message: String) -> Array:
	var tokens := []
	for part in _format.search_all(message):
		tokens.append(part.get_string())
	return tokens


func _catalog(path: String, code: String) -> Translation:
	if _cache.has(path):
		return _cache[path]
	var file := FileAccess.open(path,FileAccess.READ)
	if not file or file.get_length()>MAX_BYTES:
		return null
	file.close()
	var source := ResourceLoader.load(path,"Translation",ResourceLoader.CACHE_MODE_IGNORE) as Translation
	if not source or source.get_locale()!=code:
		push_warning("Invalid localization file or Language header: "+path)
		return null
	# Skip a malformed translation without risking a format failure during
	# rendering. Catalogs in this API contain singular, context-free msgids.
	var checked := Translation.new()
	checked.locale = code
	for key in source.get_message_list():
		var value := String(source.get_message(key))
		if value.is_empty():
			continue
		if key.count("%")!=value.count("%") or _tokens(key)!=_tokens(value):
			push_warning("Translation placeholders differ in "+path+" for "+str(key))
			continue
		checked.add_message(key,value)
	_cache[path] = checked
	return checked


func attach(id: String, root: Node) -> void:
	if not attached.has(id):
		attached[id] = true
		_load(id)
	root.set_translation_domain(domain_id(id))


func _load(id: String) -> void:
	var domain := TranslationServer.get_or_add_domain(domain_id(id))
	for old in domain.get_translations():
		domain.remove_translation(old)
	domain.set_locale_override(current)
	var files: Dictionary = packages.get(id,{})
	var code := current if files.has(current) else current.get_slice("_",0)
	if files.has(code):
		var translation := _catalog(files[code],code)
		if translation:
			domain.add_translation(translation)


func detach(id: String) -> void:
	attached.erase(id)
	var domain := TranslationServer.get_or_add_domain(domain_id(id))
	for old in domain.get_translations():
		domain.remove_translation(old)


func _save() -> bool:
	var temp := PREFERENCE+".tmp"
	var file := FileAccess.open(temp,FileAccess.WRITE)
	if not file:
		return false
	file.store_string(JSON.stringify({"locale":current}))
	file.flush()
	var ok := file.get_error()==OK
	file.close()
	return ok and DirAccess.rename_absolute(ProjectSettings.globalize_path(temp),ProjectSettings.globalize_path(PREFERENCE))==OK


func _refresh(node: Node) -> void:
	# ID lists and literal user content opt out. In particular PopupMenu would
	# otherwise reshape every entry in a many-thousand-ship roster.
	if node.auto_translate_mode==Node.AUTO_TRANSLATE_MODE_DISABLED:
		return
	if node is Control or node is Window:
		node.notification(Node.NOTIFICATION_TRANSLATION_CHANGED)
	for child in node.get_children(true):
		_refresh(child)


func select(code: String, persist := true) -> bool:
	if not languages.has(code):
		return false
	if code!=current:
		current = code
		for id in attached:
			_load(id)
		# Refresh text in place. Keep focus, scroll offsets, drafts, units,
		# command receipts, prediction meshes and body selection intact.
		_refresh(_host)
		changed.emit(current)
	if persist and not _save():
		push_warning("Could not save language preference")
		return false
	return true


class Picker extends OptionButton:
	var codes := []

	func sync(code: String) -> void:
		select(codes.find(code))


func picker() -> OptionButton:
	var button := Picker.new()
	button.name = "Language"
	button.tooltip_text = "Language / 语言"
	button.focus_mode = Control.FOCUS_NONE
	button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	button.fit_to_longest_item = false
	button.custom_minimum_size.x = 118.
	button.codes = languages.keys()
	for code in button.codes:
		button.add_item(languages[code])
	button.sync(current)
	button.item_selected.connect(func(index): select(button.codes[index]))
	changed.connect(button.sync)
	return button
