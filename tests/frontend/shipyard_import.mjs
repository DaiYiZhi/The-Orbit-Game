import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { deflateSync } from "node:zlib";
import "../../src/frontend/public/assets/shipyard/design.js";
import "../../src/frontend/public/assets/shipyard/hardware.js";
import "../../src/frontend/public/assets/shipyard/combat.js";
import "../../src/frontend/public/assets/shipyard/joints.js";
import "../../src/frontend/public/assets/shipyard/mesh.js";
import "../../src/frontend/public/assets/shipyard/export.js";
import "../../src/frontend/public/assets/shipyard/exchange.js";
import "../../src/frontend/public/assets/shipyard/assembly.js";
import "../../src/frontend/public/assets/shipyard/project.js";

const A=Shipyard.assembly, X=Shipyard.exchange;
const dir="../../src/frontend/node_modules/occt-import-js/";
const require=createRequire(import.meta.url);
const read=filename=>new Uint8Array(readFileSync(new URL(filename,import.meta.url)));

function textured() {
  function chunk(name,payload) {
    const result=Buffer.alloc(12+payload.length);
    result.writeUInt32BE(payload.length);
    result.write(name,4);
    payload.copy(result,8);
    result.writeUInt32BE(Shipyard.crc32(result.subarray(4,-4)),8+payload.length);
    return result;
  }
  const png=Buffer.concat([Buffer.from("89504e470d0a1a0a","hex"),
    chunk("IHDR",Buffer.from("00000001000000010802000000","hex")),
    chunk("IDAT",deflateSync(Buffer.from([0,210,130,70]))),chunk("IEND",Buffer.alloc(0))]);
  const tint=[.6,.5,.4,1], color="#aabbaa";
  const surface={color,name:"Paint",tint,metal:.4,rough:.7,maps:{
    baseColorTexture:{image:{mimeType:"image/png",bytes:png,width:1,height:1},sampler:{wrapS:33071}},
  }};
  const vertices=new Float32Array([0,0,0,0,0,1, 1,0,0,0,0,1, 0,1,0,0,0,1]);
  const mesh={materials:{test:color},surfaces:{test:surface},
    batches:[{vertices,uv:new Float32Array([0,0,1,0,0,1]),material:"test",
      rgba:new Float32Array([1,0,0,1,0,1,0,1,0,0,1,1])}]};
  const bytes=Buffer.from(Shipyard.glb(mesh)), size=bytes.readUInt32LE(12);
  const doc=JSON.parse(bytes.subarray(20,20+size));
  const bin=bytes.subarray(28+size);
  doc.nodes=[{name:"Propulsion",translation:[10,0,0],children:[1,2]},
    {name:"Engine A",mesh:0,extras:{tog_component_id:"A"}},
    {name:"Engine B",mesh:0,scale:[-2,1,1],translation:[0,0,3],extras:{tog_component_id:"B"}}];
  const index=Buffer.from([0,1,2,0]);
  doc.bufferViews.push({buffer:0,byteOffset:bin.length,byteLength:3});
  doc.accessors.push({bufferView:doc.bufferViews.length-1,componentType:5121,count:3,type:"SCALAR"});
  doc.meshes[0].primitives[0].indices=doc.accessors.length-1;
  doc.buffers[0].byteLength+=4;
  function encode() {
    const json=Buffer.from(JSON.stringify(doc)), padded=(json.length+3)&~3;
    const result=Buffer.alloc(28+padded+bin.length+index.length,32);
    bytes.copy(result,0,0,20);
    result.writeUInt32LE(result.length,8); result.writeUInt32LE(padded,12);
    json.copy(result,20); result.writeUInt32LE(bin.length+index.length,20+padded);
    result.write("BIN\0",24+padded); bin.copy(result,28+padded);index.copy(result,28+padded+bin.length);
    return result;
  }
  const valid=encode();
  const [a,b]=X.parseGLB(valid);
  assert.equal(a.definition,b.definition);
  assert.deepEqual(a.branch,["Propulsion"]);
  assert.equal(b.matrix[12],10);
  assert.deepEqual([...X.transform(b.batches[0],b.matrix).uv],[0,0,0,1,1,0]);
  assert.deepEqual([...X.transform(b.batches[0],b.matrix).rgba],[1,0,0,1,0,0,1,1,0,1,0,1]);
  index[0]=7; assert.throws(()=>X.parseGLB(encode()));
  index[0]=0; doc.nodes[1].children=[0]; assert.throws(()=>X.parseGLB(encode()));
  delete doc.nodes[1].children;
  doc.buffers[0].uri="https://invalid.example/"; assert.throws(()=>X.parseGLB(encode()));
  return valid;
}

