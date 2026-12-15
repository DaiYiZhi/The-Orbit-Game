shader_type canvas_item;
render_mode unshaded;

// Read the completed chart texture. The window canvas can draw the entire
// HUD without a screen copy or a mid-frame mipmap pass.
uniform sampler2D chart : hint_default_black, repeat_disable, filter_linear;
uniform float blur_px = 1.7;

void fragment() {
	vec2 step_uv = SCREEN_PIXEL_SIZE * blur_px * clamp(1.0 / (760.0 * SCREEN_PIXEL_SIZE.y), .8, 2.);
	vec4 blurred = vec4(0.);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			vec2 offset = vec2(float(x), float(y));
			offset = vec2(.894*offset.x+.447*offset.y, .894*offset.y-.447*offset.x);
			blurred += texture(chart, SCREEN_UV + step_uv*offset);
		}
	}
	blurred /= 9.;
	// The chart has a transparent sky. It can tint the panel but must
	// never change the opacity of its surface or antialiased edges.
	vec3 frost = blurred.rgb + (1.0-blurred.a)*vec3(.0196,.0275,.0392);
	float peak = max(frost.r,max(frost.g,frost.b));
	float gray = dot(frost,vec3(.213,.715,.072));
	frost = mix(vec3(gray),frost,1.28);
	float grain = fract(52.982 * fract(dot(FRAGCOORD.xy,vec2(.06711056,.00583715))));
	COLOR.rgb += frost * (.98 / (1. + 2.7*peak)) + (grain-.5)*.012;
}
