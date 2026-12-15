extends RefCounted
const MAX_MODEL_BYTES := 16*1024*1024
static func decode(path: String) -> Dictionary:
	var file := FileAccess.open(path,FileAccess.READ)
	if file==null or file.get_length()<20 or file.get_length()>MAX_MODEL_BYTES:
		return {}
	var data := file.get_buffer(file.get_length())
	file.close()
	if (data.size()<20 or data.decode_u32(0)!=0x46546c67 or data.decode_u32(4)!=2
			or data.decode_u32(8)!=data.size() or data.decode_u32(16)!=0x4e4f534a):
		return {}
	var end := 20+data.decode_u32(12)
	if end>data.size() or end>2*1024*1024:
		return {}
	var header = JSON.parse_string(data.slice(20,end).get_string_from_utf8())
	if not header is Dictionary:
		return {}
	for name_key in ["buffers","images"]:
		var parts = header.get(name_key,[])
		if not parts is Array:
			return {}
		for part in parts:
			if not part is Dictionary or part.has("uri"):
				return {}
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	state.handle_binary_image_mode=GLTFState.HANDLE_BINARY_IMAGE_MODE_EMBED_AS_UNCOMPRESSED
	if document.append_from_buffer(data,"",state)!=OK or state.get_meshes().size()!=1:
		return {}
	# Keep only the mesh and its local node transform, never imported scene
	# objects. One cached ArrayMesh is shared by every visible instance.
	var mesh: ArrayMesh=state.get_meshes()[0].mesh.get_mesh()
	if mesh==null or mesh.get_surface_count()==0:
		return {}
	var nodes := state.get_nodes()
	for node in nodes:
		if node.mesh!=0:
			continue
		var local := Transform3D.IDENTITY
		var cursor = node
		var depth := 0
		while cursor!=null:
			depth+=1
			if depth>nodes.size() or cursor.parent>=nodes.size():
				return {}
			local=cursor.xform*local
			cursor=nodes[cursor.parent] if cursor.parent>=0 else null
		var bounds := local*mesh.get_aabb()
		var extent := bounds.get_longest_axis_size()*.5
		if (not local.is_finite() or not bounds.is_finite() or not is_finite(extent)
				or extent<1.e-7 or extent>1.e8 or absf(local.basis.determinant())<1.e-15):
			return {}
		local.origin-=bounds.get_center()

		return {"mesh":mesh,"local":local,"extent":extent}
	return {}
