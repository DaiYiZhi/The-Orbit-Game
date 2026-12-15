import { fileURLToPath } from "node:url";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { defineConfig } from "vite";
import vue from "@vitejs/plugin-vue";

const frontendDir = fileURLToPath(new URL("./", import.meta.url));
const buildDir = fileURLToPath(new URL("../../temp/build/frontend/", import.meta.url));
const cacheDir = fileURLToPath(new URL("../../temp/vite-cache/", import.meta.url));
const workerPath = "assets/shipyard/step-worker.js";
const standalonePath = "assets/shipyard/offline.html";

// Ship OCCT separately from both the launcher and the editor. Only STEP opens
// a worker. Keep the binary local and include both upstream licences offline.
function stepWorker() {
  const dist = dirname(createRequire(import.meta.url).resolve("occt-import-js"));
  const read = (file: string) => readFileSync(join(dist,file),"utf8");
  const license = read("license.occt-import-js.txt")+"\n"+read("license.occt.txt");
  const wasm = readFileSync(join(dist,"occt-import-js.wasm")).toString("base64");
  return [
    "/* occt-import-js 0.0.23 · https://github.com/kovacsv/occt-import-js · https://dev.opencascade.org/\n"+
      license.replaceAll("*/","* /")+"\n*/",
    read("occt-import-js.js"),
    'const binary = "' + wasm + '";',
    readFileSync(join(frontendDir,"src/shipyard/step-worker.js"),"utf8"),
  ].join("\n");
}

function portableDesigner(worker: string) {
  const asset = (name: string) => readFileSync(join(frontendDir,"public/assets/shipyard",name),"utf8");
  const scripts = [`<script id="step-source" type="text/plain">${worker.replace(/<\/script/gi,"<\\/script")}</script>`];
  return asset("index.html")
    .replace(/<link rel="stylesheet" href="([\w.-]+)">/g, (_,file) => "<style>"+asset(file)+"</style>")
    .replace(/<script defer src="([\w.-]+)"><\/script>/g, (_,file) => {
      scripts.push("<script>"+asset(file)+"</script>");
      return "";
    })
    .replace("</body>", () => scripts.join("\n")+"\n</body>");
}

export default defineConfig({
  root: frontendDir,
  cacheDir,
  plugins: [
    vue(),
    {
      name: "shipyard-open-cascade",
      configureServer(server) {
        server.middlewares.use("/static/"+workerPath, (_req,res) => {
          res.setHeader("Content-Type","text/javascript");
          res.end(stepWorker());
        });
        server.middlewares.use("/static/"+standalonePath, (_req,res) => {
          res.setHeader("Content-Type","text/html; charset=utf-8");
          res.end(portableDesigner(stepWorker()));
        });
      },
      generateBundle() {
        const worker=stepWorker();
        this.emitFile({type:"asset",fileName:workerPath,source:worker});
        this.emitFile({type:"asset",fileName:standalonePath,source:portableDesigner(worker)});
      },
    },
    {
      name: "normalize-html-line-endings",
      transformIndexHtml: {
        order: "pre",
        handler: (html) => html.replace(/\r\n?/g, "\n"),
      },
    },
  ],
  base: "/static/",
  build: {
    outDir: buildDir,
    emptyOutDir: true,
    assetsDir: "assets",
    rollupOptions: {
      input: {
        operator: fileURLToPath(new URL("./operator.html", import.meta.url)),
      },
    },
  },
});
