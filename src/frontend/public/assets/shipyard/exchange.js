// Import boundaries: all positions leave this module in metres. Each object owns
// transformed triangle batches and refers to a reusable source definition.
(() => {
  "use strict";
  const encoder = new TextEncoder(), decoder = new TextDecoder("utf-8",{fatal:true});
  const maxSize = 64*1024*1024;
  const identity = [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1];
  const check = (ok, reason = "模型数据损坏或超出范围。") => { if (!ok) throw new Error(reason); };
  const vector = (v,n=3) => Array.isArray(v) && v.length === n && v.every(Number.isFinite);
  const nameOf = (value,fallback) => typeof value === "string" && value.trim()
    ? value.replace(/[\p{C}\p{Z}]/gu," ").trim().slice(0,100) || fallback : fallback;
  const hex = rgb => "#"+rgb.slice(0,3).map(c =>
    Math.max(0,Math.min(255,Math.round(c*255))).toString(16).padStart(2,"0")).join("");
  const sub = (a,b) => a.map((v,i) => v-b[i]);
  const norm = a => {
    const d = Math.hypot(...a);
    return d ? a.map(x => x/d) : [0,1,0];
  };
  const mul = (a,b) => b.map((_,i) => {
    const r = i%4, c = i-r;
    return a[r]*b[c]+a[r+4]*b[c+1]+a[r+8]*b[c+2]+a[r+12]*b[c+3];
  });
  const point = (m,x,y,z) => [0,1,2].map(i => m[i]*x+m[4+i]*y+m[8+i]*z+m[12+i]);
  function trs(node) {
    if (node.matrix !== undefined) {
      check(vector(node.matrix,16) && node.matrix[3] === 0 && node.matrix[7] === 0 &&
        node.matrix[11] === 0 && node.matrix[15] === 1);
      return node.matrix;
    }
    const {translation:t=[0,0,0],rotation:q=[0,0,0,1],scale:s=[1,1,1]} = node;
    check(vector(t) && vector(q,4) && vector(s) && Math.abs(Math.hypot(...q)-1)<.0001);
    const [x,y,z,w] = q;
    const rot = [1-2*(y*y+z*z),2*(x*y+w*z),2*(x*z-w*y),0,
      2*(x*y-w*z),1-2*(x*x+z*z),2*(y*z+w*x),0,
      2*(x*z+w*y),2*(y*z-w*x),1-2*(x*x+y*y),0,...t,1];
    return rot.map((v,i) => i<12 ? v*s[i>>2] : v);
  }
  function placement({move,rotate,scale}, center=[0,0,0]) {
    const m = trs({translation:move,scale:[scale,scale,scale]});
    let result = m;
    for (const k of [2,1,0]) {
      const angle = rotate[k]*Math.PI/360, q = [0,0,0,Math.cos(angle)];
      q[k] = Math.sin(angle);
      result = mul(result,trs({rotation:q}));
    }
    const c = point(result,...center);
    for (let k=0;k<3;k++) result[12+k] += center[k]+move[k]-c[k];
    return result;
  }
  function normalTransform(m) {
    const [a,b,c] = [0,4,8].map(i => m.slice(i,i+3));
    const u = Shipyard.cross(b,c), v = Shipyard.cross(c,a), w = Shipyard.cross(a,b);
    const det = a.reduce((sum,x,i) => sum+x*u[i],0);
    check(det && Number.isFinite(det),"实例变换含零缩放或无效坐标。");
    return { reflected:det<0, normal:(x,y,z) => norm([0,1,2].map(i => (u[i]*x+v[i]*y+w[i]*z)*Math.sign(det))) };
  }
  function transform(batch,m) {
    const {reflected,normal} = normalTransform(m);
    const src = batch.vertices, vertices = new Float32Array(src.length);
    const uv = batch.uv && (reflected ? new Float32Array(batch.uv.length) : batch.uv);
    const rgba = batch.rgba && (reflected ? new Float32Array(batch.rgba.length) : batch.rgba);
    for (let i=0;i<src.length;i+=6) {
      const k = reflected ? i+[0,6,-6][(i/6)%3] : i;
      vertices.set(point(m,src[k],src[k+1],src[k+2]),i);
      vertices.set(normal(src[k+3],src[k+4],src[k+5]),i+3);
      if (uv && reflected) {
        uv[i/3] = batch.uv[k/3];
        uv[i/3+1] = batch.uv[k/3+1];
      }
      if (rgba && reflected) {
        const from=k/6*4;
        rgba.set(batch.rgba.subarray(from,from+4),i/6*4);
      }
    }
    return {...batch,vertices,uv,rgba};
  }
  function bounds(batches) {
    const low = [Infinity,Infinity,Infinity], high = [-Infinity,-Infinity,-Infinity];
    for (const {vertices:v} of batches) {
      for (let i=0;i<v.length;i+=6) {
        for (let k=0;k<3;k++) {
          low[k] = Math.min(low[k],v[i+k]);
          high[k] = Math.max(high[k],v[i+k]);
        }
      }
    }
    const size = high.map((v,i) => v-low[i]);
    check(size.every(Number.isFinite) && size.some(n => n>0),"几何为空或坐标无效。");
    return {low,high,center:low.map((x,i) => (x+high[i])/2),size};
  }

  // Expand indexed triangles once for the shared software renderer. Readers
  // check source ranges before accessing bytes, including interleaved attributes.
  function triangles(count,index,position,normal,texture,color) {
    check(Number.isInteger(count) && count>0 && count%3===0 && count<=3000000);
    const vertices = new Float32Array(count*6), uv = texture && new Float32Array(count*2);
    const rgba=color && new Float32Array(count*4).fill(1);
    for (let i=0;i<count;i+=3) {
      const ids = [index(i),index(i+1),index(i+2)], p = ids.map(position);
      const n = normal ? null : norm(Shipyard.cross(sub(p[1],p[0]),sub(p[2],p[0])));
      for (let j=0;j<3;j++) {
        vertices.set(p[j],(i+j)*6);
        vertices.set(n || norm(normal(ids[j])),(i+j)*6+3);
        if (uv) uv.set(texture(ids[j]),(i+j)*2);
        if (rgba) rgba.set(color(ids[j]),(i+j)*4);
      }
    }
    check(vertices.every(Number.isFinite) && (!uv || uv.every(Number.isFinite)));
    if (rgba) check(rgba.every(v=>v>=0 && v<=1),"顶点色超出范围。");
    return {vertices,uv,rgba};
  }

  function parseGLB(bytes) {
    const view = new DataView(bytes.buffer,bytes.byteOffset,bytes.byteLength);
    const u32 = i => view.getUint32(i,true);
    check(bytes.length>=28 && u32(0)===0x46546c67 && u32(4)===2 && u32(8)===bytes.length &&
      u32(16)===0x4e4f534a && u32(12)<=8*1024*1024 && u32(12)%4===0,"需要 glTF 2.0 二进制 GLB。");
    const doc = JSON.parse(decoder.decode(bytes.subarray(20,20+u32(12))));
    const offset = 28+u32(12);
    check(offset<=bytes.length && u32(offset-4)===0x004e4942 && u32(offset-8)+offset===bytes.length &&
      doc.asset?.version==="2.0" && doc.buffers?.length===1 && doc.buffers[0].uri===undefined &&
      doc.buffers[0].byteLength<=bytes.length-offset,"GLB 必须内嵌缓冲区。");
    check(!doc.skins?.length && !doc.animations?.length &&
      !(doc.extensionsRequired || []).some(e => !["KHR_materials_unlit","KHR_texture_transform"].includes(e)),
      "请导出静态、未压缩的 GLB，移除骨骼、动画和必需扩展。");
    const at = (array,i) => {
      check(Array.isArray(array) && Number.isInteger(i) && i>=0 && i<array.length);
      return array[i];
    };
    function span(id) {
      const b = at(doc.bufferViews,id), start = b.byteOffset ?? 0;
      check(b.buffer===0 && !b.extensions && Number.isSafeInteger(start) && start>=0 &&
        Number.isSafeInteger(b.byteLength) && b.byteLength>0 && start+b.byteLength<=doc.buffers[0].byteLength);
      return {begin:offset+start,length:b.byteLength,stride:b.byteStride};
    }
    function read(id,type) {
      const a = at(doc.accessors,id), data = span(a.bufferView), skip = a.byteOffset ?? 0;
      const components = {SCALAR:1,VEC3:3,VEC2:2,VEC4:4}[type];
      const format = {5121:["getUint8",1,255],5123:["getUint16",2,65535],5125:["getUint32",4,4294967295],
        5126:["getFloat32",4,1],5120:["getInt8",1,127],5122:["getInt16",2,32767]}[a.componentType];
      check(format && a.type===type && !a.sparse && Number.isInteger(a.count) && a.count>0 && a.count<=3000000);
      const [getter,width,divisor] = format, stride = data.stride ?? components*width;
      check(Number.isSafeInteger(skip) && skip>=0 && Number.isInteger(stride) && stride>=components*width &&
        stride<=252 && skip+(a.count-1)*stride+components*width<=data.length);
      if (type==="SCALAR") check(!a.normalized && [5121,5123,5125].includes(a.componentType));
      return {count:a.count, get(i) {
        check(Number.isInteger(i) && i>=0 && i<a.count,"GLB 索引越界。");
        const base = data.begin+skip+i*stride;
        if (components===1) return view[getter](base,true);
        const v = [];
        for (let k=0;k<components;k++) {
          const x = view[getter](base+width*k,true);
          v.push(a.normalized ? Math.max(-1,x/divisor) : x);
        }
        return v;
      }};
    }

    const images = new Map(), materials = new Map(), definitions = new Map(), instances = [];
    function texture(t) {
      const def = at(doc.textures,t.index), image = at(doc.images,def.source);
      check(image.uri===undefined && ["image/png","image/jpeg"].includes(image.mimeType),"只支持内嵌 PNG/JPEG 贴图。");
      if (!images.has(def.source)) {
        const data = span(image.bufferView);
        const content = bytes.subarray(data.begin,data.begin+data.length);
        const header = new DataView(content.buffer,content.byteOffset,content.length);
        let width=0, height=0;
        if (image.mimeType==="image/png" && header.getUint32(0)===0x89504e47) {
          width=header.getUint32(16); height=header.getUint32(20);
        } else if (image.mimeType==="image/jpeg" && header.getUint16(0)===0xffd8) {
          let index=2;
          while (index+9<content.length && content[index]===255 && index<1048576) {
            const code=content[index+1];
            if ([192,193,194].includes(code)) {
              height=header.getUint16(index+5); width=header.getUint16(index+7); break;
            }
            if (code===218) break;
            index+=code===255 ? 1 : 2+header.getUint16(index+2);
          }
        }
        check(width>0 && height>0 && width<=8192 && height<=8192,"贴图格式或尺寸无效。");
        images.set(def.source,{mimeType:image.mimeType,bytes:content,width,height});
      }
      const sampler = def.sampler===undefined ? {} : at(doc.samplers,def.sampler);
      const tr = t.extensions?.KHR_texture_transform;
      check((tr?.texCoord ?? t.texCoord ?? 0)===0 && (!tr ||
        (vector(tr.offset??[0,0],2) && vector(tr.scale??[1,1],2) && Number.isFinite(tr.rotation??0))),
      "请合并贴图至第一套 UV 坐标。");
      return {image:images.get(def.source),sampler,transform:tr};
    }
    function material(id) {
      if (materials.has(id)) return materials.get(id);
      const mat = id===undefined ? {} : at(doc.materials,id), pbr = mat.pbrMetallicRoughness || {};
      const tint = pbr.baseColorFactor ?? [1,1,1,1];
      check(vector(tint,4) && tint.every(v=>v>=0 && v<=1));
      const color = hex(tint.map(x => x<=.0031308 ? 12.92*x : 1.055*x**(1/2.4)-.055));
      const maps = {};
      for (const key of ["baseColorTexture","metallicRoughnessTexture","emissiveTexture","normalTexture","occlusionTexture"]) {
        const ref = pbr[key] ?? mat[key];
        if (ref) maps[key] = texture(ref);
      }
      const result = {color,tint,maps,name:nameOf(mat.name,"GLB"),metal:pbr.metallicFactor??1,rough:pbr.roughnessFactor??1,
        doubleSided:mat.doubleSided===true,alphaMode:mat.alphaMode??"OPAQUE",alphaCutoff:mat.alphaCutoff??.5,
        emissive:mat.emissiveFactor??[0,0,0],unlit:!!mat.extensions?.KHR_materials_unlit};
      check(Number.isFinite(result.metal) && Number.isFinite(result.rough) && vector(result.emissive)
        && Number.isFinite(result.alphaCutoff) && ["OPAQUE","MASK","BLEND"].includes(result.alphaMode));
      materials.set(id,result);
      return result;
    }
    let vertices = 0;
    function definition(id) {
      const mesh = at(doc.meshes,id);
      if (!definitions.has(id)) {
        check(mesh.primitives?.length && mesh.primitives.length<=4096);
        const batches = mesh.primitives.map(p => {
          check((p.mode??4)===4 && !p.targets && !p.extensions,"只支持未压缩静态三角网格。");
          const pos = read(p.attributes.POSITION,"VEC3");
          const n = p.attributes.NORMAL===undefined ? null : read(p.attributes.NORMAL,"VEC3");
          const uv = p.attributes.TEXCOORD_0===undefined ? null : read(p.attributes.TEXCOORD_0,"VEC2");
          const colors = p.attributes.COLOR_0;
          let rgba;
          if (colors!==undefined) {
            const type=at(doc.accessors,colors).type;
            check(["VEC3","VEC4"].includes(type));
            rgba=read(colors,type).get;
          }
          const idx = p.indices===undefined ? null : read(p.indices,"SCALAR");
          const size = idx?.count ?? pos.count;
          check((vertices+=size)<=3000000,"模型超过 100 万个三角形。");
          const surface = material(p.material);
          check(uv || !Object.keys(surface.maps).length,"贴图缺少 UV。");
          return {...triangles(size,idx?.get || (i=>i),pos.get,n?.get,uv?.get,rgba),surface};
        });
        definitions.set(id,batches);
      } else {
        vertices += definitions.get(id).reduce((sum,b)=>sum+b.vertices.length/6,0);
        check(vertices<=3000000,"展开实例后超过 100 万个三角形。");
      }
      return definitions.get(id);
    }
    const visited = new Set();
    function visit(index,parent,branch,branchKeys) {
      check(!visited.has(index) && visited.size<8192 && branch.length<96,"节点循环、重复或层级过深。");
      visited.add(index);
      const node = at(doc.nodes,index), matrix = mul(parent,trs(node));
      check(!node.extensions?.EXT_mesh_gpu_instancing,"请先展开 GPU 实例。");
      const label = nameOf(node.name,"节点 "+(index+1));
      if (node.mesh!==undefined) {
        const mesh = at(doc.meshes,node.mesh), extras = node.extras || {};
        const name = nameOf(extras.tog_component_name,nameOf(node.name,nameOf(mesh.name,label)));
        instances.push({name,branch,branchKeys,definition:"mesh_"+node.mesh,sourceID:nameOf(extras.tog_component_id,""),
          hint:nameOf(extras.tog_component_type,""),matrix,batches:definition(node.mesh)});
      }
      for (const child of node.children || []) visit(child,matrix,[...branch,label],[...branchKeys,index]);
    }
    for (const root of at(doc.scenes,doc.scene??0).nodes || []) visit(root,identity,[],[]);
    check(images.size<=64 && [...images.values()].reduce((n,img)=>n+img.width*img.height,0)<=33554432,"贴图总像素超限。");
    return instances;
  }

  function readStep(bytes) {
    const local = document.getElementById("step-source");
    if (!local && location.protocol==="file:") throw new Error("STEP 需要离线完整版或启动页中的飞船设计器。");
    return new Promise((resolve,reject) => {
      const url = local ? URL.createObjectURL(new Blob([local.textContent],{type:"text/javascript"})) : "step-worker.js";
      const worker = new Worker(url);
      const finish = (error,result) => {
        worker.terminate();
        clearTimeout(timer);
        if (local) URL.revokeObjectURL(url);
        if (error) reject(new Error(error));
        else resolve(result);
      };
      const timer = setTimeout(()=>finish("STEP 解析超时，请简化装配体。"),90000);
      worker.onmessage = e => finish(e.data.error,e.data);
      worker.onerror = () => finish("STEP 引擎未能完成解析，请检查模型或重新构建启动页。");
      worker.postMessage(bytes);
    });
  }
  function parseStep(result) {
    const instances = [];
    function visit(node,branch,branchKeys,id) {
      check(branch.length<96);
      const path = node.name ? [...branch,nameOf(node.name,"装配")] : branch;
      const ids = node.name ? [...branchKeys,id] : branchKeys;
      for (const id of node.meshes) {
        const mesh = result.meshes[id], {position,normal} = mesh.attributes;
        const attr = a => k => a.array.slice(k*3,k*3+3);
        const index = mesh.index.array;
        const {vertices} = triangles(index.length,k=>index[k],attr(position),normal && attr(normal));
        const name = nameOf(mesh.name,path.at(-1) || "实体 "+(id+1));
        const base = hex(mesh.color || [.68,.74,.8]);
        const batches = [];
        let cursor = 0;
        const push = (end,color) => {
          if (end<=cursor) return;
          batches.push({vertices:vertices.subarray(cursor*18,end*18),surface:{color}});
          cursor=end;
        };
        for (const face of mesh.brep_faces || []) {
          if (!face.color) continue;
          push(face.first,base);
          push(face.last+1,hex(face.color));
        }
        push(index.length/3,base);
        // OCCT has already applied XDE instance locations.
        const leaf=path.at(-1)===name && node.meshes.length===1 && !node.children.length;
        instances.push({name,branch:leaf ? path.slice(0,-1) : path,branchKeys:leaf ? ids.slice(0,-1) : ids,
          batches,matrix:identity});
      }
      node.children.forEach((child,index)=>visit(child,path,ids,id+"/"+index));
    }
    visit(result.root,[],[],"root");
    return instances;
  }

  Object.assign(Shipyard,{exchange:{maxSize,encoder,decoder,identity,check,vector,nameOf,point,mul,placement,transform,
    bounds,triangles,parseGLB,readStep,parseStep}});
})();
