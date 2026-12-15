// Run through the managed WSL test suite with the same offline scripts as the browser.
import assert from "node:assert/strict";
import "../../src/frontend/public/assets/shipyard/design.js";
import "../../src/frontend/public/assets/shipyard/hardware.js";
import "../../src/frontend/public/assets/shipyard/combat.js";
import "../../src/frontend/public/assets/shipyard/joints.js";
import "../../src/frontend/public/assets/shipyard/mesh.js";
import "../../src/frontend/public/assets/shipyard/exchange.js";
import "../../src/frontend/public/assets/shipyard/assembly.js";
import "../../src/frontend/public/assets/shipyard/section-geometry.js";
import "../../src/frontend/public/assets/shipyard/export.js";

const { initial, part, build, read, layout, documentFor } = Shipyard;
function close(a,b) {
  assert.ok(Math.abs(a-b) < 1e-8, String(a)+" != "+String(b));
}

const ship = initial(), d = ship.design;
const H=Shipyard.hardware, J=Shipyard.joints;
{
  const C=Shipyard.combat, craft=initial(), bow=craft.design.sections[0], a=bow.mounts[0];
  const b=part("turret");
  bow.mounts.push(b);
  const id="part."+a.key, other="part."+b.key;
  const create=()=>documentFor(craft,build(craft.design));
  assert.ok(!("combat" in create()));
  craft.combat={parts:{hull:{max_hp:90,threshold:3},[id]:{max_hp:12,threshold:1}},
    turrets:{[id]:{enabled:true,strength:17},[other]:{enabled:true,strength:6}},half_distance_m:520};
  const doc=create();
  assert.deepEqual(doc.combat.laser,{strength:23,half_distance_m:520});
  assert.deepEqual(doc.extensions[C.namespace],{version:1,half_distance_m:520,turrets:craft.combat.turrets});
  assert.deepEqual(read(doc),craft);
  const noTotal=structuredClone(doc);
  delete noTotal.combat.laser;
  assert.deepEqual(read(noTotal),craft);
  noTotal.combat.laser={strength:1,half_distance_m:1};
  assert.deepEqual(read(noTotal),craft);
  assert.deepEqual(Object.keys(doc.components[a.key]),["name"]);
  for (const mutate of [
    v=>v.combat.parts.hull.max_hp=0,
    v=>v.combat.parts.hull.threshold=-1,
    v=>v.combat.parts.hull.hp=2,
    v=>v.combat.parts["part.missing"]=v.combat.parts.hull,
    v=>v.combat.laser.half_distance_m=0,
    v=>v.combat.laser.strength=-1,
    v=>v.extensions[C.namespace].turrets["part."+bow.key]={enabled:false,strength:3},
    v=>v.extensions[C.namespace].turrets[id].enabled="false",
    v=>v.extensions[C.namespace].turrets[id].strength=Infinity,
  ]) {
    const invalid=structuredClone(doc);
    mutate(invalid);
    assert.throws(()=>read(invalid));
  }
  craft.combat.turrets[other].enabled=false;
  craft.combat.turrets[id].strength=0;
  assert.equal(create().combat.laser.strength,0);
  craft.combat.turrets[id].enabled=false;
  assert.ok(!("laser" in create().combat));
  assert.deepEqual(read(create()),craft);
  bow.mounts.splice(0,1);
  C.prune(craft,Shipyard.designParts(craft.design));
  assert.ok(!Object.hasOwn(craft.combat.parts,id) && !Object.hasOwn(craft.combat.turrets,id));
  assert.ok(Object.hasOwn(craft.combat.turrets,other));
}
const S=Shipyard.sectionMath, X=Shipyard.exchange;
const box=Shipyard.solid("box",[2,4,6]);
for (const k of [0,1,2]) {
  const segments=S.section(box,k,0);
  assert.equal(segments.length,8);
  assert.equal(S.section(box,k,10).length,0);
  for (const pair of segments) for (const p of pair) {
    const world=S.lift(p,k,0);
    assert.equal(world[k],0);
    assert.ok(world.some((v,i)=>Math.abs(v)===i+1));
  }
}
assert.deepEqual(S.intersection([[0,0],[4,2]],[[3,-1],[3,2]]),[3,1.5]);
assert.equal(S.intersection([[0,0],[4,2]],[[3,0],[7,2]]),null);
const makeRow=(center,rotate=[0,0,0])=>({part:{source:"test"},obj:{definition:"block"},
  bounds:{center},matrix:X.placement({move:center,rotate,scale:1})});
const first=makeRow([4,0,0]), opposite=makeRow([-4,0,0]), across=makeRow([0,4,0]);
const draft={enabled:true,pivot:[4.25,.25,0],axis:[0,1,0],minDeg:-20,maxDeg:40,
  guides:[[[4,0,0],[4.5,.5,0]]]};
