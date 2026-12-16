extends RefCounted
const AU := 149597870700.0
const NAMES := {
	"sun":"太阳", "mercury":"水星", "venus":"金星", "earth":"地球", "moon":"月球",
	"jupiter":"木星", "saturn":"土星", "pluto":"冥王星", "charon":"卡戎",
	"io":"木卫一", "europa":"木卫二", "ganymede":"木卫三", "callisto":"木卫四", "titan":"土卫六",
	"mars":"火星", "jupiter_barycenter":"木星", "saturn_barycenter":"土星",
	"uranus_barycenter":"天王星", "neptune_barycenter":"海王星", "pluto_barycenter":"冥王星"
}


static func distance(value: float, metric := true) -> String:
	if not metric:
		return str(value)+" u"
	if value>=AU*.08:
		return "%.2f AU"%(value/AU)
	if value>=1e9:
		return "%.2f Gm"%(value/1e9)
	if value>=1000:
		return "%.1f km"%(value/1000)
	if value>=1:
		return "%.1f m"%value
	return "%.1f mm"%(value*1000)
