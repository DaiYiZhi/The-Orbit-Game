(() => {
  "use strict";
  const A=Shipyard.assembly;
  const {check,decoder,encoder,maxSize,nameOf}=Shipyard.exchange;

  // Metadata snapshots share immutable original assets, including on undo.
  function copy(project) {
    const {sources,...meta}=project;
    return {...structuredClone(meta),sources:sources.map(({data,...record})=>({...structuredClone(record),data}))};
  }
  function save(project) {
    Shipyard.checkID(project.id);
    Shipyard.checkName(project.name);
    const files={};
    const sources=project.sources.map(({data,...record},i)=>{
      const file="assets/"+i+"."+record.filename.split(".").at(-1).toLowerCase();
      files[file]=data.bytes;
      return {...record,file};
    });
    files["project.json"]=encoder.encode(JSON.stringify({...project,sources}));
    check(files["project.json"].length<=8*1024*1024,"工程标注数据超过 8 MiB。");
    return Shipyard.pack(project.id,files);
  }

  // Only the bounded, uncompressed ZIP subset emitted by this editor is accepted.
  // Entries are read in memory, never extracted to paths from the archive.
  function unpack(bytes) {
    const data=new DataView(bytes.buffer,bytes.byteOffset,bytes.length), end=bytes.length-22;
    const u32=i=>data.getUint32(i,true), u16=i=>data.getUint16(i,true);
    const valid=ok=>check(ok,"工程包不完整或格式不受支持，请打开设计器生成的 .shipdesign。");
    valid(end>=0 && end<=140*1024*1024 && u32(end)===0x06054b50 && !u16(end+20) && !u32(end+4));
    const files=new Map(), count=u16(end+10), start=u32(end+16);
    valid(count<=65 && u16(end+8)===count && start+u32(end+12)===end);
    let cursor=0, dir=start, folder;
    for (let i=0;i<count;i++) {
      valid(u32(cursor)===0x04034b50 && u32(dir)===0x02014b50 && u32(dir+42)===cursor);
      const n=u16(cursor+26), len=u32(cursor+18), from=cursor+30+n;
      valid(n<160 && u16(dir+28)===n && !u16(cursor+28) && !u16(dir+30) && !u16(dir+32)
        && !u16(cursor+8) && !u16(dir+10) && u32(cursor+22)===len && u32(dir+20)===len &&
        u32(dir+24)===len && from+len<=start && len<=maxSize);
      const name=decoder.decode(bytes.subarray(cursor+30,from));
      valid(name===decoder.decode(bytes.subarray(dir+46,dir+46+n)));
      const match=/^([a-z][a-z0-9_-]{0,62})\/(project\.json|assets\/\d+\.(?:step|stp|glb|json|togcad))$/.exec(name);
      valid(match && !files.has(match[2]));
      folder ??= match[1];
      const content=bytes.subarray(from,from+len);
      valid(match[1]===folder && Shipyard.crc32(content)===u32(cursor+14) && u32(dir+16)===u32(cursor+14));
      files.set(match[2],content);
      cursor=from+len;
      dir+=46+n;
    }
    valid(dir===end && cursor===start && files.get("project.json")?.length<=8*1024*1024);
    return files;
  }
  async function open(bytes) {
    const files=unpack(bytes);
    const doc=JSON.parse(decoder.decode(files.get("project.json")));
    const valid=ok=>check(ok,"工程文件中的实例或来源无效。");
    valid(doc?.schema===A.schema && Array.isArray(doc.sources) && doc.sources.length+1===files.size &&
      Array.isArray(doc.items) && Array.isArray(doc.unmatched) && doc.items.length+doc.unmatched.length<=8192);
    Shipyard.checkID(doc.id);
    Shipyard.checkName(doc.name);
    const project=A.newProject(), keys=new Set();
    Object.assign(project,{name:doc.name,id:doc.id});
    if (doc.hardware!==undefined) project.hardware=Shipyard.hardware.normalize(doc.hardware);
    function record(o) {
      valid(o && A.validKey(o.key) && !keys.has(o.key) && A.validPose(o));
      keys.add(o.key);
      return {key:o.key,move:o.move,rotate:o.rotate,scale:o.scale};
    }
    let vertices=0;
    for (const s of doc.sources) {
      const source=record(s);
      valid(typeof s.filename==="string" && s.filename.length<=255 && ["object","material","island"].includes(s.split));
      valid(files.has(s.file) && s.file==="assets/"+project.sources.length+"."+s.filename.split(".").at(-1).toLowerCase());
      const data=await A.decode(s.filename,files.get(s.file),s.split);
      valid((vertices+=data.count)<=3000000);
      project.sources.push({...source,filename:s.filename,split:s.split,data});
    }
    for (const field of ["items","unmatched"]) {
      for (const p of doc[field]) {
        const item=record(p);
        valid(typeof p.name==="string" && nameOf(p.name,"") && p.name.length<=100 && A.includes(A.types,p.type)
          && A.includes(A.roles,p.role) && (p.group==="" || A.validKey(p.group)));
        Object.assign(item,{name:nameOf(p.name,""),type:p.type,role:p.role,group:p.group});
        if (p.joint!==undefined) item.joint=Shipyard.joints.read(p.joint);
        if (p.solid) {
          valid(A.includes(A.solids,p.solid));
          Object.assign(item,{solid:p.solid,size:p.size});
        } else {
          valid(A.validKey(p.source) && Number.isInteger(p.slot) && p.slot>=0);
          Object.assign(item,{source:p.source,slot:p.slot});
          if (field==="items") A.objectOf(project,item);
        }
        project[field].push(item);
      }
    }
    if (doc.combat!==undefined) {
      const models=A.models([...project.items,...project.unmatched]);
      Shipyard.combat.compile(doc.combat,Shipyard.combat.catalog(project.hardware,models));
      project.combat=doc.combat;
    }
    return project;
  }
  Object.assign(A,{copy,save,open});
})();
