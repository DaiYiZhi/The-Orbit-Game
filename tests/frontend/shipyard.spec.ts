import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { expect, test, type Page } from "../../src/frontend/test-support/playwright";

const standalone = pathToFileURL(resolve(__dirname,"../../src/frontend/public/assets/shipyard/index.html"));
const entry = "/static/assets/shipyard/index.html";
const button = (page: Page, name: string) => page.getByRole("button", { name, exact: true });
const value = (page: Page, name: string) => page.getByRole("spinbutton", { name, exact: true });

async function save(page: Page, action: string, suggested: string) {
  const downloading = page.waitForEvent("download");
  await button(page, action).click();
  const download = await downloading;
  expect(download.suggestedFilename()).toBe(suggested);
  return readFile(await download.path());
}

test("offline shipyard edits, selects a face and round-trips the v2 drawing", async ({ page }) => {
  const errors: string[] = [];
  page.on("pageerror", e => errors.push(e.message));
  await page.goto(standalone.href);
  await button(page,"新建设计").click();
  await page.getByLabel("型号 ID").fill("probe-7");
  await page.getByLabel("船名",{exact:true}).fill("测绘船 甲");
  await value(page,"宽度").fill("5.25");
  await value(page,"高度").fill("8");
  await button(page,"Gap 间隔").click();
  await expect(page.getByLabel("桁架连接")).toHaveCount(0);
  await value(page,"宽度").fill("2.8");
  await value(page,"间隔长度").fill("1.5");
  await button(page,"发动机").click();
  await value(page,"高度").fill("4.25");
  await value(page,"宽度").fill("3");
  await expect(page.locator("#length")).toHaveText("13.75");
  await expect(page.locator("#width")).toHaveText("5.25");
  await button(page,"3 棱柱").click();
  await expect(page.locator("#width")).not.toHaveText("5.25");
  await page.locator(".part").first().click();
  await button(page,"炮塔").click();
  await value(page,"炮塔直径").fill("1.6");
  await value(page,"炮管直径").fill("0.3");
  await value(page,"炮管长度").fill("4.4");
  await page.getByLabel("安装面").selectOption("1");
  const raw = await save(page,"保存 JSON","ship.json");
  const drawing = JSON.parse(raw.toString());
  expect(drawing).toMatchObject({ id: "probe-7", name: "测绘船 甲", schema: "the_orbit_game.ship-type.v2",
    visual: { model_path: "model.glb" } });
  expect(drawing.extensions["orbit.shipyard"]).toMatchObject({ sides: 3, sections: [
    { type: "tank", width: 5.25, height: 8, mounts: [{ diameter: 1.6, barrelDiameter: .3, barrelLength: 4.4, face: 1 }] },
    { type: "gap", width: 2.8, height: 1.5 },
    { type: "engine", width: 3, height: 4.25, engines: 1 },
  ] });
  expect(drawing.extensions["orbit.shipyard"].sections[1]).not.toHaveProperty("bridge");
  // A plain open gap is an offset, not an extra physical part.
  expect(Object.keys(drawing.components)).toHaveLength(3);
  await button(page,"新建设计").click();
  await page.locator("#file").setInputFiles({ name: "ship.json", mimeType: "application/json", buffer: raw });
  await expect(page.locator("#tree .part")).toHaveCount(4);
  await button(page,"展开装配").click();
  await button(page,"隐藏包壳").click();
  await button(page,"尾视").click();
  await button(page,"导出船型").click();
  const zip = await save(page,"下载 ZIP","probe-7.zip");
  expect(zip.subarray(0,4)).toEqual(Buffer.from([80,75,3,4]));
  expect(zip.includes(raw)).toBe(true);
  expect(zip.includes("probe-7/model.glb")).toBe(true);
  expect(errors).toEqual([]);
});

test("shipyard tapers, engine cluster and RCS placement survive reloading", async ({ page }) => {
  await page.goto(entry);
  await page.locator(".part").filter({hasText:"间隔段"}).first().click();
  await expect(button(page,"RCS 姿控发动机")).toBeDisabled();
  await value(page,"宽度").fill("2.7");
  await expect(page.locator("#sectionSize")).toContainText("5.32 → 2.7 → 6.351");
  await page.locator("#tree .part").last().click();
  await value(page,"宽度").fill("1.2");
  await value(page,"发动机数量").fill("7");
  await value(page,"喷口净距").fill("0.2");
  await expect(page.locator("#sectionSize")).toContainText("整组外径 4 m");
  await button(page,"RCS 姿控发动机").click();
  await value(page,"喷口直径").fill("0.42");
  await value(page,"喷口长度").fill("0.67");
  await page.getByLabel("喷口朝向").selectOption("aft");
  await button(page,"侧视").click();
  await button(page,"展开装配").click();
  await button(page,"在模型上点选位置").click();
  const canvas = page.locator("#view");
  const box = (await canvas.boundingBox())!;
  await canvas.click({position:{ x:box.width*.21, y:box.height*.49 }});
  await expect(page.locator("#placing")).toBeHidden();
  await expect(page.locator("#serial")).toContainText("01.2");
  const raw = await save(page,"保存 JSON","ship.json");
  const drawing = JSON.parse(raw.toString());
  const {sections,version} = drawing.extensions["orbit.shipyard"];
  expect(version).toBe(2);
  expect(sections[0].mounts[1]).toMatchObject({type:"rcs",diameter:.42,height:.67,direction:"aft"});
  expect(sections[0].mounts[1].position).toBeGreaterThan(5);
  expect(sections[0].mounts[1].position).toBeLessThan(95);
  expect(sections[4]).toMatchObject({engines:7,spacing:.2,mounts:[]});
  expect(Object.keys(drawing.components)).toHaveLength(13);
  await button(page,"新建设计").click();
  await page.locator("#file").setInputFiles({name:"ship.json", mimeType:"application/json",buffer:raw});
  await expect(page.locator("#tree .part")).toHaveCount(9);
  expect(await save(page,"保存 JSON","ship.json")).toEqual(raw);
});

