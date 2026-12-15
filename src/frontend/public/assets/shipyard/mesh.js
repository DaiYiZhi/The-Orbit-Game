(() => {
  "use strict";
  const X = [1, 0, 0], Y = [0, 1, 0], Z = [0, 0, 1];
  const add = (a, b, k = 1) => [a[0] + k*b[0], a[1] + k*b[1], a[2] + k*b[2]];
  const cross = (a, b) => [a[1]*b[2] - a[2]*b[1], a[2]*b[0] - a[0]*b[2], a[0]*b[1] - a[1]*b[0]];
  const unit = a => { const length = Math.hypot(...a); return a.map(x => x / length); };
  const polar = a => [Math.sin(a), Math.cos(a), 0];
  const tangent = a => [Math.cos(a), -Math.sin(a), 0];
  const tau = 2 * Math.PI;
  const rings = new Map();

  // Coordinates are already in the game's body frame. One tessellation is shared
  // by the preview, picking, the envelope and the final glTF triangle surfaces.
  function builder(batches, part, index, shell = false) {
    const groups = new Map();
    function surface(material) {
      if (!groups.has(material)) {
        const vertices = [];
        groups.set(material, vertices);
        batches.push({ part, index, shell, material, vertices });
      }
      return groups.get(material);
    }

    function quad(mat, a, b, c, d) {
      const n = unit(cross(add(b, a, -1), add(d, a, -1)));
      surface(mat).push(...a, ...n, ...b, ...n, ...c, ...n, ...a, ...n, ...c, ...n, ...d, ...n);
    }

    function box(mat, center, u, v, w, width, height, length) {
      const point = (i, j, k) => add(add(add(center, u, i*width/2), v, j*height/2), w, k*length/2);
      const a = point(-1,-1,-1), b = point(1,-1,-1), c = point(1,1,-1), d = point(-1,1,-1);
      const e = point(-1,-1,1), f = point(1,-1,1), g = point(1,1,1), h = point(-1,1,1);
      quad(mat, a, d, c, b);
      quad(mat, e, f, g, h);
      quad(mat, a, b, f, e);
      quad(mat, d, h, g, c);
      quad(mat, a, e, h, d);
      quad(mat, b, c, g, f);
    }

    // A profile consists of [axial position, radius, material to the next ring].
    function lathe(origin, profile, segments = 40, axis = Z, u = X) {
      const v = cross(axis, u);
      if (!rings.has(segments)) {
        rings.set(segments, Array.from({ length: segments }, (_, i) =>
          [Math.cos(tau*i/segments), Math.sin(tau*i/segments)]));
      }
      const radial = rings.get(segments).map(([x, y]) => add([x*u[0], x*u[1], x*u[2]], v, y));
      function ring([z, r]) {
        const point = add(origin, axis, z);
        return radial.map(dir => add(point, dir, r));
      }
      let start = ring(profile[0]);
      for (let k = 1; k < profile.length; k++) {
        const [z0, r0, mat] = profile[k-1], [z1, r1] = profile[k];
        const end = ring(profile[k]);
        const data = surface(mat);
        const normals = radial.map(dir => unit(add(dir.map(x => x*(z1-z0)), axis, r0-r1)));
        for (let i = 0; i < segments; i++) {
          const j = (i+1) % segments;
          const facet = segments <= 16 ? unit(add(normals[i], normals[j])) : null;
          const a = facet || normals[i], b = facet || normals[j];
          if (r0) data.push(...start[i], ...a, ...start[j], ...b, ...end[j], ...b);
          if (r1) data.push(...start[i], ...a, ...end[j], ...b, ...end[i], ...a);
        }
        start = end;
      }
    }

    function rod(mat, p, q, radius, segments = 8) {
      const delta = add(q, p, -1), length = Math.hypot(...delta);
      const axis = unit(delta), u = unit(cross(Math.abs(axis[0]) > 0.9 ? Y : X, axis));
      lathe(p, [[0,0,mat], [0,radius,mat], [length,radius,mat], [length,0]], segments, axis, u);
    }
    return { quad, box, lathe, rod };
  }

  function tank(g, z, r, h) {
    const cap = Math.min(r * .73, h * .26);
    const a = cap, b = h-cap, band = Math.min(r*.08, h*.045);
    const profile = [
      [0,0,"steel"], [0,.38*r,"ink"], [cap*.07,.38*r,"steel"], [cap*.07,.52*r,"hull"],
      [cap*.19,.73*r,"hull"], [cap*.42,.88*r,"hull"], [cap*.72,.96*r,"hull"],
      [a,.97*r,"steel"], [a,r,"steel"], [a+band,r,"dark"], [a+band,.976*r,"hull"],
      [a+band*1.7,.976*r,"paint"], [a+band*3,.976*r,"hull"],
      [b-band*1.65,.976*r,"steel"], [b-band*1.45,.976*r,"hull"],
      [b-band,.976*r,"dark"], [b-band,r,"steel"], [b,r,"steel"],
      [b,.97*r,"hull"], [h-cap*.42,.88*r,"hull"], [h-cap*.16,.69*r,"steel"],
      [h-cap*.08,.47*r,"dark"], [h,.47*r,"dark"], [h,0],
    ];
    g.lathe([0,0,z], profile, 48);
    for (let i = 0; i < 8; i++) {
      const n = polar(tau*i/8), t = tangent(tau*i/8);
      const center = add([0,0,z+h/2],n,.979*r);
      g.box("steel", center, t,n,Z, r*.048,r*.024,b-a);
      // Keep every detail inside the specified tank diameter, including corners.
      g.box("dark", add(center,Z,.09*h), t,n,Z,r*.13,r*.032,.12*h);
      g.box("light", add(add(center,Z,.115*h),n,r*.017), t,n,Z,r*.084,r*.003,.018*h);
    }
    return profile;
  }

  function engine(g, origin, r, h) {
    // Layered collar and a recessed, flared nozzle with an inner wall.
    const profile = [
      [0,0,"dark"], [0,.69,"steel"], [.045,.77,"dark"], [.11,.77,"paint"],
      [.145,.77,"steel"], [.16,.72,"dark"], [.26,.63,"steel"], [.29,.65,"dark"],
      [.34,.65,"steel"], [.35,.51,"steel"], [.41,.48,"ink"],
      [.41,.36,"bronze"], [.49,.4,"bronze"], [.63,.63,"bronze"], [.81,.84,"bronze"],
      [.945,.965,"dark"], [.945,1,"steel"], [1,1,"steel"], [1,.93,"ink"],
      [.81,.78,"ink"], [.64,.57,"dark"], [.49,.34,"ink"], [.48,.27,"light"],
      [.47,.23,"ink"], [.47,0],
    ];
    const outline = profile.map(([a,b,m]) => [a*h,b*r,m]);
    g.lathe(origin, outline, 48);
    for (let i = 0; i < 16; i++) {
      const n = polar(tau*i/16), t = tangent(tau*i/16);
      const point = (a,b) => add(add(origin,Z,a*h),n,b*r);
      g.box(i%2 ? "dark" : "steel", point(.175,.71), t,n,Z,r*.15,r*.18,h*.19);
      g.rod("steel", point(.48,.39), point(.65,.66), r*.017, 6);
      g.rod("steel", point(.65,.66), point(.95,.97), r*.017, 6);
    }
    return outline;
  }

  function engineLayout(s) {
    const centered = s.engines >= 7;
    const count = s.engines - Number(centered);
    const offset = count === 1 ? 0 : (s.width+s.spacing)/(2*Math.sin(Math.PI/count));
    const phase = count === 2 ? Math.PI/2 : count === 4 ? Math.PI/4 : 0;
    const centers = Array.from({length: count}, (_,i) =>
      polar(phase+i*tau/count).map(x => x*offset));
    if (centered) centers.unshift([0,0,0]);
    return { centers, radius: offset+s.width/2 };
  }

  // A regular frustum between apothems R and r contributes
  // (R+r)*hypot(length,R-r) to area, omitting the common n*tan(pi/n).
  // Trading a straight strip for a taper saves 2*r per unit of length.
  // At the constrained minimum the two tapers have equal marginal costs.
  function shellProfile(length, r, before, after) {
    const start = Math.max(before,r), end = Math.max(after,r);
    const available = length*.8; // A short Gap must still attain its requested diameter.
    function run(R, cost) {
      if (R === r) return 0;
      return (R-r)*cost / Math.sqrt(((R-r)+(2*r-cost))*(R+r+cost));
    }
    let cost = 2*r;
    if (run(start,cost)+run(end,cost) > available) {
      let lo = 0, hi = cost;
      for (let i = 0; i < 44; i++) {
        const mid = (lo+hi)/2;
        if (run(start,mid)+run(end,mid) > available) hi = mid;
        else lo = mid;
      }
      cost = lo;
    }
    const profile = [[0,start]];
    if (start > r) profile.push([run(start,cost),r]);
    if (end > r) profile.push([length-run(end,cost),r]);
    profile.push([length,end]);
    return profile;
  }

  // Follow the exposed silhouette between profile rings, including curved end
  // caps. Select the outermost intersection on a section with an inner wall.
  function outerSurface(profile, z) {
    let radius = 0, slope = 0;
    for (let i = 1; i < profile.length; i++) {
      const [a,ra] = profile[i-1], [b,rb] = profile[i];
      if (a === b || z < Math.min(a,b) || z > Math.max(a,b)) continue;
      const local = ra+(rb-ra)*(z-a)/(b-a);
      if (local > radius) {
        radius = local;
        slope = (rb-ra)/(b-a);
      }
    }
    return { radius, slope };
  }

  const innerScale = .97;
  function layout(design) {
    const sections = design.sections.map(s => {
      const group = s.type === "engine" ? engineLayout(s) : { centers: [[0,0,0]], radius: s.width/2 };
      // The Gap is a diameter control, with no material or clearance inside it.
      const r = s.type === "gap" ? group.radius : (group.radius+design.clearance)/innerScale;
      return { ...group, shellRadius: design.sides && s.covered ? r : 0 };
    });
    sections.forEach((item,i) => {
      if (!item.shellRadius) return;
      const before = sections[i-1]?.shellRadius || 0, after = sections[i+1]?.shellRadius || 0;
      item.profile = shellProfile(design.sections[i].height,item.shellRadius,before,after);
      item.bowRim = !before;
      item.aftRim = !after;
    });
    return sections;
  }

  function shell(g, z, section, sides, gap) {
    const halfWidth = Math.tan(Math.PI/sides);
    const {profile, bowRim, aftRim} = section;
    for (let k = 1; k < profile.length; k++) {
      const [start,r0] = profile[k-1], [end,r1] = profile[k];
      const length = end-start, slope = r1 !== r0;
      const relief = Math.min(r0*.04,r1*.04,length*.08);
      for (let i = 0; i < sides; i++) {
        const angle = tau*i/sides, n = polar(angle), t = tangent(angle);
        // All faces and adjacent runs share the same boundary rings.
        const point = (x,f,scale=1,offset=0) => {
          const radius = (f === 1 ? r1 : r0+(r1-r0)*f)*scale;
          return add(add([0,0,z+start+f*length],n,radius+offset),t,x*radius*halfWidth);
        };
        const a = point(-1,0), b = point(1,0), c = point(1,1), d = point(-1,1);
        const e = point(-1,0,innerScale), f = point(1,0,innerScale);
        const l = point(1,1,innerScale), p = point(-1,1,innerScale);
        g.quad("dark",e,f,l,p);
        if (k === 1 && bowRim) g.quad("steel",e,a,b,f);
        if (k === profile.length-1 && aftRim) g.quad("steel",d,p,l,c);

        function stripe(mat,x0,x1,f0=0,f1=1,lift=0) {
          const at = (x,y) => point(x,y,1,lift*relief);
          g.quad(mat,at(x0,f0),at(x0,f1),at(x1,f1),at(x1,f0));
        }
        stripe("steel",-1,-.96);
        stripe(slope ? "panel" : "hull",-.96,.96);
        stripe("steel",.96,1);
        if (slope) {
          stripe("steel",-.96,.96,.01,.045,.025);
          stripe("steel",-.96,.96,.955,.99,.025);
          stripe("dark",.59,.68,.11,.85,.03);
          stripe("paint",.59,.68,.7,.85,.05);
          continue;
        }
        if (gap) {
          stripe("steel",-.96,.96,.06,.17,.022);
          stripe("steel",-.96,.96,.83,.94,.022);
          continue;
        }
        stripe("paint",-.96,.96,.112,.178,.025);
        stripe("paint",-.96,.96,.196,.211,.025);
        stripe("steel",-.96,.96,.902,.92,.025);
        const panel = (mat,x,y,u,w,depth,h) =>
          g.box(mat,point(x,u,1,relief*y),t,n,Z,r0*halfWidth*w,relief*depth,length*h);
        panel("steel",.46,.04,.68,.64,.11,.265);
        panel("panel",.46,.1,.68,.612,.08,.253);
        panel("dark",-.46,.07,.75,.44,.18,.17);
        for (let j = 0; j < 5; j++) panel("steel",-.46,.18,.69+j*.03,.4,.08,.012);
        panel("light",-.46,.04,.6,.29,.1,.018);
        panel("paint",.636,.16,.779,.15,.05,.024);
      }
    }
  }

  // Each pod has a painted base, a swivel housing and a hollow nozzle.
  function rcs(g,m,origin,normal,t,slope) {
    const r = m.diameter/2, h = m.height;
    const n = unit(add(normal,Z,-slope)), along = cross(t,n);
    const outward = m.direction === "outward";
    const axis = { outward:n, forward:along.map(x => -x), aft:along,
      left:t.map(x => -x), right:t }[m.direction];
    const base = add(origin,n,outward ? h*.15 : r*.66);
    g.box("dark",base,t,n,along,2.38*r,outward ? h*.52 : 1.55*r,2.38*r);
    g.box("panel",add(base,n,outward ? h*.24 : r*.65),t,n,along,2.18*r,outward ? h*.17 : r*.45,2.18*r);
    const pivot = outward ? base : add(add(base,n,.58*r),axis,1.02*r);
    const nozzle = [
      [0,0,"dark"], [0,.78,"steel"], [.3,.78,"paint"], [.4,.82,"dark"],
      [.47,.64,"steel"], [.84,1,"steel"], [.85,.79,"ink"],
      [.48,.42,"light"], [.46,0],
    ].map(([a,b,mat]) => [a*h,b*r,mat]);
    g.lathe(pivot,nozzle,24,axis,outward ? t : n);
  }

  // A decorative attachment. Its local +Y follows the selected face normal.
  function turret(g, m, origin, n, t, seat) {
    const r = m.diameter/2, barrel = m.barrelDiameter/2;
    g.lathe(origin, [[-seat,0,"ink"],[-seat,.7*r,"dark"],[0,.7*r,"steel"],
      [0,r,"steel"],[.12*r,r,"dark"],[.17*r,.87*r,"dark"],[.24*r,.87*r,"hull"],
      [.24*r,.96*r,"hull"],[.61*r,.89*r,"panel"],[.86*r,.61*r,"panel"],[.86*r,0]], 12,n,t);
    const center = add(origin,n,.52*r);
    g.box("steel",add(center,Z,-.73*r),t,n,Z,.8*r,.54*r,.59*r);
    g.box("paint",add(add(center,Z,-.78*r),n,.285*r),t,n,Z,.55*r,.04*r,.16*r);
    const stem = add(center,Z,-1.02*r);
    g.lathe(stem, [[-m.barrelLength,0,"ink"],[-m.barrelLength,barrel,"steel"],
      [0,barrel,"steel"],[0,0]], 20);
  }

  function build(design,{splitEngines}={}) {
    const batches = [], stations = [], frames=new Map();
    const { sections, sides, accent } = design;
    const assembly = layout(design);
    let z = 0;
    sections.forEach((s, index) => {
      stations.push(z);
      const r = s.width/2, h = s.height, g = builder(batches,s,index);
      const item = assembly[index];
      frames.set(s,[...X,0,...Y,0,...Z,0,0,0,z+h/2,1]);
      let profile;
      if (s.type === "tank") profile = tank(g,z,r,h);
      if (s.type === "engine") {
        if (s.engines > 1) {
          const cap = item.radius-r*.22;
          g.lathe([0,0,z], [[0,0,"dark"],[0,cap,"steel"],[.055*h,cap,"paint"],
            [.068*h,cap,"dark"],[.068*h,0]],48);
        }
        item.centers.forEach((center,i)=>{
          // CAD needs separate objects for independently addressable engines.
          const body=i && splitEngines?.has(s.key) ? builder(batches,{
            type:"engine",key:Shipyard.engineKey(s,i),base:s.key,
          },index) : g;
          profile=engine(body,add(center,Z,z),r,h);
        });
      }
      if (item.profile) shell(builder(batches,s,index,true),z,item,sides,s.type === "gap");
      for (const m of s.mounts) {
        const at = h*(m.position/100);
        const angle = tau*m.face/(sides || 12), n = polar(angle), t = tangent(angle);
        const dot = c => n[0]*c[0]+n[1]*c[1];
        // On a bare cluster the mount belongs to the outermost engine on that side.
        const center = item.profile ? [0,0,0] : item.centers.reduce((a,b) => dot(b)>dot(a) ? b : a);
        const { radius: surface, slope } = outerSurface(item.profile ?? profile,at);
        const origin = add(add(center,Z,z+at),n,surface);
        frames.set(m,[...t,0,...n,0,...Z,0,...origin,1]);
        const mount = builder(batches,m,index);
        if (m.type === "rcs") rcs(mount,m,origin,n,t,slope);
        else {
          turret(mount,m,origin,n,t,Math.min(.04*surface,.35*m.diameter/2));
        }
      }
      z += h;
    });
    const low = [Infinity,Infinity,Infinity], high = [-Infinity,-Infinity,-Infinity];
    for (const {vertices} of batches) {
      for (let i = 0; i < vertices.length; i += 6) {
        for (let k = 0; k < 3; k++) {
          low[k] = Math.min(low[k], vertices[i+k]);
          high[k] = Math.max(high[k], vertices[i+k]);
        }
      }
    }
    const center = low.map((x,i) => (x+high[i])/2);
    const [width,height,length] = high.map((x,i) => x-low[i]);
    // Keep pivots in the section or attachment frame as dimensions change.
    const joints=[];
    for (const [part,matrix] of frames) {
      for (let k=0;k<3;k++) matrix[12+k]-=center[k];
      const joint=part.joint ?? (part.type==="turret" ? {pivot:[0,0,0],axis:Y} : null);
      if (!joint) continue;
      const J=Shipyard.joints;
      joints.push({id:part.key,parent:"",pivot:J.add(matrix.slice(12,15),J.direction(matrix,joint.pivot)),
        axis:J.unit(J.direction(matrix,joint.axis)),...J.settings(part.type==="turret" ?
          {...joint,sweep:part.sweep,period:part.period} : joint)});
    }
    let extent = 0;
    for (const batch of batches) {
      const data = new Float32Array(batch.vertices.length);
      for (let i = 0; i < data.length; i += 6) {
        for (let k = 0; k < 3; k++) {
          data[i+k] = batch.vertices[i+k] - center[k];
          data[i+k+3] = batch.vertices[i+k+3];
        }
        extent = Math.max(extent, data[i]**2 + data[i+1]**2 + data[i+2]**2);
      }
      batch.vertices = data;
    }
    const materials = {
      hull: "#d9e2e4", panel: "#a9bac6", steel: "#687f91", dark: "#354858", ink: "#172331",
      light: "#66f3fa", bronze: "#9b6b52", paint: accent,
    };
    return { batches, materials, dimensions: { length, width, height }, radius: Math.sqrt(extent),
      stations: stations.map(s => s-center[2]), center, span: z, assembly,
      joints,frames };
  }
  function solid(kind,size) {
    const batches = [], g = builder(batches,null,0);
    const [w,h,l] = size, r = w/2;
    if (kind === "tank") tank(g,-l/2,r,l);
    else if (kind === "engine") engine(g,[0,0,-l/2],r,l);
    else if (kind === "rcs") rcs(g,{diameter:w,height:l,direction:"outward"},[0,0,-l/2],Z,X,0);
    else if (kind === "turret") turret(g,{diameter:w,barrelDiameter:w*.105,barrelLength:l},[0,0,0],Y,X,.02*w);
    else if (kind === "box") g.box("hull",[0,0,0],X,Y,Z,w,h,l);
    else {
      const cap = kind === "sphere" ? r : kind === "capsule" ? Math.min(r,l/2) : 0;
      const half = kind === "sphere" ? r : l/2;
      const rings = [];
      if (cap) {
        for (let k=0;k<=24;k++) {
          const angle = k*Math.PI/24;
          const axial = k<=12 ? cap-half : half-cap;
          rings.push([axial-cap*Math.cos(angle),k===0 || k===24 ? 0 : r*Math.sin(angle),"hull"]);
          if (k===12 && half>cap) rings.push([half-cap,r,"hull"]);
        }
      } else rings.push([-half,0,"hull"],[-half,r,"hull"],[half,r,"hull"],[half,0]);
      g.lathe([0,0,0],rings);
    }
    return batches;
  }
  Object.assign(Shipyard, { build, cross, layout, solid });
})();
