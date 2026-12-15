// Classic scripts also work when index.html is opened directly via file://.
globalThis.Shipyard = (() => {
  "use strict";
  const namespace = "orbit.shipyard";
  const schema = "the_orbit_game.ship-type.v2";
  const colors = ["#ff7738", "#ffbf37", "#2ed6c4", "#559eff", "#e55363", "#a9b5c3"];
  const sides = [0, 3, 4, 5, 6, 8, 12];
  const limit = 32;
  const maxEngines = 9;
  const directions = { outward: "外侧", forward: "舰首", aft: "舰尾", left: "切向 −", right: "切向 +" };
  const labels = { tank: "燃料罐", engine: "发动机", gap: "间隔段", turret: "炮塔", rcs: "RCS 姿控" };
  const presets = {
    tank: { type: "tank", width: 4.8, height: 7, covered: true, mounts: [] },
    engine: { type: "engine", width: 2.1, height: 3.6, engines: 1, spacing: .16, covered: false, mounts: [] },
    gap: { type: "gap", width: 3.2, height: 2.4, covered: true, mounts: [] },
    rcs: { type: "rcs", diameter: .58, height: .72, position: 68, face: 0, direction: "outward" },
    turret: { type: "turret", diameter: 1.8, barrelDiameter: 0.19, barrelLength: 3.6, position: 48, face: 0,
      sweep:55,period:6 },
  };
  // Part identity is independent of its current station or attachment face.
  function duplicate(source) {
    const clone = structuredClone(source);
    for (const item of [clone, ...(clone.mounts || [])]) {
      item.key = item.type+"_"+crypto.randomUUID();
    }
    return clone;
  }
  const part = type => duplicate(presets[type]);

  function initial() {
    const bow = part("tank"), aft = part("tank");
    bow.height = 6;
    bow.mounts.push(part("turret"));
    aft.width = 5.8;
    aft.mounts.push({ ...part("rcs"), face: 5 }, { ...part("rcs"), face: 1 });
    return {
      id: "tern-01", name: "燕鸥 01", hardware: Shipyard.hardware.defaults(),
      design: {
        version: 2, sides: 6, clearance: 0.18, accent: colors[0],
        sections: [bow, { ...part("gap"), width: 3.8, height: 3.5 }, aft,
          { ...part("gap"), width: 4.9, height: 1.8 }, { ...part("engine"), engines: 3 }],
      },
    };
  }

  function require(ok, message) {
    if (!ok) throw new Error(message);
  }
  function checkID(id) {
    require(typeof id === "string" && /^[a-z][a-z0-9_-]{0,62}$/.test(id)
      && !/^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/.test(id),
    "型号须以小写字母开头，仅用小写字母、数字、- 和 _，最多 63 位，避开系统保留名。");
  }
  function checkName(name) {
    require(typeof name === "string" && name.trim() && name.length <= 64
      && !/[\p{Cc}\p{Cs}]/u.test(name), "请填写 1 至 64 个字符的船名。");
  }

  // Account for each rendered engine when enforcing the GLB vertex budget.
  const slots = item => (item.engines ?? 1) + (item.mounts?.length ?? 0);
  const count = design => design.sections.reduce((sum,s) => sum + slots(s), 0);
  function setSides(design, n) {
    const old = design.sides || 12, next = n || 12;
    for (const s of design.sections) {
      for (const m of s.mounts) {
        // Round paired port/starboard positions symmetrically at a half face.
        const face = m.face > old/2 ? m.face-old : m.face;
        m.face = (next + Math.sign(face)*Math.round(Math.abs(face)*next/old))%next;
      }
    }
    design.sides = n;
  }
  function engineKey(section, i) {
    return i === 0 ? section.key : section.key+"_"+(i+1);
  }
  function read(doc) {
    const data = doc?.extensions?.[namespace];
    require(doc?.schema === schema && [1,2].includes(data?.version),
      "普通船型请从「飞船性能 → 读取船型参数」导入，或在装配工作区打开模型。");
    checkID(doc.id);
    checkName(doc.name);
    const valid = value => require(value, "装配参数无效，请检查零件、尺寸和包壳设置。");
    const distance = n => Number.isFinite(n) && n >= 0.01 && n <= 1000;
    const keys = new Set();
    const constraints=doc.extensions[Shipyard.joints.namespace];
    if (constraints!==undefined) valid(constraints?.version===1 && constraints.frame==="body" &&
      constraints.joints && typeof constraints.joints==="object" && !Array.isArray(constraints.joints));
    function readJoint(item,owner) {
      if (item.joint!==undefined) {
        const joint=Shipyard.joints.read(item.joint);
        valid(!joint.parent);
        owner.joint=joint;
      }
      if (constraints && Object.hasOwn(constraints.joints,owner.key)) {
        const limits=Shipyard.joints.fromCatalog(constraints.joints[owner.key]);
        if (!owner.joint && owner.type==="turret" && limits.minDeg===-180 && limits.maxDeg===180 &&
            limits.restDeg===0 && limits.enabled) return owner;
        valid(owner.joint || owner.type==="turret");
        owner.joint={...(owner.joint || {parent:"",pivot:[0,0,0],axis:[0,1,0],sweep:owner.sweep,period:owner.period}),...limits};
      }
      return owner;
    }
    function keyOf(item) {
      valid(typeof item.key === "string" && /^[a-z][a-z0-9_-]{0,62}$/.test(item.key) && !keys.has(item.key));
      keys.add(item.key);
      return item.key;
    }
    valid(sides.includes(data.sides) && colors.includes(data.accent)
      && Number.isFinite(data.clearance) && data.clearance >= 0 && data.clearance <= 100);
    valid(Array.isArray(data.sections) && data.sections.length > 0 && data.sections.length <= limit);
    // Construct fresh records. Ignore file paths and validate hardware independently.
    const sections = data.sections.map(s => {
      valid(["tank", "engine", "gap"].includes(s?.type) && distance(s.width) && distance(s.height)
        && typeof s.covered === "boolean" && Array.isArray(s.mounts) && s.mounts.length <= limit);
      const section = { ...presets[s.type], width: s.width, height: s.height, covered: s.covered, key: keyOf(s) };
      // A v1 Gap keeps its two dimensions and coverage. Its scaffold is retired.
      if (s.type === "gap") valid(!s.mounts.length);
      if (s.type === "engine" && data.version === 2) {
        valid(Number.isInteger(s.engines) && s.engines >= 1 && s.engines <= maxEngines
          && Number.isFinite(s.spacing) && s.spacing >= 0 && s.spacing <= 100);
        section.engines = s.engines;
        section.spacing = s.spacing;
        for (let i = 1; i < section.engines; i++) keyOf({key: engineKey(section,i)});
      }
      section.mounts = s.mounts.map(m => {
        valid(distance(m?.diameter) && Number.isFinite(m.position) && m.position >= 0 && m.position <= 100
          && Number.isInteger(m.face) && m.face >= 0 && m.face < (data.sides || 12));
        if (m.type === "rcs") {
          valid(data.version === 2 && distance(m.height) && typeof m.direction === "string"
            && Object.hasOwn(directions,m.direction));
          return readJoint(m,{ type: "rcs", diameter: m.diameter, height: m.height, position: m.position,
            face: m.face, direction: m.direction, key: keyOf(m) });
        }
        valid(m.type === "turret" && distance(m.barrelDiameter) && distance(m.barrelLength));
        return readJoint(m,{ type: "turret", diameter: m.diameter, barrelDiameter: m.barrelDiameter,
          barrelLength: m.barrelLength, position: m.position, face: m.face, ...Shipyard.joints.settings(m), key: keyOf(m) });
      });
      return s.type==="engine" ? readJoint(s,section) : section;
    });
    const design = { version: 2, sides: data.sides, clearance: data.clearance, accent: data.accent, sections };
    valid(count(design) <= limit && sections.some(s => s.type !== "gap"));
    const hardware=doc.mass===undefined && doc.systems===undefined ?
      Shipyard.hardware.defaults() : Shipyard.hardware.normalize(doc);
    const ship={ id: doc.id, name: doc.name, design, hardware };
    const combat=Shipyard.combat.read(doc,Shipyard.combat.catalog(hardware,designParts(design)));
    if (combat) ship.combat=combat;
    return ship;
  }

  function designParts(design) {
    const parts=new Map();
    design.sections.forEach((s,i) => {
      if (s.type === "gap") return;
      const station = String(i+1).padStart(2,"0");
      for (let k = 0; k < (s.engines ?? 1); k++) {
        const suffix = s.engines > 1 ? " · "+(k+1) : "";
        parts.set(engineKey(s,k),{ name: labels[s.type]+" "+station+suffix,type:s.type });
      }
      s.mounts.forEach((m,j) => {
        parts.set(m.key,{ name: labels[m.type]+" "+station+"."+(j+1),type:m.type });
      });
    });
    return parts;
  }

  function documentFor(ship, mesh) {
    const extensions={ [namespace]: ship.design };
    if (mesh.joints?.length && ship.design.sections.length) {
      const parts=new Map();
      for (const section of ship.design.sections) {
        parts.set(section.key,section);
        for (const m of section.mounts) parts.set(m.key,{joint:{parent:section.key}});
      }
      extensions[Shipyard.joints.namespace]=Shipyard.joints.catalog(mesh.joints,parts);
    }
    return shipDocument(ship,mesh,designParts(ship.design),extensions);
  }
  function shipDocument(ship,mesh,models,extensions) {
    checkID(ship.id);
    checkName(ship.name);
    const components=Object.fromEntries([...models].map(([id,{name}])=>[id,{name}]));
    return Shipyard.combat.write({
      schema, id: ship.id, name: ship.name, tags: ["shipyard"],
      hull: {
        dimensions_m: mesh.dimensions,
        collision: { kind: "sphere.v1", center_m: [0, 0, 0], radius_m: mesh.radius },
      },
      visual: { model_path: "model.glb" },
      ...Shipyard.hardware.normalize(ship.hardware ?? Shipyard.hardware.defaults(),mesh.dimensions),
      components, extensions,
    },ship.combat,models);
  }
  return { colors, sides, limit, labels, part, duplicate, initial, count, slots, directions, setSides,
    maxEngines, read, engineKey, designParts, documentFor, shipDocument, checkID, checkName };
})();