const mirror=S.assign(first,opposite,[0,0,0],"auto",2,draft);
assert.equal(mirror.mode,"mirror0");
assert.deepEqual(mirror.joint.pivot,[-.25,.25,0]);
close(mirror.joint.axis[1],-1);
assert.deepEqual(mirror.joint.guides[0][1],[-.5,.5,0]);
const ring=S.assign(first,across,[0,0,0],"auto",4,draft);
assert.equal(ring.mode,"ring2");
close(ring.joint.axis[0],-1);
close(ring.joint.pivot[0],-.25);
close(ring.joint.pivot[1],.25);
assert.equal(S.assign(first,across,[0,0,0],"shared",2,draft).joint.pivot[0],4.25);
const tilted=makeRow([2,4,0],[24,-82,35]);
const same=S.assign(first,tilted,[0,0,0],"local",2,draft);
close(same.joint.axis[1],1);
close(same.joint.pivot[0],.25);
close(same.joint.pivot[1],.25);
assert.equal(J.limit(mirror.joint,-45),-20);
assert.equal(J.limit(mirror.joint,80),40);
assert.equal(J.limit({...mirror.joint,enabled:false},10),0);
assert.throws(()=>J.read({...mirror.joint,axis:[0,0,0]}));
assert.throws(()=>J.read({...mirror.joint,minDeg:3}));
assert.throws(()=>J.read({...mirror.joint,guides:[[[0,0,0],[0,0,0]]]}));
const oldJoint=J.read({axis:[0,1,0],pivot:[0,0,0],parent:"",sweep:25});
assert.equal(J.limit(oldJoint,-100),-100);
const positive=J.read({...oldJoint,minDeg:125,maxDeg:215,restDeg:190});
assert.equal(J.limit(positive,0),125);
assert.equal(J.limit(positive,361),215);
assert.equal(J.limit({...positive,enabled:false},185),190);
assert.equal(J.limit({...positive,maxDeg:null},410),410);
assert.equal(J.limit({...positive,minDeg:null},-410),-410);
assert.throws(()=>J.read({...positive,maxDeg:150}));
assert.throws(()=>J.read({...positive,minDeg:-160,maxDeg:210}));
assert.equal(J.canPlay({...positive,maxDeg:125,minDeg:125,restDeg:125}),false);
const frozen={...positive,enabled:false,id:"rotor"};
const fixedPose=J.transforms([frozen],35).get(frozen.id);
close(fixedPose[0],Math.cos(190*Math.PI/180));
const params=initial();
const record=documentFor(params,build(params.design));
const sourceID=params.design.sections[0].mounts[0].key;
const standalone=record.extensions[J.namespace].joints[sourceID];
assert.equal(standalone.component_id,sourceID);
assert.equal(standalone.base_id,params.design.sections[0].key);
assert.ok(!("period" in standalone) && !("sweep" in standalone));
assert.deepEqual(read(record),params);
Object.assign(standalone,{min_deg:10,max_deg:null,rest_deg:25,enabled:false});
const reload=read(record);
const stopped=build(reload.design).joints[0];
assert.equal(stopped.maxDeg,null);
assert.equal(stopped.minDeg,10);
assert.equal(J.limit(stopped,80),25);
assert.deepEqual(documentFor(reload,build(reload.design)).extensions[J.namespace],record.extensions[J.namespace]);
const v={dry:3600,fuel:5400,isp:950,thrust:130000};
const dv=H.solve("dv",v), accel=H.solve("accel",v), duration=H.solve("duration",v), flow=H.solve("flow",v);
close(H.solve("fuel",{dry:v.dry,isp:v.isp,dv}),v.fuel);
close(H.solve("dry",{fuel:v.fuel,isp:v.isp,dv}),v.dry);
close(H.solve("isp",{dry:v.dry,fuel:v.fuel,dv}),v.isp);
close(H.solve("thrust",{dry:v.dry,fuel:v.fuel,accel}),v.thrust);
close(H.solve("burnThrust",{fuel:v.fuel,isp:v.isp,duration}),v.thrust);
close(H.solve("flowThrust",{flow,isp:v.isp}),v.thrust);
assert.throws(()=>H.solve("fuel",{dry:1,isp:1,dv:1e100}));
assert.throws(()=>H.solve("isp",{dry:1,fuel:0,dv:1}));
assert.throws(()=>H.normalize({...ship.hardware,mass:{...ship.hardware.mass,dry_inertia_kg_m2:[1,1,10]}}));
const inert=H.normalize({mass:{...ship.hardware.mass,tanks:{}},systems:{}});
assert.equal(H.sample(inert).dv,null);
assert.equal(H.sample(inert).pitch,null);
const a={key:"a",joint:{axis:[0,0,1],pivot:[1,0,0],parent:"",period:4,sweep:90}};
const b={key:"b",joint:{axis:[0,1,0],pivot:[2,0,0],parent:"a",period:4,sweep:90}};
const rows=new Map([a,b].map(p=>[p,{matrix:Shipyard.exchange.identity}]));
const jointList=J.hierarchy([b,a],rows);
const mat=J.transforms(jointList,1);
const pivot=Shipyard.exchange.point(mat.get("b"),2,0,0);
close(pivot[0],1); close(pivot[1],1);
a.joint.parent="b";
assert.throws(()=>J.hierarchy([a,b],rows));
const many=part("tank");
many.mounts=Array.from({length:31},()=>part("turret"));
const bytes=Shipyard.glb(build({...d,sections:[many]}));
const gltf=JSON.parse(new TextDecoder().decode(bytes.subarray(20,20+new DataView(bytes.buffer).getUint32(12,true))));
assert.ok(gltf.meshes[0].primitives.length<=64);
assert.equal(gltf.meshes[0].extras.orbit_revolute_v1.length,31);
Shipyard.setSides(d,3);
assert.deepEqual(d.sections[2].mounts.map(m => m.face),[2,1]);
Shipyard.setSides(d,6);
const tank = part("tank"), gap = part("gap"), engine = part("engine");
engine.covered = true;
d.sections = [tank,gap,engine];
tank.width = 6;
gap.width = 2.6;
engine.width = 4;
for (const length of [.01,1,4,100]) {
  gap.height = length;
  const [left,mid,right] = layout(d);
  const [[start,R],[a,r],[b,r2],[end,S]] = mid.profile;
  close(start,0);
  close(end,length);
  close(r,gap.width/2);
  close(r2,r);
  close(R,left.profile.at(-1)[1]);
  close(S,right.profile[0][1]);
  assert.ok(b-a >= .199999*length && a > 0 && b < length);
  // Compare the solved pair of runs to an independent grid search on the lateral area.
  function area(x,y) {
    return (R+r)*Math.hypot(x,R-r)+(S+r)*Math.hypot(y,S-r)+2*r*(length-x-y);
  }
  const best = area(a,length-b);
  for (let i = 0; i <= 80; i++) {
    for (let j = 0; j <= 80-i; j++) {
      assert.ok(area(i*length/100,j*length/100) >= best-1e-8);
    }
  }
  const mesh = build(d);
  assert.ok(mesh.batches.filter(b => b.part === gap).every(b => b.shell));
  assert.ok(mesh.batches.every(b => b.vertices.every(Number.isFinite)));
}

