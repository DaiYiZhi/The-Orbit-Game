extends RefCounted
## Use the Game's domain for formatted strings, immediate drawing and data
## labels. Godot translates ordinary controls through the inherited domain.
static var _domain := TranslationServer.get_or_add_domain(&"orbit.orbit_game")


static func t(source: String) -> String:
	return _domain.translate(source)


static func reason(message: String) -> String:
	# Most responses are one gettext entry. These four diagnostics also carry
	# numbers, a filename or an ID. Keep their data and protocol text intact.
	var attempts := message.find(" 已尝试 ")
	if attempts>=0:
		var tail := message.substr(attempts+1)
		for key in ["已尝试 ","条，预算淘汰 ","，接触 ","，几何 ","，数值修正 "]:
			tail = tail.replace(key,t(key))
		return reason(message.left(attempts))+" "+tail
	for pair in [["缺少 ","，请打开「星历与时长」选择文件或目录。"],
			["估算最低 Δv / 可用上限（m/s） ","。请调整预算、保留燃料或时间窗口。"],
			["所选星历缺少关卡所需的主星 ",""]]:
		if message.begins_with(pair[0]) and message.ends_with(pair[1]):
			return t(pair[0])+message.trim_prefix(pair[0]).trim_suffix(pair[1])+t(pair[1])
	return t(message)
