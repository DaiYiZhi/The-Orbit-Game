shader_type canvas_item;
render_mode unshaded;

// Sample the already composed map once per viewport, never the foreground
// controls. Blur only the rectangles that are actually over flight content.
uniform sampler2D scene : hint_screen_texture, repeat_disable, filter_linear;

void fragment() {
	vec2 p = SCREEN_UV;
	// Rotated 4 × 4 kernel prevents a bright point from producing
	// a cross-shaped reflection. Only visible floating panes use it.
	vec3 frost = vec3(0.);
	vec2 d = SCREEN_PIXEL_SIZE * clamp(.003 / SCREEN_PIXEL_SIZE.y,2.3,7.);
	for (int y=0; y<4; y++) {
		for (int x=0; x<4; x++) {
			vec2 q = vec2(float(x)-1.5,float(y)-1.5);
			q = vec2(.894*q.x+.447*q.y,.894*q.y-.447*q.x);
			frost += texture(scene,p+q*d).rgb * .0625;
		}
	}
	vec2 width = max(fwidth(UV),vec2(.000001));
	vec2 edge = min(UV,1.-UV)/width;
	float rim = 1.-smoothstep(.25,1.35,min(edge.x,edge.y));
	float light = clamp(1.0-.32*UV.x-.85*UV.y,0.,1.);
	vec3 tint = mix(vec3(.038,.054,.078),vec3(.097,.133,.169),light);
	float grain = fract(52.982 * fract(dot(FRAGCOORD.xy,vec2(.06711056,.00583715))));
	vec3 surface = tint + min(frost,vec3(.56))*.44 + (grain-.5)*.012;
	COLOR = vec4(mix(surface,vec3(.68,.79,.88),rim*(.18+.19*light)),COLOR.a);
}
