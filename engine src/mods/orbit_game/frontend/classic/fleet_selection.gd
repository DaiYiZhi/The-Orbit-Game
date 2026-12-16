extends RefCounted
## A selection is a set of scenario IDs. No controller handles, live state,
## maneuver tokens or trajectory caches are persisted.
const FILE:="user://orbit_game_formations.json"
var members:Dictionary={}
var groups:Dictionary={}
var revision:=0
var _path:=""
var _level:=""
var _saved:Dictionary={}
var _ships:Dictionary={}
var _valid:=true


func begin(level:String,ships:Dictionary,path:=FILE) -> void:
	_level=level
	_path=path
	_ships=ships
	if not FileAccess.file_exists(path):
		return
	var data=JSON.parse_string(FileAccess.get_file_as_string(path))
	_valid=data is Dictionary and data.get("version")==1 and data.get("levels") is Dictionary
	if not _valid:
		return
	_saved=data.levels
	var records=_saved.get(level,{})
	_valid=records is Dictionary
	if not _valid:
		return
	for key in records:
		if not records[key] is Array:
			_valid=false
			return
		groups[key]=records[key]


func select(ids:Array,add:=false) -> void:
	var result:Dictionary=members.duplicate() if add else {}
	for id in ids:
		if id is String and _ships.has(id):
			result[id]=true
	members=result
	revision+=1


func toggle(id:String) -> void:
	if not _ships.has(id):
		return
	if not members.erase(id):
		members[id]=true
	revision+=1


func recall(key:String) -> int:
	if not groups.has(key):
		return -1
	var ids:Array=groups[key]
	select(ids)
	return ids.size()-members.size()


func save(key:String,remove:=false) -> String:
	key=key.strip_edges()
	if not _valid:
		return "编队文件无法读取，已保留原文件。"
	if key.is_empty() or key.length()>40:
		return "请输入 1 至 40 个字符的编队名称。"
	if not remove and members.is_empty():
		return "请先选择飞船。"
	var records:=groups.duplicate()
	if remove:
		records.erase(key)
	else:
		records[key]=members.keys()
	var levels:=_saved.duplicate()
	levels[_level]=records
	var temp:=_path+".tmp"
	var file:=FileAccess.open(temp,FileAccess.WRITE)
	if file==null:
		return "无法创建编队文件。"
	file.store_string(JSON.stringify({"version":1,"levels":levels},"  ")+"\n")
	file.flush()
	var error:=file.get_error()
	file.close()
	if error!=OK or DirAccess.rename_absolute(ProjectSettings.globalize_path(temp),ProjectSettings.globalize_path(_path))!=OK:
		return "无法保存编队。"
	_saved=levels
	groups=records
	return ""
