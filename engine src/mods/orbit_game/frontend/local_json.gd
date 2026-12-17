extends RefCounted
## Publish a complete local document only after storage accepted every byte.
static func save(path:String,document:Dictionary) -> bool:
	var temp:=path+".%d-%d.tmp"%[OS.get_process_id(),Time.get_ticks_usec()]
	var file:=FileAccess.open(temp,FileAccess.WRITE)
	if file==null:
		return false
	file.store_string(JSON.stringify(document,"  ",true,true)+"\n")
	file.flush()
	var ok:=file.get_error()==OK
	file.close()
	var candidate:=ProjectSettings.globalize_path(temp)
	if ok and DirAccess.rename_absolute(candidate,ProjectSettings.globalize_path(path))==OK:
		return true
	DirAccess.remove_absolute(candidate)
	return false