if (process.argv[2]==="texture") {
  process.stdout.write(textured());
} else {
  const occt=await require(dir)();
  X.readStep=async bytes=>occt.ReadStepFile(bytes,{linearUnit:"meter"});
  const step=read(dir+"test/testfiles/cax-if/as1-oc-214.stp");
  const data=await A.decode("assembly.stp",step);
  assert.equal(data.objects.length,18);
  const project=A.newProject(), source={key:A.token(),filename:"assembly.stp",data,split:"object",...A.pose()};
  project.sources.push(source);
  project.items=A.makeItems(source,data);
  const body=project.items[0];
  project.items.push({key:A.token(),type:"engine",role:"visual",group:"",name:"主机",solid:"engine",
    size:[.06,.06,.1],...A.pose(),move:[.12,.1,.2]});
  body.type="tank";body.name="前油箱";
  project.items[1].role="volume";
  project.items[2].role="ignore";
  project.items[3].role="decor";
  const id="part."+project.items[4].key;
  project.items[4].type="turret";
  project.combat={parts:{hull:{max_hp:60,threshold:2},[id]:{max_hp:20,threshold:1}},
    half_distance_m:700,turrets:{[id]:{enabled:true,strength:13}}};
  const raw=new Uint8Array(await A.save(project).arrayBuffer());
  const saved=await A.open(raw);
  assert.deepEqual(saved.items,project.items);
  assert.deepEqual(saved.combat,project.combat);
  raw[65]^=1;
  await assert.rejects(A.open(raw));
  const reversed={objects:data.objects.slice().reverse(),bytes:new Uint8Array(1)};
  const matched=A.reconcile(project,source,data,reversed);
  for (const p of matched.items) {
    const prior=project.items.find(i=>i.key===p.key);
    if (prior) assert.equal(data.objects[prior.slot],reversed.objects[p.slot]);
  }
  assert.equal(matched.items.length,18);
  const after=A.gameFiles(saved,A.compose(saved));
  const spec=JSON.parse(X.decoder.decode(after["ship.json"]));
  assert.equal(Object.keys(spec.components).length,17);
  assert.equal(spec.components[body.key].name,"前油箱");
  assert.deepEqual(spec.combat.parts,project.combat.parts);
  assert.deepEqual(spec.extensions["orbit.turret_lasers"].turrets,project.combat.turrets);
  assert.deepEqual(spec.combat.laser,{strength:13,half_distance_m:700});
  const mapping=spec.extensions["orbit.component_map"].parts;
  assert.equal(mapping[project.items[1].key].instances[0].triangles.length,0);
  assert.ok(mapping[body.key].instances[0].triangles.length>0);
  assert.equal(X.parseGLB(after["model.glb"]).length,1);

  const primitive={name:"[TANK] 燃料罐",definition:"one",branch:["船体"],id:"a",
    positions:[0,0,0, 1,0,0, 0,1,0, 0,0,2, 1,0,2, 0,1,2]};
  const host=objects=>X.encoder.encode(JSON.stringify({schema:"the_orbit_game.cad.v1",units:"m",objects}));
  const split=await A.decode("parts.togcad",host([primitive]),"island");
  assert.equal(split.objects.length,2);
  const one=await A.decode("a.togcad",host([primitive]));
  const two=await A.decode("b.togcad",host([{...primitive,name:"new"}]));
  const items=A.makeItems(source,one);
  assert.equal(items[0].type,"tank");
  const plan=A.reconcile({items},source,one,two);
  assert.equal(plan.items[0].key,items[0].key);
  const duplicate=await A.decode("d.togcad",host([primitive,primitive]));
  const ambiguous=A.reconcile({items},source,one,duplicate);
  assert.equal(ambiguous.pending.length,1);
  const merged=await A.decode("ferry.glb",read("../../resources/ships/ferry/model.glb"),"island");
  assert.ok(merged.objects.length>1);
  const design=Shipyard.initial(), cluster=design.design.sections.at(-1);
  const plain=X.encoder.encode(JSON.stringify(Shipyard.documentFor(design,Shipyard.build(design.design))));
  const old=await A.decode("ship.json",plain);
  assert.equal(old.objects.length,8);
  const turret="part."+design.design.sections[0].mounts[0].key;
  design.combat={...Shipyard.combat.defaults(),parts:{hull:{max_hp:150,threshold:2},
    ["part."+cluster.key+"_3"]:{max_hp:14,threshold:0}},turrets:{[turret]:{enabled:true,strength:9}}};
  const generated=Shipyard.documentFor(design,Shipyard.build(design.design));
  const draw=await A.decode("ship.json",X.encoder.encode(JSON.stringify(generated)));
  assert.equal(old.objects.length+2,draw.objects.length);
  assert.equal(A.models(A.makeItems(source,draw)).size,8);
  const mixed=A.newProject();
  for (let n=1;n<=2;n++) {
    const added={key:A.token(),filename:"ship.json",data:draw,split:"object",...A.pose()};
    const parts=A.makeItems(added,draw);
    A.importPerformance(mixed,draw,parts);
    mixed.sources.push(added);
    mixed.items.push(...parts);
    const files=A.gameFiles(mixed,A.compose(mixed));
    const config=JSON.parse(X.decoder.decode(files["ship.json"]));
    assert.equal(config.combat.laser.strength,9*n);
    assert.equal(Object.keys(config.combat.parts).length,1+n);
    const third=parts.find(p=>draw.objects[p.slot].sourceID===cluster.key+"_3");
    assert.equal(third.key===cluster.key+"_3",n===1);
    assert.equal(config.combat.parts["part."+third.key].max_hp,14);
    assert.equal(Object.keys(config.components).length,Object.keys(generated.components).length*n);
  }
  const reloaded=await A.open(new Uint8Array(await A.save(mixed).arrayBuffer()));
  assert.deepEqual(reloaded.combat,mixed.combat);
  const zip=Shipyard.pack(saved.id,after);
  process.stdout.write(new Uint8Array(await zip.arrayBuffer()));
}
