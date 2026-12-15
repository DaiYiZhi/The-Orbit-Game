import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { expect, test, type Page } from "../../src/frontend/test-support/playwright";

const url="/static/assets/shipyard/index.html";
const ext="orbit.turret_lasers";
const tab='[data-page="combat"]';
async function download(page:Page,id:string) {
  const result=page.waitForEvent("download");
  await page.click(id);
  return readFile(await (await result).path());
}
async function json(page:Page,id="#saveBtn") {
  return JSON.parse((await download(page,id)).toString());
}
async function enable(page:Page,button="#performanceBtn") {
  await page.click(button);
  await page.click(tab);
  await page.getByLabel("启用血量与激光",{exact:true}).check();
}
test("shipyard binds HP and lasers by stable part key through copy, reload, delete and undo",async ({page})=>{
  const errors:string[]=[];
  page.on("pageerror",e=>errors.push(e.message));
  await page.goto(url);
  await page.locator("#tree .part").filter({hasText:"炮塔"}).first().click();
  await enable(page);
  await page.getByLabel("船体 血量上限").fill("135");
  await page.getByLabel("船体 损伤阈值").fill("1.5");
  await page.getByLabel("炮塔 01.1 启用血量").check();
  await page.getByLabel("炮塔 01.1 血量上限").fill("45");
  await page.getByLabel("炮塔 01.1 损伤阈值").fill("-1");
  await expect(page.locator("#perf-apply")).toBeDisabled();
  await page.getByLabel("炮塔 01.1 损伤阈值").fill("0");
  await page.getByLabel("炮塔 01.1 启用激光").check();
  await page.getByLabel("炮塔 01.1 激光强度").fill("8");
  await page.getByLabel("激光半衰距离").fill("540");
  await page.getByLabel("油箱 main 启用血量").check();
  await page.getByLabel("油箱 main 血量上限").fill("42");
  await page.click('[data-page="mass"]');
  await page.getByLabel("油箱 1 编号").fill("reserve");
  await page.click('[data-page="calculator"]');
  await page.click("#calc-use");
  await page.click("#perf-apply");
  await page.click("#copy");
  const copied=await json(page);
  const [a,b]=copied.extensions["orbit.shipyard"].sections[0].mounts.map((m:{key:string})=>"part."+m.key);
  expect(a).not.toEqual(b);
  expect(copied.combat).toEqual({parts:{hull:{max_hp:135,threshold:1.5},
    [a]:{max_hp:45,threshold:0},[b]:{max_hp:45,threshold:0},"tank.reserve":{max_hp:42,threshold:0}},
    laser:{strength:16,half_distance_m:540}});
  await page.click("#performanceBtn");
  await page.click(tab);
  await page.getByLabel("炮塔 01.2 激光强度").fill("3");
  await expect(page.locator("#combat-summary")).toContainText("激光强度合计 11");
  await page.getByLabel("炮塔 01.1 启用激光").uncheck();
  await page.click("#perf-apply");
  const raw=await download(page,"#saveBtn");
  const doc=JSON.parse(raw.toString());
  expect(doc.extensions[ext]).toEqual({version:1,half_distance_m:540,
    turrets:{[a]:{enabled:false,strength:8},[b]:{enabled:true,strength:3}}});
  expect(doc.combat.laser.strength).toBe(3);
  await page.setInputFiles("#file",{name:"ship.json",mimeType:"application/json",buffer:raw});
  await expect(page.locator("#status")).toContainText("已载入");
  await page.locator("#tree .part").filter({hasText:"炮塔"}).last().click();
  await page.click("#remove");
  const removed=await json(page);
  expect(removed.combat.laser).toBeUndefined();
  expect(removed.combat.parts[b]).toBeUndefined();
  expect(removed.extensions[ext].turrets[b]).toBeUndefined();
  await page.click("#undoBtn");
  expect(await json(page)).toEqual(doc);
  await page.click("#performanceBtn");
  await page.click(tab);
  await page.getByLabel("炮塔 01.1 启用激光").check();
  await expect(page.getByLabel("炮塔 01.1 激光强度")).toHaveValue("8");
  await page.click("#perf-cancel");
  expect(await json(page)).toEqual(doc);
  expect(errors).toEqual([]);
});

