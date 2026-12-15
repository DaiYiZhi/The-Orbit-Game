extends RefCounted
## Solar System Scope 2K maps, CC BY 4.0. Attribution and sources in
## bodies/README.md. Cloud cover and other bodies are illustrative.
const SURFACE = preload("res://mods/orbit_game/frontend/surfaces.gdshader")
const BODIES := {
	"sun":[0,"ffda86"],
	"earth":[1,"64c7ff"],
	"moon":[2,"dedbd4"],
	"mercury":[2,"bda69a"],
	"venus":[3,"eed298"],
	"mars":[4,"db8053"],
	"jupiter":[5,"f0c49f"],
	"jupiter_barycenter":[5,"f0c49f"],
	"saturn":[6,"eed79f"],
	"saturn_barycenter":[6,"eed79f"],
	"uranus":[7,"99dcdf"],
	"uranus_barycenter":[7,"99dcdf"],
	"neptune":[7,"6296ed"],
	"neptune_barycenter":[7,"6296ed"],
	"io":[2,"d5b66d"],
	"europa":[2,"e7caa8"],
	"ganymede":[2,"bcaaa1"],
	"callisto":[2,"a6958b"],
	"titan":[3,"efa55d"],
	"pluto":[2,"c7aea2"],
	"charon":[2,"a99896"],
}


static func _map(id: String) -> Texture2D:
	var path := "res://mods/orbit_game/frontend/bodies/%s/albedo.jpg"%id
	var file := FileAccess.open(path,FileAccess.READ)
	if file==null or file.get_length()>3*1024*1024:
		return null
	var picture := Image.new()
	if picture.load_jpg_from_buffer(file.get_buffer(file.get_length()))!=OK:
		return null
	if picture.get_width()!=2048 or picture.get_height()!=1024:
		return null
	picture.generate_mipmaps()
	return ImageTexture.create_from_image(picture)


static func bind(view) -> void:
	for id in BODIES:
		var material := ShaderMaterial.new()
		material.shader=SURFACE
		var tint := Color(BODIES[id][1])
		material.set_shader_parameter("profile",BODIES[id][0])
		material.set_shader_parameter("tint",tint)
		if id in ["earth","moon"]:
			var texture := _map(id)
			if texture!=null:
				material.set_shader_parameter("mapped",true)
				material.set_shader_parameter("albedo_map",texture)
		view.bind_surface(id,material,tint,"" if id=="sun" else "sun")


static func unbind(view) -> void:
	for id in BODIES:
		view.bind_surface(id,null)
