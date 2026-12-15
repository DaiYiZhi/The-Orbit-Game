import { execFileSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { expect, test, type Page } from "../../src/frontend/test-support/playwright";

const base=resolve(__dirname,"../../src/frontend");
const files=resolve(base,"node_modules/occt-import-js/test/testfiles");
const entry="/static/assets/shipyard/index.html";
const partList="#cad-tree .cad-part";

async function download(page:Page,id:string) {
  const result=page.waitForEvent("download");
  await page.locator(id).click();
  const file=await result;
  return readFile(await file.path());
}

test("shipyard opens a genuine STEP assembly in an isolated OCCT worker", async ({page})=>{
  const errors:string[]=[];
  page.on("pageerror",e=>errors.push(e.message));
  await page.route("**/step-worker.js",async route=>{
    const response=await route.fetch();
    await route.fulfill({ response,headers:{...response.headers(),
      "content-security-policy":"default-src 'none'; script-src 'unsafe-eval'; frame-ancestors 'none'"} });
  });
  await page.goto(entry);
  await page.locator("#assemblyBtn").click();
  await page.locator("#cad-file").setInputFiles(resolve(files,"cax-if/as1-oc-214.stp"));
  await expect(page.locator("#cad-status")).toContainText("已导入 18",{timeout:15000});
  await expect(page.locator(partList)).toHaveCount(18);
  const repeated=page.getByRole("button",{name:/l-bracket-assembly/});
  await expect(repeated).toHaveCount(2);
  await repeated.last().click();
  await expect(page.locator("#cad-selection")).toHaveText("已选 7");
  await page.getByRole("button",{name:/rod-assembly/}).click();
  await expect(page.locator("#cad-selection")).toHaveText("已选 3");
  await page.getByLabel("部件类型",{exact:true}).selectOption("structure");
  await page.getByRole("button",{name:"合为一件"}).click();
  await page.locator("#cad-isolate").click();
  await page.locator("#cad-axis").selectOption("2");
  await page.locator("#cad-color").click();
  await page.locator("#cad-ghost").click();
  await page.locator("#cad-explode").click();
  const project=await download(page,"#cad-save");
  expect(project.includes("assets/0.stp")).toBe(true);
  await page.locator("#cad-new").click();
  await page.locator("#cad-file").setInputFiles({name:"x.shipdesign",mimeType:"application/zip",buffer:project});
  await expect(page.locator("#cad-status")).toContainText("已载入工程",{timeout:15000});
  await expect(page.locator(partList).filter({hasText:"结构"})).toHaveCount(3);
  await page.locator("#cad-file").setInputFiles({name:"broken.glb",mimeType:"model/gltf-binary",buffer:Buffer.from("broken")});
  await expect(page.locator("#cad-status")).toContainText("原设计已保留");
  await expect(page.locator(partList)).toHaveCount(18);
  await page.locator("#cad-new").click();
  await page.locator("#cad-file").setInputFiles(resolve(files,"cube-10x10mm/Cube 10x10.stp"));
  await expect(page.locator("#cad-dims")).toContainText("0.01 × 0.01 × 0.01");
  expect(errors).toEqual([]);
});

test("offline GLB instances, texture, reimport, logical volumes and procedural parts", async ({page})=>{
  const errors:string[]=[];
  page.on("pageerror",e=>errors.push(e.message));
  const bytes=execFileSync(process.execPath,[resolve(__dirname,"shipyard_import.mjs"),"texture"]);
  const asset={name:"assembly.glb",mimeType:"model/gltf-binary",buffer:bytes};
  await page.goto(pathToFileURL(resolve(base,"public/assets/shipyard/index.html")).href);
  await page.locator("#file").setInputFiles(asset);
  await expect(page.locator("#cad-status")).toContainText("已导入 2");
  await expect(page.locator("#cad-dims")).toContainText("3 × 3 × 1");
  await page.getByRole("button",{name:/选同型件/}).click();
  await expect(page.locator("#cad-selection")).toHaveText("已选 2");
  await page.getByLabel("部件类型",{exact:true}).selectOption("tank");
  await page.locator(partList).first().click();
  const label=page.getByLabel("部件名称",{exact:true});
  await label.fill("前部储罐");
  await label.blur();
  await page.getByRole("button",{name:"重新导入这份模型"}).click();
  page.once("dialog",async dialog=>{
    expect(dialog.message()).toContain("匹配 2");
    await dialog.accept();
  });
  await page.locator("#cad-file").setInputFiles(asset);
  await expect(page.locator("#cad-status")).toContainText("匹配 2");
  await expect(label).toHaveValue("前部储罐");
  await page.getByLabel("变换范围").selectOption("source");
  await page.getByLabel("统一缩放",{exact:true}).fill("2");
  await page.getByLabel("统一缩放",{exact:true}).blur();
  await expect(page.locator("#cad-dims")).toContainText("6 × 6 × 2");
  await page.getByRole("button",{name:"拟合占用盒"}).click();
  await expect(page.getByLabel("实体用途",{exact:true})).toHaveValue("envelope");
  await page.locator("#cad-shape").selectOption("tank");
  await page.locator("#cad-add").click();
  await page.locator("#cad-attach").click();
  await expect(page.locator(partList)).toHaveCount(12);
  const pack=await download(page,"#cad-export");
  for (const name of ["orbit.component_map","前部储罐","image/png","TEXCOORD_0","COLOR_0","model.glb"]) {
    expect(pack.includes(name)).toBe(true);
  }
  const project=await download(page,"#cad-save");
  const corrupt=Buffer.from(project);
  corrupt[100]^=1;
  await page.locator("#cad-file").setInputFiles({name:"bad.shipdesign",mimeType:"application/zip",buffer:corrupt});
  await expect(page.locator("#cad-status")).toContainText("原设计已保留");
  await page.locator("#cad-file").setInputFiles({name:"ok.shipdesign",mimeType:"application/zip",buffer:project});
  await expect(page.locator("#cad-status")).toContainText("已载入工程");
  expect((await download(page,"#cad-export")).equals(pack)).toBe(true);
  expect(errors).toEqual([]);
});

test("portable shipyard includes OCCT and works without a server", async ({page},testInfo)=>{
  await page.goto(entry);
  await page.locator("#assemblyBtn").click();
  const downloading=page.waitForEvent("download");
  await page.locator("#cad-portable").click();
  const filename=testInfo.outputPath("飞船设计器.html");
  await (await downloading).saveAs(filename);
  await page.context().setOffline(true);
  await page.goto(pathToFileURL(filename).href);
  await page.locator("#assemblyBtn").click();
  for (const unit of ["mm","m","in"]) {
    await page.locator("#cad-new").click();
    await page.locator("#cad-file").setInputFiles(resolve(files,"cube-units/cube-"+unit+".step"));
    await expect(page.locator("#cad-status")).toContainText("已导入 1",{timeout:15000});
    await expect(page.locator("#cad-dims")).toContainText("1 × 1 × 1 m");
  }
});