test("shipyard preserves original ship parts and allows explicit migration of ship-wide laser",async ({page})=>{
  await page.goto(url);
  await page.click("#performanceBtn");
  const file=resolve(__dirname,"../../resources/ships/laser-falcon/ship.json");
  const doc=JSON.parse(await readFile(file,"utf8"));
  // An earlier v2 ship only carried a single ship-wide strength.
  delete doc.extensions;
  delete doc.components;
  doc.combat.parts={hull:doc.combat.parts.hull};
  await page.setInputFiles("#perf-file",{name:"legacy.json",mimeType:"application/json",buffer:Buffer.from(JSON.stringify(doc))});
  await expect(page.locator("#perf-copy")).toBeEnabled();
  await page.click(tab);
  await expect(page.getByLabel("船体 血量上限")).toHaveValue("60");
  await expect(page.getByLabel("整船激光强度")).toHaveValue("24");
  expect((await json(page,"#perf-copy")).combat).toEqual(doc.combat);
  await page.getByLabel("对接口 bow 启用血量").check();
  await expect(page.locator("#perf-apply")).toBeDisabled();
  const copy=await json(page,"#perf-copy");
  expect(copy.combat.parts["port.bow"]).toEqual({max_hp:20,threshold:0});
  expect(copy.visual).toEqual(doc.visual);
  await page.getByText("清除不匹配的配置",{exact:true}).click();
  await page.getByText("转移到此炮塔",{exact:true}).click();
  await expect(page.locator("#perf-copy")).toBeDisabled();
  await page.click("#perf-apply");
  const migrated=await json(page);
  expect(migrated.combat).toEqual(doc.combat);
  expect(Object.values(migrated.extensions[ext].turrets)).toEqual([{enabled:true,strength:24}]);
  await page.click("#performanceBtn");
  await page.click(tab);
  await page.getByLabel("启用血量与激光",{exact:true}).uncheck();
  await page.click("#perf-apply");
  const next=await json(page);
  expect(next.combat).toBeUndefined();
  expect(next.extensions[ext]).toBeUndefined();
});

test("shipyard imports a current ship and transfers both attributes to a different model key",async ({page})=>{
  await page.goto(url);
  await page.click("#performanceBtn");
  const file=resolve(__dirname,"../../resources/ships/laser-falcon/ship.json");
  const doc=JSON.parse(await readFile(file,"utf8"));
  await page.setInputFiles("#perf-file",file);
  await expect(page.locator("#perf-copy")).toBeEnabled();
  await page.click(tab);
  await expect(page.locator("#perf-apply")).toBeDisabled();
  const copy=await json(page,"#perf-copy");
  expect(copy.combat).toEqual(doc.combat);
  expect(copy.extensions).toEqual(doc.extensions);
  await page.getByRole("button",{name:"转移配置"}).click();
  await page.click("#perf-apply");
  const next=await json(page);
  const id="part."+next.extensions["orbit.shipyard"].sections[0].mounts[0].key;
  expect(next.combat.parts).toEqual({hull:doc.combat.parts.hull,[id]:doc.combat.parts["part.turret"]});
  expect(next.extensions[ext].turrets).toEqual({[id]:doc.extensions[ext].turrets["part.turret"]});
});

test("shipyard CAD groups count once, and reclassification and project reload preserve valid settings",async ({page})=>{
  await page.goto(url);
  await page.click("#assemblyBtn");
  await page.selectOption("#cad-shape","turret");
  await page.click("#cad-add");
  await page.click("#cad-add");
  await enable(page,"#cad-performance");
  await page.getByLabel("筛选部件").selectOption("selected");
  await expect(page.getByLabel("炮塔 启用激光")).toHaveCount(1);
  await page.getByLabel("筛选部件").selectOption("turret");
  await page.getByRole("button",{name:"补齐血量 · 2"}).click();
  await page.getByLabel("炮塔 启用激光").first().check();
  await page.getByLabel("炮塔 激光强度").fill("19");
  await page.click("#perf-apply");
  await page.locator("#cad-tree .cad-part").first().click({modifiers:["Shift"]});
  await page.getByRole("button",{name:"合为一件"}).click();
  await page.click("#cad-performance");
  await page.click(tab);
  await expect(page.getByLabel("炮塔 启用激光")).toHaveCount(1);
  await expect(page.getByLabel("炮塔 激光强度")).toHaveValue("19");
  await page.click("#perf-cancel");
  const saved=await download(page,"#cad-save");
  const pack=await download(page,"#cad-export");
  expect(pack.includes('"strength":19')).toBe(true);
  await page.click("#cad-new");
  await page.setInputFiles("#cad-file",{name:"laser.shipdesign",mimeType:"application/zip",buffer:saved});
  await expect(page.locator("#cad-status")).toContainText("已载入工程");
  expect((await download(page,"#cad-export")).equals(pack)).toBe(true);
  await page.getByLabel("部件类型",{exact:true}).selectOption("structure");
  const changed=await download(page,"#cad-export");
  expect(changed.includes(ext)).toBe(false);
  expect(changed.includes('"laser":')).toBe(false);
  await page.click("#cad-undo");
  expect((await download(page,"#cad-export")).equals(pack)).toBe(true);
});
