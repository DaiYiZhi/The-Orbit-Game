(() => {
  "use strict";
  const utf8 = new TextEncoder();
  const rgb = hex => [1, 3, 5].map(i => parseInt(hex.slice(i,i+2), 16));
  const linear = byte => {
    const c = byte/255;
    return c <= .04045 ? c/12.92 : ((c+.055)/1.055)**2.4;
  };

  // One static GLB mesh. Animated parts get dedicated surfaces so a trusted
  // local renderer can move them without relying on imported vertex order.
  function glb(mesh) {
    const groups = new Map(), binary = [], primitives = [];
    const doc = {
      asset: { version: "2.0", generator: "The Orbit Game / Shipyard" },
      scene: 0, scenes: [{ nodes: [0] }], nodes: [{ mesh: 0 }], meshes: [{ primitives }],
      materials: [], accessors: [], bufferViews: [], buffers: [],
    };
    const joints=(mesh.joints || []).map(j=>({...j,surfaces:[]}));
    const moving=new Map(joints.map(j=>[j.id,j]));
    if (moving.size>64) throw new Error("游戏最多支持 64 个旋转接头。");
    const compact=new Set(mesh.batches.map(b=>(moving.get(b.part?.key)?.id||"")+"/"+b.material)).size>64;
    for (let batch of mesh.batches) {
      const joint=moving.get(batch.part?.key);
      if (compact && joint && !batch.surface?.tint && !batch.rgba) {
        // Combine small procedural surfaces per joint if necessary.
        const color=[...rgb(mesh.materials[batch.material]).map(linear),1];
        const rgba=new Float32Array(batch.vertices.length/6*4);
        for (let i=0;i<rgba.length;i+=4) rgba.set(color,i);
        batch={...batch,rgba,material:"joint-color"};
      }
      const key=(joint?.id || "")+"/"+batch.material;
      if (!groups.has(key)) groups.set(key,{name:batch.material,joint,arrays:[]});
      groups.get(key).arrays.push(batch);
    }
    if (groups.size>64) throw new Error("按接头拆分后超过 64 个材质面组，请合并材质或减少活动件。");
    if (joints.length) doc.meshes[0].extras={orbit_revolute_v1:joints};
    let byteOffset = 0, vertexCount = 0;
    const textures = new Map(), images = new Map(), extensions = new Set();
    function append(data,options={}) {
      const index = doc.bufferViews.length;
      doc.bufferViews.push({buffer:0,byteLength:data.byteLength,byteOffset,...options});
      const pad = (4-data.byteLength%4)%4;
      binary.push(data,new Uint8Array(pad));
      byteOffset += data.byteLength+pad;
      if (byteOffset > 64*1024*1024) throw new Error("导出模型超过游戏的 64 MiB 限制。");
      return index;
    }
    function texture(map) {
      if (!textures.has(map)) {
        doc.images ??= [];
        doc.textures ??= [];
        doc.samplers ??= [];
        const {image,sampler} = map;
        if (!images.has(image)) {
          if (doc.images.length>=64) throw new Error("贴图数量超过 64 张。");
          if ([...images.keys(),image].reduce((n,img)=>n+img.width*img.height,0)>33554432) throw new Error("贴图总像素超限。");
          images.set(image,doc.images.length);
          doc.images.push({bufferView:append(image.bytes),mimeType:image.mimeType});
        }
        const {wrapS,wrapT,minFilter,magFilter} = sampler;
        doc.samplers.push({wrapS,wrapT,minFilter,magFilter});
        textures.set(map,doc.textures.length);
        doc.textures.push({source:images.get(image),sampler:doc.samplers.length-1});
      }
      const ref = {index:textures.get(map)};
      if (map.transform) {
        extensions.add("KHR_texture_transform");
        const {scale,offset,rotation} = map.transform;
        ref.extensions = {KHR_texture_transform:{scale,offset,rotation}};
      }
      return ref;
    }
    const indexed = mesh.batches.reduce((n,b)=>n+b.vertices.length/6,0)>1000000;
    for (const {name,joint,arrays} of groups.values()) {
      const material = doc.materials.length;
      const base = name==="joint-color" ? [1,1,1] : rgb(mesh.materials[name]).map(linear);
      doc.materials.push({
        name, pbrMetallicRoughness: { baseColorFactor: [...base, 1],
          metallicFactor: ["steel","bronze"].includes(name) ? .55 : .16, roughnessFactor: .51 },
        ...(name === "light" ? { emissiveFactor: base } : {}),
      });
      const surface = mesh.surfaces?.[name], mat = doc.materials[material];
      if (surface?.tint) {
        Object.assign(mat,{name:surface.name,doubleSided:surface.doubleSided,emissiveFactor:surface.emissive,
          alphaMode:surface.alphaMode,alphaCutoff:surface.alphaCutoff});
        const pbr = mat.pbrMetallicRoughness;
        Object.assign(pbr,{baseColorFactor:surface.tint,roughnessFactor:surface.rough,metallicFactor:surface.metal});
        for (const [key,map] of Object.entries(surface.maps)) {
          (key==="baseColorTexture" || key==="metallicRoughnessTexture" ? pbr : mat)[key] = texture(map);
        }
        if (surface.unlit) {
          extensions.add("KHR_materials_unlit");
          mat.extensions = {KHR_materials_unlit:{}};
        }
      }
      if (joint) joint.surfaces.push(material);
      const min = [Infinity,Infinity,Infinity], max = [-Infinity,-Infinity,-Infinity];
      const withUV = arrays.some(b=>b.uv), withColor=arrays.some(b=>b.rgba);
      const colorOffset=withUV ? 8 : 6, stride=colorOffset+(withColor ? 4 : 0);
      const size = arrays.reduce((n,b)=>n+b.vertices.length/6,0);
      const packed = new Float32Array(size*stride);
      const indices = indexed ? new Uint32Array(size) : null;
      const unique = new Map();
      let count = 0, index = 0;
      for (const {vertices:data,uv,rgba,part} of arrays) {
        mesh.binding?.(part,material,index/3,data.length/18);
        for (let i = 0; i < data.length; i += 6) {
          const dst = count*stride;
          for (let j=0;j<6;j++) packed[dst+j] = data[i+j];
          if (withUV) {
            packed[dst+6] = uv?.[i/3] ?? 0;
            packed[dst+7] = uv?.[i/3+1] ?? 0;
          }
          if (withColor) for (let j=0;j<4;j++) packed[dst+colorOffset+j]=rgba?.[i/6*4+j] ?? 1;
          if (indexed) {
            const signature = packed.subarray(dst,dst+stride).join(",");
            if (unique.has(signature)) {
              indices[index++] = unique.get(signature);
              continue;
            }
            unique.set(signature,count);
            indices[index] = count;
          }
          index++;
          count++;
          if (++vertexCount > 1000000) throw new Error("超过游戏的 100 万顶点限制，请简化网格。");
          for (let k = 0; k < 3; k++) {
            min[k] = Math.min(min[k],data[i+k]);
            max[k] = Math.max(max[k],data[i+k]);
          }
        }
      }
      const bufferView = append(packed.subarray(0,count*stride),{byteStride:stride*4,target:34962});
      const position = doc.accessors.length;
      const attr = { bufferView, componentType: 5126, count, type: "VEC3" };
      doc.accessors.push({ ...attr, min, max }, { ...attr, byteOffset: 12 });
      const primitive = { attributes: { POSITION: position, NORMAL: position+1 }, material };
      if (withUV) {
        primitive.attributes.TEXCOORD_0 = doc.accessors.length;
        doc.accessors.push({...attr,type:"VEC2",byteOffset:24});
      }
      if (withColor) {
        primitive.attributes.COLOR_0=doc.accessors.length;
        doc.accessors.push({...attr,type:"VEC4",byteOffset:colorOffset*4});
      }
      if (indexed) {
        primitive.indices = doc.accessors.length;
        doc.accessors.push({bufferView:append(indices,{target:34963}),type:"SCALAR",componentType:5125,count:size});
      }
      primitives.push(primitive);
    }
    if (extensions.size) doc.extensionsUsed = [...extensions];
    doc.buffers.push({ byteLength: byteOffset });
    const json = utf8.encode(JSON.stringify(doc));
    const padded = (json.length+3) & ~3;
    if (28+padded+byteOffset>64*1024*1024) throw new Error("导出 GLB 超过 64 MiB。");
    const result = new Uint8Array(28+padded+byteOffset);
    const header = new DataView(result.buffer);
    [0x46546c67, 2, result.length, padded, 0x4e4f534a].forEach((v,i) => header.setUint32(i*4,v,true));
    result.set(json,20);
    result.fill(32,20+json.length,20+padded);
    header.setUint32(20+padded,byteOffset,true);
    header.setUint32(24+padded,0x004e4942,true);
    let offset = 28+padded;
    for (const data of binary) {
      result.set(new Uint8Array(data.buffer,data.byteOffset,data.byteLength),offset);
      offset += data.byteLength;
    }
    return result;
  }

  const crcTable = Uint32Array.from({ length: 256 }, (_, i) => {
    for (let bit = 0; bit < 8; bit++) i = (i >>> 1) ^ ((i & 1) ? 0xedb88320 : 0);
    return i;
  });
  function crc32(bytes) {
    let crc = 0xffffffff;
    for (const b of bytes) crc = (crc >>> 8) ^ crcTable[(crc ^ b) & 255];
    return (crc ^ 0xffffffff) >>> 0;
  }
  const u16 = n => [n & 255, (n >>> 8) & 255];
  const u32 = n => [...u16(n), ...u16(n >>> 16)];

  // ZIP STORE, fixed DOS date 1980-01-01. The two files can be extracted together
  // into the personal ships directory even without the File System Access API.
  function pack(id, files) {
    Shipyard.checkID(id);
    const parts = [], directory = [];
    let offset = 0;
    for (const [file, bytes] of Object.entries(files)) {
      const path = utf8.encode(id + "/" + file);
      const entry = [...u16(20), ...u16(2048), ...u16(0), ...u16(0), ...u16(33),
        ...u32(crc32(bytes)), ...u32(bytes.length), ...u32(bytes.length), ...u16(path.length), ...u16(0)];
      const header = Uint8Array.of(...u32(0x04034b50), ...entry, ...path);
      parts.push(header,bytes);
      directory.push(...u32(0x02014b50), ...u16(20), ...entry, ...u16(0), ...u16(0),
        ...u16(0), ...u32(0), ...u32(offset), ...path);
      offset += header.length + bytes.length;
    }
    const count = Object.keys(files).length;
    const end = Uint8Array.of(...u32(0x06054b50), ...u32(0), ...u16(count), ...u16(count),
      ...u32(directory.length), ...u32(offset), ...u16(0));
    return new Blob([...parts,Uint8Array.from(directory),end], { type: "application/zip" });
  }
  function filesFor(ship, mesh) {
    const doc = Shipyard.documentFor(ship,mesh);
    return { "ship.json": utf8.encode(JSON.stringify(doc,null,2)+"\n"), "model.glb": glb(mesh) };
  }
  Object.assign(Shipyard, { rgb, glb, filesFor, pack, crc32 });
})();
