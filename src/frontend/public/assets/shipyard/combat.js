// Authoring data is separate from mass and propulsion. Only the v2 projection
// goes into combat. The editor extension retains the individual turret settings.
(() => {
  "use strict";
  const namespace="orbit.turret_lasers";
  const record=v=>v!==null && typeof v==="object" && !Array.isArray(v);
  const fields=(v,keys)=>record(v) && Object.keys(v).every(key=>keys.includes(key));
  const positive=v=>Number.isFinite(v) && v>0;
  const nonnegative=v=>Number.isFinite(v) && v>=0;
  const defaults=()=>({parts:{},turrets:{},half_distance_m:1000});
  function check(ok,text) {
    if (!ok) throw new Error(text);
  }

  // Model keys refer to components. Tank shapes and physical fuel stores may
  // have the same key but they occupy different entries in the game's catalog.
  function catalog(hardware,models,ports={}) {
    const ids=new Map([["hull",{name:"船体",type:"hull"}]]);
    for (const [id,s] of Object.entries(hardware.systems))
      ids.set("system."+id,{name:s.kind==="main_engine.v1" ? "等效主机" : "姿态控制",type:"system"});
    for (const id of Object.keys(hardware.mass.tanks)) ids.set("tank."+id,{name:"油箱 "+id,type:"fuel"});
    for (const id of Object.keys(ports)) ids.set("port."+id,{name:"对接口 "+id,type:"port"});
    for (const [key,part] of models) ids.set("part."+key,part);
    return ids;
  }
  function modelsOf(doc) {
    const types=new Map();
    const design=doc.extensions?.["orbit.shipyard"];
    for (const s of design?.sections ?? []) {
      types.set(s.key,s.type);
      for (const m of s.mounts ?? []) types.set(m.key,m.type);
    }
    const cad=doc.extensions?.["orbit.component_map"]?.parts;
    const bindings=doc.extensions?.[namespace]?.turrets ?? {};
    return new Map(Object.entries(doc.components ?? {}).map(([key,part])=>[key,{
      name:part.name,type:cad?.[key]?.type ?? types.get(key) ??
        (Object.hasOwn(bindings,"part."+key) ? "turret" : "other"),
    }]));
  }

  function compile(profile,ids) {
    check(fields(profile,["parts","turrets","half_distance_m","legacyStrength"]) &&
      record(profile.parts) && record(profile.turrets),"部件性能数据无效。");
    check(Object.keys(profile.parts).length,"请至少为一个部件启用血量，或关闭「启用血量与激光」。");
    for (const [id,p] of Object.entries(profile.parts)) {
      const part=ids.get(id);
      check(part,"找不到血量对应的部件 "+id+"，请检查「血量与激光」。");
      check(fields(p,["max_hp","threshold"]) && positive(p.max_hp) && nonnegative(p.threshold),
        part.name+" 的血量上限须大于 0，损伤阈值须大于或等于 0。");
    }
    check(positive(profile.half_distance_m),"激光半衰距离须为有限正数。");
    const legacy=Object.hasOwn(profile,"legacyStrength");
    check(!legacy || (!Object.keys(profile.turrets).length && nonnegative(profile.legacyStrength)),
      "旧船型的整船激光强度无效或与炮塔配置冲突。");
    let active=legacy, total=legacy ? profile.legacyStrength : 0;
    for (const [id,t] of Object.entries(profile.turrets)) {
      const part=ids.get(id);
      check(id.startsWith("part.") && part?.type==="turret","激光需要绑定到有效炮塔，请检查 "+id+"。");
      check(fields(t,["enabled","strength"]) && typeof t.enabled==="boolean" && nonnegative(t.strength),
        part.name+" 的激光开关无效或强度不是有限非负数。");
      if (t.enabled) { active=true; total+=t.strength; }
    }
    check(Number.isFinite(total),"激光强度合计超出数值范围。");
    const result={parts:structuredClone(profile.parts)};
    if (active) result.laser={strength:total,half_distance_m:profile.half_distance_m};
    return result;
  }

  function read(doc,ids) {
    const config=doc.combat, ext=doc.extensions?.[namespace];
    if (config===undefined && ext===undefined) return;
    check(fields(config,["parts","laser"]) && record(config.parts),"船型 combat.parts 无效。");
    const profile={...defaults(),parts:structuredClone(config.parts)};
    if (config.laser!==undefined) {
      check(fields(config.laser,["strength","half_distance_m"]) && nonnegative(config.laser.strength) &&
        positive(config.laser.half_distance_m),"船型激光参数无效。");
      profile.half_distance_m=config.laser.half_distance_m;
      if (ext===undefined) profile.legacyStrength=config.laser.strength;
    }
    if (ext!==undefined) {
      check(fields(ext,["version","turrets","half_distance_m"]) && ext.version===1 &&
        record(ext.turrets) && positive(ext.half_distance_m),"无法识别船型的炮塔激光配置。");
      profile.turrets=structuredClone(ext.turrets);
      profile.half_distance_m=ext.half_distance_m;
    }
    // The compatibility total may be absent or stale in externally edited files.
    // The game reads the per-turret extension, so always derive the total on save.
    compile(profile,ids);
    return profile;
  }
  function write(doc,profile,models) {
    // A copy of an imported ship may still contain the old fields.
    delete doc.combat;
    if (doc.extensions) {
      doc.extensions={...doc.extensions};
      delete doc.extensions[namespace];
    }
    if (!profile) return doc;
    doc.combat=compile(profile,catalog(doc,models,doc.hull.ports));
    if (Object.keys(profile.turrets).length || profile.legacyStrength===undefined && profile.half_distance_m!==1000) {
      doc.extensions ??= {};
      doc.extensions[namespace]={version:1,half_distance_m:profile.half_distance_m,turrets:structuredClone(profile.turrets)};
    }
    return doc;
  }

  function copyPart(profile,from,to,source=profile) {
    if (!source) return;
    for (const key of ["parts","turrets"]) {
      const data=source[key]["part."+from];
      if (data) profile[key]["part."+to]=structuredClone(data);
    }
  }
  // Run only on geometry edits. Undo restores the previous profile with the
  // previous part IDs. Ignored models and reclassified turrets stop contributing.
  function prune(owner,models) {
    const profile=owner.combat;
    if (!profile) return "";
    let changed=false;
    for (const id of Object.keys(profile.parts)) {
      if (id.startsWith("part.") && !models.has(id.slice(5))) {
        delete profile.parts[id];
        changed=true;
      }
    }
    for (const id of Object.keys(profile.turrets)) {
      if (models.get(id.slice(5))?.type!=="turret") {
        delete profile.turrets[id];
        changed=true;
      }
    }
    if (!Object.keys(profile.parts).length) {
      delete owner.combat;
      return "已移除最后一条血量，血量与激光已关闭。可撤销恢复。";
    }
    return changed ? "已同步移除失效的部件配置，可撤销恢复。" : "";
  }
  Shipyard.combat={namespace,defaults,catalog,modelsOf,compile,read,write,copyPart,prune};
})();