test("shipyard assembly, undos, and invalid imports preserve an editable hull", async ({ page }) => {
  await page.goto(entry);
  await button(page,"新建设计").click();
  await expect(button(page,"删除")).toBeDisabled();
  await button(page,"发动机").click();
  await button(page,"复制").click();
  const before = JSON.parse((await save(page,"保存 JSON","ship.json")).toString());
  const keys = Object.keys(before.components);
  expect(keys).toHaveLength(3);
  await button(page,"移向舰首").click();
  await button(page,"移向舰首").click();
  await expect(page.locator(".part").first()).toContainText("发动机");
  const reordered = JSON.parse((await save(page,"保存 JSON","ship.json")).toString());
  expect(Object.keys(reordered.components)).toEqual([keys[2],keys[0],keys[1]]);
  await button(page,"删除").click();
  await expect(page.locator(".part")).toHaveCount(2);
  await button(page,"撤销").click();
  await expect(page.locator(".part")).toHaveCount(3);
  await button(page,"重做").click();
  await expect(page.locator(".part")).toHaveCount(2);
  const prior = await save(page,"保存 JSON","ship.json");
  const invalid = JSON.parse(prior.toString());
  invalid.extensions["orbit.shipyard"].sections[0].width = -1;
  await page.locator("#file").setInputFiles({
    name: "broken.json", mimeType: "application/json", buffer: Buffer.from(JSON.stringify(invalid)),
  });
  await expect(page.locator("#status")).toContainText("装配参数无效");
  expect(await save(page,"保存 JSON","ship.json")).toEqual(prior);
  await page.getByLabel("型号 ID").fill("../bad");
  await button(page,"导出船型").click();
  await expect(page.locator("#package")).not.toBeVisible();
  await expect(page.locator("#status")).toContainText("小写字母");
});

test("shipyard writes both files and protects unrelated ships in the chosen directory", async ({ page }) => {
  // The picker is the only stub. Real Chromium file handles use private test storage.
  await page.addInitScript(() => {
    Object.defineProperty(window, "showDirectoryPicker", {value: async () =>
      (await navigator.storage.getDirectory()).getDirectoryHandle("ships",{create:true})});
  });
  await page.goto(entry);
  await button(page,"导出船型").click();
  await button(page,"写入 ships 目录").click();
  await expect(page.locator("#status")).toContainText("已写入 ships/tern-01/");
  const saved = await page.evaluate(async () => {
    const root = await navigator.storage.getDirectory();
    const folder = await (await root.getDirectoryHandle("ships")).getDirectoryHandle("tern-01");
    const json = await folder.getFileHandle("ship.json");
    const model = await (await folder.getFileHandle("model.glb")).getFile();
    const doc = JSON.parse(await (await json.getFile()).text());
    const stream = await json.createWritable();
    await stream.write(JSON.stringify({id:"tern-01", name:"其他来源"}));
    await stream.close();
    return [doc.id,doc.visual.model_path,await model.slice(0,4).text()];
  });
  expect(saved).toEqual(["tern-01","model.glb","glTF"]);
  await button(page,"导出船型").click();
  await button(page,"写入 ships 目录").click();
  await expect(page.locator("#message")).toContainText("其他来源");
});
test("canvas paints a pickable model and stays inside narrow viewports", async ({ page }) => {
  await page.goto(entry);
  await button(page,"新建设计").click();
  await button(page,"发动机").click();
  await button(page,"侧视").click();
  const canvas = page.locator("#view");
  const box = (await canvas.boundingBox())!;
  await expect.poll(() => canvas.evaluate(el => {
    const c = el as HTMLCanvasElement;
    return c.getContext("2d")!.getImageData(c.width*.3,c.height*.49,1,1).data[3];
  })).toBe(255);
  await canvas.click({position: {x: box.width*.3, y: box.height*.49}});
  await expect(page.locator(".part-title")).toHaveText("燃料罐");
  for (const width of [1024, 820, 390]) {
    await page.setViewportSize({ width, height: 720 });
    await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth)).toBe(width);
  }
});
