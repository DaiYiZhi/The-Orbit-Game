import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { expect,test,type Page } from "../../src/frontend/test-support/playwright";

const url="/static/assets/shipyard/index.html";
async function download(page:Page,id:string) {
  const result=page.waitForEvent("download");
  await page.locator(id).click();
  return readFile(await (await result).path());
}

test("shipyard solves rocket equation, enforces capacity, applies and reopens performance",async ({page})=>{
  await page.goto(url);
  await page.click("#performanceBtn");
  await expect(page.locator("#perf-results")).toContainText("12,928.45");
  await page.click('[data-page="calculator"]');
  await page.getByText("反算推进剂",{exact:true}).click();
  await page.getByLabel("计算器 目标 Δv").fill("15000");
  await expect(page.locator("#calc-answer")).toContainText("10,309.73");
  await expect(page.locator("#calc-use")).toBeDisabled();
  await page.check("#calc-expand");
  await page.click("#calc-use");
  await expect(page.locator("#perf-results")).toContainText("15,000");
  await page.click('[data-page="power"]');
  await page.getByLabel("整船推力",{exact:true}).fill("55800");
  await page.click("#perf-apply");
  const raw=await download(page,"#saveBtn");
  const doc=JSON.parse(raw.toString());
  expect(doc.mass.tanks.main.initial_kg).toBeCloseTo(4000*Math.expm1(15000/1200/9.80665),8);
  expect(doc.systems.drive.thrust_n).toBe(55800);
  await page.click("#undoBtn");
  await expect(page.locator("#specSummary")).toContainText("12,928.45");
  await page.locator("#file").setInputFiles({name:"ship.json",mimeType:"application/json",buffer:raw});
  await expect(page.locator("#specSummary")).toContainText("15,000");
  await page.click("#performanceBtn");
  await page.getByLabel("油箱 1 初装量").fill("1000000");
  await expect(page.locator("#perf-apply")).toBeDisabled();
  await page.click("#perf-cancel");
  expect(await download(page,"#saveBtn")).toEqual(raw);
});

test("shipyard edits multi-tank feed order and saves existing v2 hardware separately",async ({page})=>{
  await page.goto(url);
  await page.click("#performanceBtn");
  page.once("dialog",d=>d.accept());
  await page.getByText(/从模型分舱/).click();
  await expect(page.getByLabel("油箱 2 初装量")).toHaveValue("4000");
  await page.locator("#perf-file").setInputFiles(resolve(__dirname,"../../resources/ships/ferry-twin/ship.json"));
  await expect(page.getByLabel("油箱 1 编号")).toHaveValue("fore");
  await page.locator("#perf-fuel").fill("50");
  await expect(page.locator("#perf-results")).toContainText("0 / 0 / 2");
  await page.getByRole("button",{name:"上移",exact:true}).last().click();
  await expect(page.locator("#perf-results")).toContainText("0 / 0 / -1");
  const doc=JSON.parse((await download(page,"#perf-copy")).toString());
  expect(doc.systems.drive.feed_order).toEqual(["aft","fore"]);
  expect(doc.id).toBe("ferry-twin");
  expect(doc.visual.model_path).toBe("model.glb");
  expect(doc.mass.tanks.aft.initial_kg).toBe(4000);
});

test("shipyard drives a revolute joint and preserves rig and performance in CAD project",async ({page})=>{
  const errors:string[]=[];
  page.on("pageerror",e=>errors.push(e.message));
  await page.goto(url);
  await page.click("#assemblyBtn");
  await page.setInputFiles("#cad-file",resolve(__dirname,"../../resources/ships/ferry/model.glb"));
  await expect(page.locator("#cad-status")).toContainText("已导入");
  await page.selectOption("#cad-shape","turret");
  await page.click("#cad-add");
  await expect(page.getByLabel("部件类型",{exact:true})).toHaveValue("turret");
  const canvas=page.locator("#cad-view");
  const before=await canvas.screenshot();
  await page.getByLabel("驱动角度").fill("75");
  await expect.poll(async ()=> (await canvas.screenshot()).equals(before)).toBe(false);
  await page.getByRole("button",{name:"复位预览"}).click();
  await page.click("#cad-motion");
  await expect(page.locator("#cad-motion")).toHaveAttribute("aria-pressed","true");
  await page.click("#cad-motion");
  await page.getByLabel("接头转轴",{exact:true}).selectOption("z");
  await page.click("#cad-performance");
  await page.getByLabel("空船质量",{exact:true}).fill("1234");
  await page.click("#perf-apply");
  const saved=await download(page,"#cad-save");
  const pack=await download(page,"#cad-export");
  expect(pack.includes("orbit_revolute_v1")).toBe(true);
  expect(pack.includes('"dry_mass_kg":1234')).toBe(true);
  await page.click("#cad-new");
  await page.setInputFiles("#cad-file",{name:"saved.shipdesign",mimeType:"application/zip",buffer:saved});
  await expect(page.locator("#cad-status")).toContainText("已载入工程");
  await page.locator("#cad-tree .cad-part").last().click();
  await expect(page.getByLabel("接头转轴",{exact:true})).toHaveValue("z");
  expect((await download(page,"#cad-export")).equals(pack)).toBe(true);
  expect(errors).toEqual([]);
});

test("shipyard mates two clicked points on separate solids",async ({page})=>{
  await page.goto(url);
  await page.click("#assemblyBtn");
  await page.click("#cad-add");
  await page.click("#cad-add");
  await page.click('[data-pose="side"]');
  await page.getByText("两点装配",{exact:true}).click();
  const canvas=page.locator("#cad-view");
  const rect=(await canvas.boundingBox())!;
  await canvas.click({position:{x:rect.width*.7,y:rect.height*.49}});
  await expect(page.locator("#cad-mating")).toContainText("2 / 2");
  await canvas.click({position:{x:rect.width*.35,y:rect.height*.49}});
  await expect(page.locator("#cad-status")).toContainText("已对齐");
  await expect(page.getByLabel("基座",{exact:true})).not.toHaveValue("");
  await expect(page.locator("#cad-motion")).toBeEnabled();
  await page.click("#cad-undo");
  await expect(page.getByLabel("基座",{exact:true})).toHaveCount(0);
});
