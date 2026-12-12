shader_type spatial;
render_mode unshaded, cull_back;

uniform bool analytic = false;
uniform vec3 axis;
uniform float tangent_cos2;
uniform float numerator;
uniform float inv_distance;
uniform float inv_ratio;
uniform float far_layer;
uniform float max_depth;
varying vec3 local_point;
varying vec3 toward_eye;

void vertex() {
	if (analytic) {
		// Match the viewport's projection flip so the quad stays front facing.
		POSITION = vec4(VERTEX.x,VERTEX.y*sign(PROJECTION_MATRIX[1][1]),1.,1.);
		vec3 ray = (INV_PROJECTION_MATRIX * POSITION).xyz;
		local_point = mat3(INV_VIEW_MATRIX) * ray;
		toward_eye = -ray;
	} else {
		POSITION = PROJECTION_MATRIX * MODELVIEW_MATRIX * vec4(VERTEX,1.);
		local_point = VERTEX;
		toward_eye = (inverse(MODEL_MATRIX)*vec4(CAMERA_POSITION_WORLD,1.)).xyz - VERTEX;
	}
}

void fragment() {
	vec3 n;
	float incidence;
	float z;
	if (analytic) {
		vec3 ray = normalize(local_point);
		float cosine = dot(ray,axis);
		float disc = cosine*cosine-tangent_cos2;
		if (cosine <= 0. || disc < 0.) {
			discard;
		}
		// Stable near root, identical to Surface.hit in chart.gd. Never form
		// centre - radius in the shader when both can be millions of units.
		float t = numerator/(cosine+sqrt(disc));
		n = normalize(ray*(t*inv_distance)-axis);
		incidence = dot(n,-ray);
		z = t*normalize(toward_eye).z;
	} else {
		z = -VERTEX.z*inv_ratio;
		n = normalize(local_point);
		incidence = dot(n,normalize(toward_eye));
	}
	// Keep full local depth. Map the rest of the solar system monotonically
	// behind the path/ship layer, including meshes moved inside the frustum.
	if (z > far_layer) {
		z = mix(far_layer,max_depth,min(1.,log2(z/far_layer)/40.));
	}
	vec4 clip = PROJECTION_MATRIX * vec4(0.,0.,-z,1.);
	float ndc = clip.z/clip.w;
	DEPTH = CLIP_SPACE_FAR < 0. ? ndc*.5+.5 : ndc;
	vec2 cells = vec2(atan(n.y,n.x),asin(clamp(n.z,-1.,1.))) * (12./PI);
	vec2 width = fwidth(cells);
	vec2 d = abs(fract(cells+.5)-.5) / max(width,vec2(.000001));
	vec2 lines = (1. - smoothstep(vec2(.25),vec2(1.),d)) * smoothstep(vec2(0.),vec2(.000002),width);
	vec2 minor = abs(fract(cells*5.+.5)-.5)/max(width*5.,vec2(.000001));
	vec2 detail = smoothstep(vec2(.00001),vec2(.0001),width)*(1.-smoothstep(vec2(.005),vec2(.02),width));
	lines = max(lines,.5*detail*(1.-smoothstep(vec2(.1),vec2(.85),minor)));
	float limb = 1. - smoothstep(0.,.12,incidence);
	vec3 base = mix(vec3(.102,.116,.132),vec3(.071,.079,.093),incidence);
	ALBEDO = mix(base,vec3(.72,.76,.80),max(lines.x,lines.y)*.26+limb*.80);
}
