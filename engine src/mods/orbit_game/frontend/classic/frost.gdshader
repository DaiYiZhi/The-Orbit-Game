shader_type canvas_item;
render_mode unshaded;

// The first panel takes Godot's shared screen copy after the map pass.
// No other panel or foreground control should become part of the blur.
uniform sampler2D scene : hint_screen_texture, repeat_disable, filter_linear_mipmap;
uniform float blur_px = 2.0;

void fragment() {
	float radius = blur_px * clamp(1.0 / (760.0 * SCREEN_PIXEL_SIZE.y), .8, 2.);
	float level = log2(radius);
	vec2 d = SCREEN_PIXEL_SIZE * radius * .46;
	vec3 frost = .25 * (
		textureLod(scene, SCREEN_UV + d, level).rgb +
		textureLod(scene, SCREEN_UV - d, level).rgb +
		textureLod(scene, SCREEN_UV + vec2(d.x,-d.y), level).rgb +
		textureLod(scene, SCREEN_UV + vec2(-d.x,d.y), level).rgb);
	// Uniform tint and a fixed fine texture. Limit bright crossings behind
	// small type while retaining the hue of selected ships and their orbits.
	float peak = max(frost.r,max(frost.g,frost.b));
	float gray = dot(frost,vec3(.213,.715,.072));
	frost = mix(vec3(gray),frost,1.28);
	float grain = fract(52.982 * fract(dot(FRAGCOORD.xy,vec2(.06711056,.00583715))));
	COLOR.rgb += frost * (.98 / (1. + 2.7*peak)) + (grain-.5)*.012;
}
