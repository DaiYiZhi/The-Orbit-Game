(() => {
  "use strict";
  const {maxSize,encoder,decoder,identity,check,vector,nameOf,mul,placement,transform,bounds,triangles,
    parseGLB,parseStep} = Shipyard.exchange;
  const types = { unknown:"未分类", hull:"外壳", structure:"结构", tank:"燃料罐", engine:"主发动机", rcs:"姿控",
    radiator:"散热器", cargo:"货舱", power:"电源", electronics:"电子设备", other:"其他",turret:"炮塔" };
  const roles = {visual:"可见外观",structure:"结构",volume:"逻辑容积",envelope:"占用空间",
    origin:"局部原点",mount:"安装点",decor:"装饰",ignore:"忽略"};
  const solids = {box:"长方体",cylinder:"圆柱",capsule:"胶囊",sphere:"球体",tank:"燃料罐",engine:"发动机",rcs:"RCS",turret:"炮塔"};
  const palette = ["#939fae","#e1ebf4","#c88f6d","#559cff","#ff8953","#55e2ad","#b392f4","#f7bf57","#e8e583","#56cadd","#ee89ac","#dd93ff"];
  const colorOf = type => palette[Object.keys(types).indexOf(type)] || palette[0];
  const visible = item => ["visual","structure","decor"].includes(item.role);
  const token = () => "p_"+crypto.randomUUID();
  const pose = () => ({move:[0,0,0],rotate:[0,0,0],scale:1});
  const validPose = p => vector(p.move) && vector(p.rotate) && p.move.every(v=>Math.abs(v)<=1e7)
    && p.rotate.every(v=>Math.abs(v)<=3600) && Number.isFinite(p.scale) && p.scale>=.000001 && p.scale<=100000;
  const schema = "the_orbit_game.ship-design.v1";
  const newProject = () => ({schema,id:"custom-01",name:"自定义船型",hardware:Shipyard.hardware.defaults(),sources:[],items:[],unmatched:[]});
  const includes = (obj,key) => typeof key==="string" && Object.hasOwn(obj,key);
  const validKey = id => typeof id==="string" && /^[a-z][a-z0-9_-]{0,62}$/.test(id);
  const logical=item=>item.role!=="ignore" && item.role!=="decor";
  function models(items) {
    const entries=new Map();
    for (const item of items) {
      const key=item.group || item.key;
      if (logical(item) && !entries.has(key)) entries.set(key,{name:item.name,type:item.type});
    }
    return entries;
  }

  function identify(source) {
    if (source.hint==="turret" || source.name.startsWith("[TURRET]") || source.name.startsWith("[炮塔]"))
      return {type:"turret",role:"visual"};
    const value = [source.hint,source.name,...source.branch.slice().reverse()].join(" ").toLowerCase();
    const type = [["rcs",/\brcs\b|姿控|rcs[_-]/],["tank",/tank|储罐|燃料罐|油箱/],["engine",/engine|发动机|主机/],
      ["radiator",/radiator|散热/],["cargo",/cargo|货舱/],["hull",/hull|外壳|船壳/],["power",/solar|power|电源/],
      ["electronics",/electronic|computer|电子/],["structure",/frame|structure|结构/]].find(([,re])=>re.test(value))?.[0] || "unknown";
    const role = Object.keys(roles).find(key=>value.includes("tog_"+key) || value.includes("["+key+"]")) || "visual";
    return {type,role};
  }

  // Matching is conservative. Never use array position or a material name as identity.
  function fingerprint(batches,center) {
    let hash=2166136261, count=0;
    for (const {vertices:v} of batches) {
      for (let i=0;i<v.length;i+=6) {
        for (let k=0;k<3;k++) {
          hash = Math.imul(hash ^ Math.round((v[i+k]-center[k])*1e6),16777619);
        }
        count++;
      }
    }
    return count+"_"+(hash>>>0).toString(16);
  }

  // Join by position across material and UV seams. The original file and its
  // exact vertex data remain available for non-destructive reimport.
  function islands(instance) {
    const count = instance.batches.reduce((n,b)=>n+b.vertices.length/18,0);
    check(count<=200000,"连通拆分限每个对象 20 万面，请使用对象模式或简化模型。");
    const parent = Int32Array.from({length:count},(_,i)=>i), seen=new Map();
    function root(i) {
      while (parent[i]!==i) { parent[i]=parent[parent[i]]; i=parent[i]; }
      return i;
    }
    let face=0;
    for (const {vertices:v} of instance.batches) {
      for (let i=0;i<v.length;i+=18,face++) {
        for (let j=i;j<i+18;j+=6) {
          const key = v[j]+","+v[j+1]+","+v[j+2];
          if (seen.has(key)) parent[root(face)]=root(seen.get(key));
          else seen.set(key,face);
        }
      }
    }
    const groups = new Map();
    face=0;
    for (const batch of instance.batches) {
      for (let i=0;i<batch.vertices.length;i+=18,face++) {
        const key=root(face);
        if (!groups.has(key)) groups.set(key,new Map());
        check(groups.size<=4096,"独立网格区域太多。");
        const group=groups.get(key);
        if (!group.has(batch)) group.set(batch,[]);
        group.get(batch).push(i);
      }
    }
    if (groups.size===1) return [instance];
    return [...groups.values()].map((group,i)=>({
      ...instance,name:instance.name+" · "+(i+1),sourceID:"",definition:null,
      batches:[...group].map(([batch,faces])=>{
        const vertices=new Float32Array(faces.length*18), uv=batch.uv && new Float32Array(faces.length*6);
        const rgba=batch.rgba && new Float32Array(faces.length*12);
        faces.forEach((k,j)=>{
          vertices.set(batch.vertices.subarray(k,k+18),j*18);
          if (uv) uv.set(batch.uv.subarray(k/3,k/3+6),j*6);
          if (rgba) rgba.set(batch.rgba.subarray(k/18*12,k/18*12+12),j*12);
        });
        return {...batch,vertices,uv,rgba};
      }),
    }));
  }

  // CAD host exporters use metre-space, per-occurrence triangle sets.
  function hostCAD(bytes) {
    const doc=JSON.parse(decoder.decode(bytes));
    check(doc.schema==="the_orbit_game.cad.v1" && doc.units==="m" && Array.isArray(doc.objects)
      && doc.objects.length<=4096,"CAD 导出文件格式无效。");
    let total=0;
    return doc.objects.map(obj=>{
      const {positions:p,indices:idx} = obj;
      check(Array.isArray(p) && p.length%3===0 && p.every(Number.isFinite));
      const count = idx?.length ?? p.length/3;
      check((total+=count)<=3000000 && (!idx || Array.isArray(idx)));
      const batch = triangles(count,i=>idx ? idx[i] : i,i=>{
        check(Number.isInteger(i) && i>=0 && i*3<p.length);
        return p.slice(i*3,i*3+3);
      });
      check(Array.isArray(obj.branch) && obj.branch.length<96);
      const matrix=obj.matrix??identity;
      check(vector(matrix,16));
      return {name:nameOf(obj.name,"实体"),branch:obj.branch.map(n=>nameOf(n,"装配")),
        sourceID:nameOf(obj.id,""),definition:nameOf(obj.definition,""),hint:nameOf(obj.type,""),matrix,
        batches:[{...batch,surface:{color:/^#[a-f0-9]{6}$/i.test(obj.color) ? obj.color : "#aabcca"}}]};
    });
  }

  async function textures(objects) {
    let budget=4000000;
    for (const o of objects) for (const batch of o.batches) {
      const map=batch.surface.maps?.baseColorTexture;
      if (!map || map.preview) continue;
      const img=map.image;
      if (!img.preview) {
        const bitmap=await createImageBitmap(new Blob([img.bytes],{type:img.mimeType}));
        check(bitmap.width===img.width && bitmap.height===img.height,"贴图解码尺寸不一致。");
        const canvas=document.createElement("canvas"), ctx=canvas.getContext("2d");
        const scale=Math.min(1,1024/Math.max(img.width,img.height),Math.sqrt(Math.max(budget,16384)/(img.width*img.height)));
        const w=canvas.width=Math.max(1,Math.round(scale*img.width)), h=canvas.height=Math.max(1,Math.round(scale*img.height));
        budget-=w*h;
        ctx.drawImage(bitmap,0,0,w,h);
        bitmap.close();
        img.preview={data:ctx.getImageData(0,0,w,h).data,w,h};
      }
      const {scale=[1,1],offset=[0,0],rotation=0}=map.transform || {};
      const cos=Math.cos(rotation), sin=Math.sin(rotation);
      map.preview={...img.preview,wrap:map.sampler,offset,
        ux:scale[0]*cos,uy:-scale[1]*sin,vx:scale[0]*sin,vy:scale[1]*cos};
    }
  }

  function generated(ship) {
    // Preserve the original cluster, selection and joint when no engine has
    // its own health. Only independently configured clusters need extra slots.
    const splitEngines=new Set();
    for (const s of ship.design.sections) {
      if (s.type!=="engine" || !ship.combat) continue;
      for (let i=0;i<s.engines;i++)
        if (ship.combat.parts["part."+Shipyard.engineKey(s,i)]) splitEngines.add(s.key);
    }
    const mesh=Shipyard.build(ship.design,{splitEngines});
    const parts=Shipyard.designParts(ship.design);
    const groups=new Map();
    for (const batch of mesh.batches) {
      const part=batch.part;
      if (!groups.has(part)) groups.set(part,[]);
      groups.get(part).push({vertices:batch.vertices,surface:{color:mesh.materials[batch.material]}});
    }
    return [...groups].map(([item,batches])=>{
      const joint=mesh.joints.find(j=>j.id===item.key);
      const matrix=mesh.frames.get(item);
      if (joint && item.joint?.guides) joint.guides=item.joint.guides.map(line=>line.map(p=>Shipyard.exchange.point(matrix,...p)));
      const name=item.engines>1 && !splitEngines.has(item.key) ? "发动机组" : parts.get(item.key)?.name;
      return {name:name ?? Shipyard.labels[item.type],branch:[ship.name],
        sourceID:item.key,matrix:identity,batches,hint:item.type,joint,base:item.base};
    });
  }

  async function decode(filename,bytes,split="object") {
    check(bytes.byteLength>0 && bytes.byteLength<=maxSize,"单个模型上限为 64 MiB。");
    const ext=filename.split(".").at(-1).toLowerCase();
    let objects,ship;
    if (ext==="glb") objects=parseGLB(bytes);
    else if (["step","stp"].includes(ext)) {
      check(decoder.decode(bytes.slice(0,16)).trimStart().startsWith("ISO-10303-21"),"需要 STEP Part 21 文件。");
      objects=parseStep(await Shipyard.exchange.readStep(bytes));
    } else if (ext==="togcad") objects=hostCAD(bytes);
    else if (ext==="json") {
      ship=Shipyard.read(JSON.parse(decoder.decode(bytes)));
      objects=generated(ship);
      if (ship.combat) split="object";
    }
    else throw new Error("请选择 STEP、STP、GLB、TOGCAD 或设计器船型 JSON。");
    if (split==="island") objects=objects.flatMap(islands);
    if (split==="material") objects=objects.flatMap(o=>o.batches.length===1 ? [o] :
      o.batches.map((b,i)=>({...o,batches:[b],definition:null,sourceID:"",name:o.name+" · "+(b.surface.name||"面组")+" "+(i+1)})));
    check(objects.length && objects.length<=4096,"模型必须包含 1 至 4096 个可读取的对象。");
    let count=0;
    for (const o of objects) {
      o.name=nameOf(o.name,"实体");
      const {center}=bounds(o.batches);
      o.fingerprint=fingerprint(o.batches,center);
      o.definition ||= "shape_"+o.fingerprint;
      o.center=Shipyard.exchange.point(o.matrix,...center);
      o.placementKey=o.fingerprint+"@"+o.center.map(v=>v.toPrecision(9)).join("/");
      o.path=JSON.stringify([...o.branch,o.name]);
      count+=o.batches.reduce((n,b)=>n+b.vertices.length/6,0);
    }
    check(count<=3000000,"展开后超过 100 万个三角形。");
    if (ext==="glb") await textures(objects);
    return {bytes,objects,count,hardware:ship?.hardware,combat:ship?.combat};
  }

  function makeItems(source,data) {
    const items=data.objects.map((o,slot)=>({key:token(),source:source.key,slot,name:o.name,group:"",
      ...identify(o),...pose(),...(o.joint ? {joint:Shipyard.joints.read(o.joint)} : {})}));
    if (data.hardware) {
      const lookup=new Map(items.map(p=>[data.objects[p.slot].sourceID,p]));
      for (const p of items) {
        const obj=data.objects[p.slot], base=lookup.get(obj.base);
        if (obj.hint==="gap") p.role="decor";
        if (base?.joint) p.joint={parent:base.key,axis:[0,1,0],pivot:[0,0,0],sweep:0,period:6,enabled:false};
      }
    }
    return items;
  }
  function importPerformance(project,data,items) {
    if (!data.hardware) return;
    // Retain the drawing's part IDs on first import. Appending the same
    // drawing again allocates distinct IDs for the additional instances.
    const used=new Set([...project.items,...project.unmatched].flatMap(p=>[p.key,p.group]));
    for (const s of project.sources) used.add(s.key);
    const refs=new Map();
    for (const p of items) {
      const key=data.objects[p.slot].sourceID;
      if (validKey(key) && !used.has(key) && key!==p.source) {
        refs.set(p.key,key);
        p.key=key;
        used.add(key);
      }
    }
    for (const p of items) if (p.joint && refs.has(p.joint.parent)) p.joint.parent=refs.get(p.joint.parent);
    const first=!project.items.length && !project.combat &&
      JSON.stringify(project.hardware)===JSON.stringify(Shipyard.hardware.defaults());
    if (first) project.hardware=structuredClone(data.hardware);
    const src=data.combat;
    if (!src) return;
    const profile=project.combat ?? {...Shipyard.combat.defaults(),half_distance_m:src.half_distance_m};
    if (src.legacyStrength!==undefined && !project.combat) profile.legacyStrength=src.legacyStrength;
    if (profile.legacyStrength!==undefined && Object.keys(src.turrets).length)
      throw new Error("请先在「血量与激光」中将旧整船激光转为炮塔配置。");
    if (!project.combat) {
      const ids=Shipyard.combat.catalog(project.hardware,new Map());
      for (const [id,stats] of Object.entries(src.parts))
        if (ids.has(id)) profile.parts[id]=structuredClone(stats);
    }
    for (const p of items) Shipyard.combat.copyPart(profile,data.objects[p.slot].sourceID,p.key,src);
    check(Object.keys(profile.parts).length,"新装配缺少原设计的系统或油箱，请先设置船体血量。");
    project.combat=profile;
  }
  function reconcile(project,source,previous,data) {
    // In an identical document even a duplicate or an intentionally removed
    // instance must retain the user's edits. Object order alone is unsafe otherwise.
    if (previous.bytes.length===data.bytes.length && previous.bytes.every((v,i)=>v===data.bytes[i])) {
      const retained=project.items.filter(p=>p.source===source.key).map(p=>structuredClone(p));
      return {items:retained,pending:[],summary:"匹配 "+retained.length+" · 源文件未变化"};
    }
    const items=makeItems(source,data);
    const old=project.items.filter(p=>p.source===source.key);
    const pending=new Set(old), free=new Set(items);
    let changed=0;
    for (const field of ["sourceID","path","placementKey","fingerprint"]) {
      function unique(list,model) {
        const map=new Map();
        for (const p of list) {
          const key=model.objects[p.slot][field];
          if (key) map.set(key,map.has(key) ? null : p);
        }
        return map;
      }
      const a=unique(pending,previous), b=unique(free,data);
      for (const [key,item] of a) {
        const dest=b.get(key);
        if (!item || !dest) continue;
        const orig=previous.objects[item.slot], next=data.objects[dest.slot];
        if (field!=="sourceID" && orig.sourceID && next.sourceID && orig.sourceID!==next.sourceID) continue;
        if (field==="path" && orig.fingerprint!==next.fingerprint && /^(节点|实体) \d+$/.test(orig.name)) continue;
        if (orig.fingerprint!==next.fingerprint) changed++;
        Object.assign(dest,item,{slot:dest.slot});
        pending.delete(item); free.delete(dest);
      }
    }
    return {items,pending:[...pending],summary:"匹配 "+(old.length-pending.size)+" · 几何变化 "+changed+" · 新增 "+free.size+" · 待关联 "+pending.size};
  }

  function solidObject(item) {
    check(includes(solids,item.solid) && vector(item.size) && item.size.every(v=>v>=.0001 && v<=100000));
    const colors={hull:"#c4d0db",panel:"#a9bac6",steel:"#708697",ink:"#1b2632",dark:"#34495b",paint:"#ff965a",light:"#75f3fb",bronze:"#996252"};
    return {matrix:identity,center:[0,0,0],name:solids[item.solid],branch:[],definition:item.solid,
      batches:Shipyard.solid(item.solid,item.size).map(b=>({vertices:b.vertices,surface:{color:colors[b.material]}}))};
  }
  const sourceOf=(project,item)=>project.sources.find(a=>a.key===item.source);
  // Apply one world-space rotation to the assembly roots. Imported instances
  // already inherit their source transform, so their local poses stay intact.
  function rotateAll(project,scene,axis,degrees) {
    const rows=[...scene.rows.values()];
    const center=[0,1,2].map(k=>(Math.min(...rows.map(r=>r.bounds.low[k]))+
      Math.max(...rows.map(r=>r.bounds.high[k])))/2);
    const turn=pose();
    turn.rotate[axis]=degrees;
    const rotation=placement(turn,center);
    for (const root of [...project.sources,...project.items.filter(p=>p.solid)]) {
      const m=mul(rotation,placement(root));
      // Recover the editor's Rz * Ry * Rx angles, including a vertical Y turn.
      const horizontal=Math.hypot(m[0],m[1]);
      const angles=horizontal>1e-10*root.scale
        ? [Math.atan2(m[6],m[10]),Math.atan2(-m[2],horizontal),Math.atan2(m[1],m[0])]
        : [0,Math.sign(-m[2])*Math.PI/2,Math.atan2(-m[4],m[5])];
      root.rotate=angles.map(a=>Math.round(a*180/Math.PI*1e10)/1e10);
      root.move=m.slice(12,15);
      check(validPose(root),"整体旋转后的坐标超出范围。");
    }
  }

  function objectOf(project,item) {
    if (item.solid) return solidObject(item);
    const source=sourceOf(project,item);
    const object=source?.data.objects[item.slot];
    check(object,"找不到源模型对象。");
    return object;
  }
  function geometry(project,item) {
    const source=sourceOf(project,item), obj=objectOf(project,item);
    const matrix=mul(source ? placement(source) : identity,mul(placement(item,obj.center),obj.matrix));
    const batches=obj.batches.map(b=>({...transform(b,matrix),part:item,index:0}));
    return {obj,batches,matrix,bounds:bounds(batches)};
  }
  function compose(project) {
    check(project.items.length<=4096 && project.sources.length<=64,"装配体最多 64 份源文件、4096 个实例。");
    check(project.sources.reduce((n,s)=>n+s.data.bytes.length,0)<=128*1024*1024,"源文件总量上限为 128 MiB。");
    const rows=new Map(), materials={}, surfaces={}, groups=new Map();
    let count=0;
    for (const item of project.items) {
      if (item.solid) continue;
      count+=objectOf(project,item).batches.reduce((sum,b)=>sum+b.vertices.length/6,0);
      check(count<=3000000,"装配超过 100 万个三角形，请简化零件。");
    }
    count=0;
    for (const item of project.items) {
      const row=geometry(project,item);
      for (const b of row.batches) {
        count+=b.vertices.length/6;
        check(count<=3000000,"装配超过 100 万个三角形，请简化零件。");
        const key=b.surface.tint ? b.surface : b.surface.color;
        if (!groups.has(key)) groups.set(key,"surface_"+groups.size);
        b.material=groups.get(key);
        materials[b.material]=b.surface.color;
        surfaces[b.material]=b.surface;
      }
      rows.set(item,row);
    }
    return {rows,materials,surfaces,count,joints:Shipyard.joints.hierarchy(project.items,rows)};
  }

  function renderModel(scene,items,options={}) {
    const batches=[], materials={...scene.materials};
    for (const item of items) {
      const row=scene.rows.get(item);
      const colored=options.color || !visible(item);
      materials[item.type]=colorOf(item.type);
      for (const b of row.batches) batches.push({...b,material:colored ? item.type : b.material,
        rgba:colored ? null : b.rgba,
        texture:colored ? null : b.surface.maps?.baseColorTexture?.preview,ghost:options.ghost && options.ghost!==item});
    }
    if (!batches.length) return {batches:[],materials,dimensions:{width:1,height:1,length:1},center:[0,0,0],span:1,stations:[0]};
    const {center,size}=bounds(batches);
    const [width,height,length]=size;
    let radius=0;
    for (const b of batches) {
      const v=b.vertices.slice();
      for (let i=0;i<v.length;i+=6) {
        for (let k=0;k<3;k++) v[i+k]-=center[k];
        radius=Math.max(radius,v[i]**2+v[i+1]**2+v[i+2]**2);
      }
      b.vertices=v;
      if (options.explode) b.displacement=scene.rows.get(b.part).bounds.center.map((c,i)=>(c-center[i])*.42);
    }
    return {batches,materials,surfaces:scene.surfaces,dimensions:{width,height,length},
      center,radius:Math.sqrt(radius),span:length,stations:[0],joints:Shipyard.joints.offset(scene.joints,center)};
  }

  function gameFiles(project,scene) {
    const visual=project.items.filter(visible);
    check(visual.length,"至少保留一个可见对象。");
    const mesh=renderModel(scene,visual);
    check(Object.values(mesh.dimensions).every(n=>n>0),"模型外廓有零尺寸，请检查三维模型。");
    const parts=Object.create(null), ranges=new Map();
    const map={version:1,units:"m",parts};
    if (mesh.joints.length) map.joints=mesh.joints;
    const doc=Shipyard.shipDocument(project,mesh,models(project.items),{"orbit.component_map":map});
    if (mesh.joints.length) doc.extensions[Shipyard.joints.namespace]=Shipyard.joints.catalog(
      mesh.joints,new Map(project.items.map(p=>[p.key,p])));
    for (const item of project.items) {
      if (!logical(item)) continue;
      const id=item.group || item.key;
      const row=scene.rows.get(item);
      const part=parts[id] ??= {type:item.type,instances:[]};
      const instance={id:item.key,role:item.role,definition:(item.source ? item.source+"/" : "")+row.obj.definition,
        shape:item.solid || "mesh",center_m:subCenter(row.bounds.center,mesh.center),
        dimensions_m:row.bounds.size,transform:row.matrix.slice(),triangles:[]};
      if (item.solid) instance.local_size_m=item.size;
      for (let k=0;k<3;k++) instance.transform[12+k]-=mesh.center[k];
      part.instances.push(instance);
      ranges.set(item,instance.triangles);
    }
    mesh.binding=(item,primitive,start,count)=>ranges.get(item)?.push([primitive,start,count]);
    const glb=Shipyard.glb(mesh), json=encoder.encode(JSON.stringify(doc)+"\n");
    check(json.length<=1048576,"船型 JSON 超过 1 MiB，请减少对象或面组。");
    return {"ship.json":json,"model.glb":glb};
  }
  function subCenter(a,b) { return a.map((v,k)=>v-b[k]); }

  Object.assign(Shipyard,{assembly:{types,roles,solids,visible,colorOf,token,pose,validPose,schema,newProject,
    validKey,includes,decode,makeItems,models,importPerformance,reconcile,sourceOf,objectOf,rotateAll,compose,renderModel,gameFiles}});
})();
