shader_type canvas_item;
render_mode unshaded;

// Fixed rails sit beside the map. No screen copy for these surfaces.
void fragment() {
	float light = clamp(1.0-.38*UV.x-.80*UV.y,0.,1.);
	vec3 tint = mix(vec3(.039,.055,.079),vec3(.098,.136,.172),light);
	float grain = fract(52.982 * fract(dot(FRAGCOORD.xy,vec2(.06711056,.00583715))));
	COLOR = vec4(tint + (grain-.5)*.011,COLOR.a*.96);
}
