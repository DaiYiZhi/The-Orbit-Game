shader_type spatial;
render_mode unshaded, depth_draw_never, cull_disabled;
uniform vec2 window;
void fragment() {
	if (UV.x < window.x || UV.x > window.y) {
		discard;
	}
	ALBEDO = vec3(.74, .79, .84);
	ALPHA = .14;
}
