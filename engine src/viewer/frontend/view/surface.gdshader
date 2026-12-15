shader_type spatial;
render_mode unshaded, cull_back;

// All detail is in object coordinates, so the authoritative attitude moves
// the markings. The directional key light belongs only to this viewport.
uniform vec4 tint : source_color = vec4(.35, .75, .9, 1.);
varying vec3 point;

float hash(vec3 p) {
    p = fract(p * .1031);
    p += dot(p, p.yzx + 33.33);
    return fract((p.x + p.y) * p.z);
}

float value_noise(vec3 p) {
    vec3 i = floor(p);
    vec3 f = fract(p);
    f = f*f*(3. - 2.*f);
    vec3 x = vec3(1.,0.,0.);
    vec3 y = vec3(0.,1.,0.);
    vec3 z = vec3(0.,0.,1.);
    return mix(
        mix(mix(hash(i),hash(i+x),f.x),mix(hash(i+y),hash(i+y+x),f.x),f.y),
        mix(mix(hash(i+z),hash(i+z+x),f.x),mix(hash(i+y+z),hash(i+x+y+z),f.x),f.y), f.z);
}

void vertex() {
    point = VERTEX;
}

void fragment() {
    vec3 p = normalize(point);
    vec3 n = normalize(NORMAL);
    vec3 light = normalize(vec3(-.68,.62,.40));
    float lit = clamp(.07 + dot(n, light),0.,1.);
    float edge = 1. - clamp(dot(n,VIEW),0.,1.);
    vec3 pos = p * vec3(2.1,2.1,4.6) + 19.;
    float noise = .55 * value_noise(pos) + .27 * value_noise(2.3*pos) + .18 * value_noise(5.7*pos);
    float cloud = .5 + .5*sin(37.*p.z + 12.*noise + 2.*sin(17.*noise));
    float detail = smoothstep(.49,.68,noise + .10*cloud);
    vec3 base = mix(.44*tint.rgb, tint.rgb, .24*cloud + .73*detail);
    vec3 albedo = mix(base,vec3(.82,.90,.97),.46 * smoothstep(.54,.75,noise));
    float highlight = pow(max(dot(reflect(-light,n),VIEW), 0.), 20.);
    vec3 line = tint.rgb + vec3(.18,.23,.26);
    float meridian = 1. - smoothstep(.002,.002+max(fwidth(p.y),.001),abs(p.y));
    float lat = 1. - smoothstep(.001,.001+max(fwidth(p.z),.001),abs(p.z));
    float ink = max(lat, meridian * step(0.,p.x));
    vec3 surface = albedo * (.092 + 1.06*lit) + vec3(.086,.105,.12) * highlight;
    surface += line * (.09 * ink + pow(edge, 3.) * (.25 + .65*lit));
    surface += vec3(.005,.011,.023) * (1. - lit);
    ALBEDO = surface;
}
