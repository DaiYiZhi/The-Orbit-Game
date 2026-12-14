(() => {
  "use strict";
  const utf8 = new TextEncoder();
  const rgb = hex => [1, 3, 5].map(i => parseInt(hex.slice(i,i+2), 16));
  const linear = byte => {
    const c = byte/255;
    return c <= .04045 ? c/12.92 : ((c+.055)/1.055)**2.4;
  };

  // One static mesh, one interleaved position/normal stream per material.
  // Batching across sections keeps the number of surfaces independent of part count.
  function glb(mesh) {
    const groups = new Map(), binary = [], primitives = [];
    const doc = {
      asset: { version: "2.0", generator: "The Orbit Game / Shipyard" },
      scene: 0, scenes: [{ nodes: [0] }], nodes: [{ mesh: 0 }], meshes: [{ primitives }],
      materials: [], accessors: [], bufferViews: [], buffers: [],
    };
    for (const {material, vertices} of mesh.batches) {
      if (!groups.has(material)) groups.set(material, []);
      groups.get(material).push(vertices);
    }
    let byteOffset = 0;
    for (const [name, arrays] of groups) {
      const material = doc.materials.length;
      const base = rgb(mesh.materials[name]).map(linear);
      doc.materials.push({
        name, pbrMetallicRoughness: { baseColorFactor: [...base, 1],
          metallicFactor: ["steel","bronze"].includes(name) ? .55 : .16, roughnessFactor: .51 },
        ...(name === "light" ? { emissiveFactor: base } : {}),
      });
      const min = [Infinity,Infinity,Infinity], max = [-Infinity,-Infinity,-Infinity];
      let byteLength = 0;
      for (const data of arrays) {
        for (let i = 0; i < data.length; i += 6) {
          for (let k = 0; k < 3; k++) {
            min[k] = Math.min(min[k],data[i+k]);
            max[k] = Math.max(max[k],data[i+k]);
          }
        }
        binary.push(data);
        byteLength += data.byteLength;
      }
      const bufferView = doc.bufferViews.length;
      doc.bufferViews.push({ buffer: 0, byteLength, byteOffset, byteStride: 24, target: 34962 });
      byteOffset += byteLength;
      const position = doc.accessors.length;
      const attr = { bufferView, componentType: 5126, count: byteLength/24, type: "VEC3" };
      doc.accessors.push({ ...attr, min, max }, { ...attr, byteOffset: 12 });
      primitives.push({ attributes: { POSITION: position, NORMAL: position+1 }, material });
    }
    doc.buffers.push({ byteLength: byteOffset });
    const json = utf8.encode(JSON.stringify(doc));
    const padded = (json.length+3) & ~3;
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
  Object.assign(Shipyard, { rgb, glb, filesFor, pack });
})();
