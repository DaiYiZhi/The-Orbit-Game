// Run through the managed WSL test suite with the same offline scripts as the browser.
import assert from "node:assert/strict";
import "../../src/frontend/public/assets/shipyard/design.js";
import "../../src/frontend/public/assets/shipyard/mesh.js";

const { initial, part, build, read, layout, documentFor } = Shipyard;
function close(a,b) {
  assert.ok(Math.abs(a-b) < 1e-8, String(a)+" != "+String(b));
}

const ship = initial(), d = ship.design;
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
