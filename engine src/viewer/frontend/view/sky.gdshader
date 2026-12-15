shader_type canvas_item;
render_mode unshaded;

// Screen-space stars at infinity. The seed is independent of the physics.
uniform vec2 turn;

float hash(vec2 p) {
    vec3 q = fract(vec3(p.xyx) * vec3(.1031, .1030, .0973));
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

float stars(vec2 p, float spacing, float cutoff) {
    vec2 cell = floor(p / spacing);
    float a = hash(cell);
    vec2 d = (fract(p / spacing) - .15 - .7 * vec2(hash(cell + 9.), hash(cell + 41.))) * spacing;
    float w = mix(.45, 1.3, hash(cell - 13.));
    float dot_falloff = 1.0 - smoothstep(0., w + .6, length(d));
    return smoothstep(cutoff, 1., a) * (dot_falloff + .065 * exp(-dot(d,d)/14.));
}

void fragment() {
    vec2 p = FRAGCOORD.xy + turn;
    vec2 uv = UV - .5;
    float veil = UV.y + .31 * UV.x + .03 * sin(8. * UV.x);
    float dust = exp(-9. * (veil-.55) * (veil-.55));
    vec3 color = vec3(.016, .028, .058) + vec3(.019, .046, .085) * dust;
    color += vec3(.012,.024,.040) * (1. - smoothstep(.09,.68,length(uv)));
    float bright = stars(p, 21., .71);
    float faint = stars(p * .94 + 21., 11., .76);
    color += vec3(.67, .84, 1.) * (bright * .73 + faint * (.18 + .18*dust));
    color += vec3(.95, .77, .58) * stars(p + 113., 51., .83);
    COLOR = vec4(color, 1.);
}
