shader_type canvas_item;
render_mode unshaded;

uniform vec2 extent = vec2(1440.,900.);

float hash21(vec2 p) {
    vec3 q = fract(vec3(p.xyx) * vec3(.1031, .1030, .0973));
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

float noise(vec2 p) {
    vec2 cell = floor(p);
    vec2 local = fract(p);
    local = local*local*(3.-2.*local);
    return mix(mix(hash21(cell),hash21(cell+vec2(1.,0.)),local.x),
               mix(hash21(cell+vec2(0.,1.)),hash21(cell+vec2(1.)),local.x),local.y);
}

float cloud(vec2 p) {
    mat2 tilt = mat2(vec2(1.65,1.16),vec2(-1.16,1.65));
    float v = 0.;
    float a = .5;
    for (int i = 0; i < 5; ++i) {
        v += a * noise(p);
        p = tilt*p+7.;
        a *= .52;
    }
    return v;
}

float stellar(vec2 p, float cell, float brightness) {
    vec2 tile = floor(p / cell);
    float ability = smoothstep(.65,1.,hash21(tile));
    vec2 d = (fract(p / cell)-.1-.8*vec2(hash21(tile+23.),hash21(tile+11.))) * cell;
    float dist2 = dot(d,d);
    return brightness * ability * (exp(-dist2*1.45) + .11 * exp(-dist2*.15));
}

void fragment() {
    vec2 px = UV * extent;
    vec2 p = (px - extent * vec2(.193,1.075)) / extent.y;
    float r = .635;
    float radius = length(p);
    float h = radius - r;
    float dust = cloud(vec2(UV.x,UV.y*.69) * 4.);
    vec3 sky = vec3(.014,.027,.060) + vec3(.045,.10,.159) * dust;
    sky += vec3(.24,.27,.3) * stellar(px,14.,1.) + vec3(.79,.8,.94)*stellar(px+89.,34.,1.);
    sky += vec3(.45,.61,.75) * dust * smoothstep(.51,.88,dust)*.39;
    vec3 rim = mix(vec3(.22,.81,.87),vec3(.99,.74,.47),smoothstep(.12,.53,p.x));
    if (h > 0.) {
        sky += rim * (.43*exp(-59.*h) + .13*exp(-10.*h) + .31*exp(-390.*h));
    } else {
        vec3 n = vec3(p/r,sqrt(max(0.,1.-dot(p,p)/(r*r))));
        float light = dot(n,normalize(vec3(.38,-.45,-.88)));
        vec2 uv = vec2(atan(n.x,n.z),asin(n.y));
        uv = mat2(vec2(.92,-.38),vec2(.38,.92))*uv;
        float basin = cloud(uv*5.+13.);
        float lace = cloud(uv*vec2(8.,30.)+vec2(basin*4.,basin*2.5));
        float ice = smoothstep(.48,.68,lace-.08*basin);
        float mainland = smoothstep(.495,.53,basin-.04*lace);
        vec3 terrain = mix(vec3(.021,.17,.27),vec3(.13,.36,.41),mainland);
        terrain = mix(terrain,vec3(.83,.9,.91),ice*.85);
        float sun = smoothstep(-.22,.33,light);
        sky = terrain * (.075+1.05*sun) + vec3(.009,.019,.033);
        sky += rim*(.65*pow(1.-n.z,4.)+.15*sun*pow(1.-n.z,1.3));
        sky += vec3(.95,.67,.33)*smoothstep(.67,.74,noise(uv*365.))*mainland*(1.-ice)*(1.-sun)*.32;
    }
    float gleam = length(p-vec2(.46,-.44));
    sky += vec3(1.,.69,.40)*.31*exp(-gleam*9.);
    sky *= 1.-.81*smoothstep(.46,.82,UV.x);
    sky *= 1.-.32*smoothstep(.79,1.,UV.y);
    COLOR = vec4(sky,1.);
}
