shader_type spatial;
render_mode unshaded, cull_back;

uniform int profile = 2;
uniform vec4 tint : source_color = vec4(1.);
uniform vec3 light_direction = vec3(0.);
uniform bool mapped = false;
uniform sampler2D albedo_map : source_color, filter_linear_mipmap, repeat_enable;
varying vec3 local_point;

float hash31(vec3 p) {
    p = fract(p * vec3(.1031, .1030, .0973));
    p += dot(p, p.yzx + 33.33);
    return fract((p.x + p.y) * p.z);
}

float grain(vec3 p) {
    vec3 cell = floor(p);
    vec3 f = fract(p);
    f = f*f*(3.-2.*f);
    vec3 x = vec3(1.,0.,0.);
    vec3 y = vec3(0.,1.,0.);
    vec3 z = vec3(0.,0.,1.);
    return mix(
        mix(mix(hash31(cell),hash31(cell+x),f.x),mix(hash31(cell+y),hash31(cell+y+x),f.x),f.y),
        mix(mix(hash31(cell+z),hash31(cell+z+x),f.x),mix(hash31(cell+y+z),hash31(cell+y+z+x),f.x),f.y),f.z);
}

float turbulent(vec3 p) {
    float sum = 0.;
    float a = .51;
    for (int i=0; i<5; ++i) {
        sum += a*grain(p);
        p = p.zxy*2.11 + vec3(7.1,4.7,5.2);
        a *= .51;
    }
    return sum;
}

void vertex() {
    local_point = VERTEX;
}

void fragment() {
    vec3 p = normalize(local_point);
    vec3 n = normalize(NORMAL);
    vec3 l = length(light_direction)>.5 ? mat3(VIEW_MATRIX)*light_direction : normalize(vec3(-.65,.55,.65));
    float cosine = dot(n,l);
    float phase = smoothstep(-.13,.19,cosine);
    float diffuse = sqrt(max(0.,cosine));
    float edge = 1.-clamp(dot(n,VIEW),0.,1.);
    vec3 base = tint.rgb;
    vec3 air = vec3(.1,.14,.2);
    float haze = .11;
    vec3 glow = vec3(0.);
    // Tilt the illustrative terrestrial map relative to the ecliptic.
    // Longitude is a fixed visual reference, independent of simulation time.
    if (profile==1) {
        p.yz = mat2(vec2(.91748,.39777),vec2(-.39777,.91748))*p.yz;
    }
    if (mapped) {
        vec2 uv = vec2(.5+atan(p.y,p.x)/TAU,.5-asin(clamp(p.z,-1.,1.))/PI);
        vec2 dx=dFdx(uv);
        vec2 dy=dFdy(uv);
        dx.x-=round(dx.x);
        dy.x-=round(dy.x);
        uv.y=clamp(uv.y,.0006,.9994);
        base=textureGrad(albedo_map,uv,dx,dy).rgb;
    }
    if (profile==1) {
        float basin=turbulent(3.*p+4.);
        if (!mapped) {
            base=mix(vec3(.025,.14,.31),vec3(.28,.45,.21),smoothstep(.515,.534,basin));
        }
        float water=smoothstep(.025,.14,base.b-max(base.r,base.g));
        base=mix(base*vec3(1.04,1.1,1.06),base*vec3(.63,1.13,1.38)+vec3(.012,.043,.09),water);
        vec3 wind=p*vec3(8.,8.,18.)+vec3(1.1,-1.6,1.3)*basin*2.7;
        wind.xy+=vec2(-p.y,p.x)*sin(7.*p.z)*1.5;
        float cover=smoothstep(.47,.735,turbulent(wind));
        base=mix(base,vec3(.91,.966,1.),cover*.76);
        float sparkle=pow(max(0.,dot(reflect(-l,n),VIEW)),42.);
        glow=vec3(.52,.74,.91)*sparkle*water*(1.-cover)*phase;
        air=vec3(.18,.55,1.);
        haze=1.;
    } else if (profile==2 || profile==4) {
        if (!mapped) {
            float stone=turbulent(p*5.1+11.);
            base*=.42+.86*stone;
        }
        if (profile==4) {
            base=mix(base,vec3(.89,.82,.74),smoothstep(.92,.99,abs(p.z)+.05*grain(p*23.)));
            haze=.28;
            air=vec3(.94,.48,.25);
        }
    } else if (profile>=3) {
        float weather=turbulent(p*vec3(4.,4.,14.));
        float latitude=p.z+.016*(weather-.5)+.008*sin(6.*p.x+weather*9.);
        float belt=.5+.5*sin(42.*latitude+1.15*sin(18.*latitude));
        float wisps=.5+.5*sin(150.*latitude+weather*3.);
        if (profile==5) {
            float pale=.78*belt+.13*wisps+.18*weather;
            base=mix(vec3(.54,.265,.145),vec3(1.,.915,.784),pale);
            vec2 delta=vec2(.52*p.x+.85*p.y,(p.z+.32)*1.8);
            float storm=length(delta)+.035*(weather-.5);
            if (p.x>0.) {
                base=mix(base,vec3(.98,.86,.71),1.-smoothstep(.175,.212,storm));
                base=mix(base,vec3(.79,.29,.14),1.-smoothstep(.13,.18,storm));
            }
        } else {
            base*=.72+.35*weather+.1*wisps+(.16*belt);
        }
        air=tint.rgb;
        haze=.55;
    }
    vec3 day=base*(.125+.82*diffuse+.075*phase);
    vec3 limb=air*haze*(.08*edge+.39*pow(edge,2.7)+.72*pow(edge,10.))*(.25+.75*phase);
    if (profile==0) {
        float cells=turbulent(p*42.);
        ALBEDO=mix(vec3(1.,.47,.13),vec3(1.,.99,.79),cells+.29-.34*edge);
    } else {
        ALBEDO=day+limb+glow+vec3(.009,.016,.036)*(1.-phase);
    }
}