// No covering over a gap also breaks the shell run on either side.
gap.covered = false;
assert.ok(!build(d).batches.some(b => b.part === gap));
const [left,empty,right] = layout(d);
assert.ok(left.aftRim && right.bowRim && !empty.profile);
d.sections = [tank,engine];
const direct = layout(d);
close(direct[0].profile.at(-1)[1],direct[1].profile[0][1]);
assert.ok(direct[1].profile[1][1] < direct[1].profile[0][1]);
engine.width = tank.width;
assert.ok(layout(d).every(s => s.profile.length === 2));

for (let n = 1; n <= Shipyard.maxEngines; n++) {
  engine.engines = n;
  const { centers,radius,shellRadius } = layout(d)[1];
  assert.equal(centers.length,n);
  assert.equal(centers.some(p => Math.hypot(...p) === 0),n === 1 || n >= 7);
  assert.ok(shellRadius >= radius+d.clearance);
  const distances = [];
  centers.forEach((p,i) => {
    assert.ok(Math.hypot(...p)+engine.width/2 <= radius+1e-9);
    for (const q of centers.slice(i+1)) distances.push(Math.hypot(p[0]-q[0],p[1]-q[1]));
  });
  if (n > 1) close(Math.min(...distances),engine.width+engine.spacing);
  assert.equal(Object.keys(documentFor(ship,build(d)).components).length,n+1);
}

const old = initial();
const legacy = old.design;
legacy.version = 1;
for (const s of legacy.sections) {
  if (s.type === "engine") { delete s.engines; delete s.spacing; }
  if (s.type === "gap") s.bridge = true;
  s.mounts = s.mounts.filter(m => m.type !== "rcs");
}
const migrated = read({ schema:"the_orbit_game.ship-type.v2", id:old.id, name:old.name,
  extensions:{"orbit.shipyard": legacy} });
assert.equal(migrated.design.version,2);
assert.equal(migrated.design.sections.at(-1).engines,1);
assert.equal(migrated.design.sections[1].width,legacy.sections[1].width);
assert.ok(!("bridge" in migrated.design.sections[1]));
assert.ok(build(migrated.design).batches.filter(b => b.part.type === "gap").every(b => b.shell));

const doc = documentFor(ship,build(d));
for (const invalid of [0,-1,1.5,10,"3",Infinity]) {
  const bad = structuredClone(doc);
  bad.extensions["orbit.shipyard"].sections[1].engines = invalid;
  assert.throws(() => read(bad));
}
for (const direction of Object.keys(Shipyard.directions)) {
  const m = part("rcs");
  m.direction = direction;
  engine.mounts = [m];
  const mesh = build(d);
  assert.ok(mesh.batches.some(b => b.part === m));
  assert.ok(mesh.batches.every(b => b.vertices.every(Number.isFinite)));
  const record = documentFor(ship,mesh);
  assert.deepEqual(read(record),ship);
  m.direction = "invalid";
  assert.throws(() => read(record));
}
