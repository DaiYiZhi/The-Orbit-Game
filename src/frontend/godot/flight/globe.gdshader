shader_type spatial;
render_mode unshaded, cull_back;
varying vec3 local_point;
varying vec3 toward_eye;

void vertex() {
	local_point = VERTEX;
	toward_eye = (inverse(MODEL_MATRIX)*vec4(CAMERA_POSITION_WORLD,1.)).xyz - VERTEX;
}

void fragment() {
	vec3 n = normalize(local_point);
	vec2 cells = vec2(atan(n.y,n.x),asin(clamp(n.z,-1.,1.))) * (12./PI);
	vec2 d = abs(fract(cells+.5)-.5) / max(fwidth(cells),vec2(.0001));
	float line = 1. - smoothstep(.25,1.,min(d.x,d.y));
	float limb = 1. - smoothstep(0.,.12,dot(n,normalize(toward_eye)));
	ALBEDO = mix(vec3(.047,.065,.072),vec3(.35,.42,.45),line*.52+limb*.45);
}
