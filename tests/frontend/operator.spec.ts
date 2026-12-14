import { expect, test, type Browser, type Page } from "../../src/frontend/test-support/playwright";
import {
  cloneConfig,
  EMPTY_CONFIG,
  normalizeConfig,
  type OperatorCapabilities,
  type OperatorConfig,
  type OperatorPlatform,
} from "../../src/frontend/src/operator/types";


test("portable defaults follow the installation, examples, data, and resource layout", () => {
  expect(EMPTY_CONFIG.gateway.replayPath).toBe("examples/replays/gateway_sample.jsonl");
  expect(EMPTY_CONFIG.streamer).toMatchObject({
    inputPath: "examples/inputs/many_body_100.bin",
    railsPath: "data/rails/solar_system_de440.trk",
    outputPath: "temp/ephemeris/outputs/rebound_jolt.jsonl",
  });
  expect(EMPTY_CONFIG.jolt).toMatchObject({
    binary: "bin/JoltConsumer",
    railsPath: "data/rails/solar_system_de440.trk",
  });
  expect(EMPTY_CONFIG.ephemeris).toMatchObject({
    tlsPath: "third_party/ephemeris/kernels/naif0012.tls",
    bodyConfigPath: "resources/ephemeris/body_constants.json",
    snapshotJsonPath: "temp/ephemeris/outputs/solar_system_de440.json",
    reboundOutputPath: "temp/ephemeris/outputs/solar_system_de440.bin",
    railsOutputPath: "temp/ephemeris/rails/solar_system_de440.trk",
    railInterpolation: "hermite-v1",
    sampleDtHours: String(120 / 3600),
  });
});

interface MockOperator {
  actions: Array<Record<string, unknown>>;
  authFrames: Array<Record<string, unknown>>;
  bootstrapCalls: number;
  previewCalls: number;
  saveCalls: number;
  sendEvent: (event: Record<string, unknown>) => void;
  updateServerTimeScale: (value: string) => void;
  rejectNextAction: (payload: Record<string, unknown>) => void;
}

const platform: OperatorPlatform = {
  os: "linux",
  environment: "wsl",
  pathStyle: "posix",
  executableSuffix: "",
};

const capabilities: OperatorCapabilities = {
  actions: {},
};

function commands() {
  return [
    { kind: "workflow.gateway", argv: ["python", "-m", "the_orbit_game.gateway"], cwd: "/workspace", display: "python -m the_orbit_game.gateway --listen 127.0.0.1:7777" },
    { kind: "workflow.streamer", argv: ["python", "-m", "the_orbit_game.streams.rebound"], cwd: "/workspace", display: "python -m the_orbit_game.streams.rebound --mode tcp --port 7777" },
    { kind: "workflow.demo.jolt", argv: ["/workspace/bin/JoltConsumer"], cwd: "/workspace", display: "/workspace/bin/JoltConsumer --port 7780" },
    { kind: "workflow.demo.gateway", argv: ["python", "-m", "the_orbit_game.gateway"], cwd: "/workspace", display: "python -m the_orbit_game.gateway --listen 127.0.0.1:7777 --port 8788" },
    { kind: "workflow.demo.streamer", argv: ["python", "-m", "the_orbit_game.streams.rebound"], cwd: "/workspace", display: "python -m the_orbit_game.streams.rebound --mode tcp --port 7777 --control-port 7778 --jolt-port 7780" },
    { kind: "gateway", argv: ["python", "-m", "the_orbit_game.gateway"], cwd: "/workspace", display: "python -m the_orbit_game.gateway --listen 127.0.0.1:7777" },
    { kind: "streamer", argv: ["python", "-m", "the_orbit_game.streams.rebound"], cwd: "/workspace", display: "python -m the_orbit_game.streams.rebound --mode tcp --port 7777" },
    { kind: "jolt", argv: ["/workspace/bin/JoltConsumer"], cwd: "/workspace", display: "/workspace/bin/JoltConsumer --rails data/rails/solar_system_de440.trk" },
    { kind: "ephemeris", argv: ["python", "tools/ephemeris/create_solar_system_from_spice.py"], cwd: "/workspace", display: "python tools/ephemeris/create_solar_system_from_spice.py" },
  ];
}

function backendConfig(): OperatorConfig {
  const config = cloneConfig(EMPTY_CONFIG);
  // The Python API is allowed to serialize numeric editor values as numbers.
  (config.runtime as unknown as Record<string, unknown>).timeScale = 2;
  (config.runtime as unknown as Record<string, unknown>).outputFps = 24;
  (config.gateway as unknown as Record<string, unknown>).port = 9099;
  config.gateway.replayPath = "/workspace/fixtures/original.jsonl";
  config.jolt.binary = "/workspace/bin/JoltConsumer";
  return config;
}

async function installOperatorMock(page: Page): Promise<MockOperator> {
  const state: MockOperator = {
    actions: [], authFrames: [], bootstrapCalls: 0, previewCalls: 0, saveCalls: 0,
    sendEvent: () => undefined,
    updateServerTimeScale: () => undefined,
    rejectNextAction: () => undefined,
  };
  let revision = 7;
  let eventSeq = 11;
  let config = backendConfig();
  let nextActionError: Record<string, unknown> | null = null;
  state.rejectNextAction = (payload) => { nextActionError = payload; };
  const processes = {
    flight: { key: "flight", state: "stopped" },
    gateway: { key: "gateway", state: "running", runId: "gateway-run-1", pid: 4100, activeConfigRevision: 7 },
    streamer: { key: "streamer", state: "stopped" },
    jolt: { key: "jolt", state: "stopped" },
    jolt_build: { key: "jolt_build", state: "running", runId: "build-run-1", pid: 4200 },
    ephemeris: { key: "ephemeris", state: "stopped" },
  };
  const previews = () => ({ commands: commands(), previewHash: `preview-${revision}`, issues: [] });

  await page.routeWebSocket(/\/api\/operator\/v1\/events$/, (socket) => {
    state.sendEvent = (event) => {
      eventSeq = Math.max(eventSeq, Number(event.seq || 0));
      socket.send(JSON.stringify(event));
    };
    state.updateServerTimeScale = (value) => {
      const next = cloneConfig(config);
      next.runtime.timeScale = value;
      config = next;
      revision += 1;
    };
    socket.onMessage((raw) => {
      const frame = JSON.parse(typeof raw === "string" ? raw : raw.toString("utf8")) as Record<string, unknown>;
      state.authFrames.push(frame);
      if (frame.type === "auth") {
        state.sendEvent({ type: "log", seq: 12, payload: { seq: 12, slot: "gateway", line: "event stream online" } });
      }
    });
  });

  await page.route(/\/api\/operator\/v1\//, async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname;
    const token = request.headers()["x-the-orbit-game-operator-token"];
    if (token !== "playwright-token") {
      await route.fulfill({ status: 401, json: { error: "missing auth token" } });
      return;
    }
    if (path.endsWith("/bootstrap")) {
      state.bootstrapCalls += 1;
      await route.fulfill({ json: { schemaVersion: 4, revision, config, previews: previews(), processes, eventSeq, authHeader: "X-The-Orbit-Game-Operator-Token", platform, capabilities } });
      return;
    }
    if (path.endsWith("/preview")) {
      state.previewCalls += 1;
      const body = request.postDataJSON() as { config: OperatorConfig };
      const issues = body.config.gateway.listenPort === ""
        ? [{ path: "gateway.listenPort", code: "required", message: "Port is required" }]
        : body.config.gateway.port === "abc"
          ? [{ path: "gateway.port", code: "integer", message: "Port must be an integer" }]
          : [];
      const normalized = cloneConfig(body.config);
      if (body.config.gateway.port === "abc") normalized.gateway.port = "8788";
      normalized.ephemeris.bspPaths = normalized.ephemeris.bspPaths.filter(Boolean);
      await route.fulfill({ json: { config: normalized, commands: commands(), previewHash: `draft-${state.previewCalls}`, issues } });
      return;
    }
    if (path.endsWith("/config") && request.method() === "PUT") {
      state.saveCalls += 1;
      const body = request.postDataJSON() as { config: OperatorConfig };
      config = body.config;
      revision += 1;
      await route.fulfill({ json: { schemaVersion: 4, revision, config, previews: previews(), processes, eventSeq: 12, platform, capabilities } });
      return;
    }
    if (path.endsWith("/actions")) {
      const body = request.postDataJSON() as Record<string, unknown>;
      state.actions.push(body);
      if (nextActionError) {
        const payload = nextActionError;
        nextActionError = null;
        await route.fulfill({ status: 409, json: payload });
        return;
      }
      await route.fulfill({ json: { ok: true, action: body.action, processes, message: "accepted" } });
      return;
    }
    if (path.endsWith("/logs")) {
      await route.fulfill({ json: { entries: [{ seq: 3, timestamp: "2026-07-14T04:00:00Z", slot: "gateway", runId: "gateway-run-1", line: "bootstrap line" }], nextSeq: 3, dropped: 0 } });
      return;
    }
    await route.fulfill({ status: 404, json: { error: `unhandled ${path}` } });
  });
  return state;
}

async function openOperator(page: Page): Promise<MockOperator> {
  const mock = await installOperatorMock(page);
  await page.goto("/static/operator.html#token=playwright-token");
  await expect(page.getByTestId("operator-run-page")).toBeVisible();
  await expect.poll(() => mock.authFrames.length).toBeGreaterThan(0);
  return mock;
}

test("shipyard opens independently of Godot and the authenticated launcher", async ({ page }) => {
  const mock = await openOperator(page);
  const opened = page.waitForEvent("popup");
  await page.getByRole("link", { name: /飞船设计器/ }).click();
  const designer = await opened;
  await expect(designer).toHaveURL(/\/static\/assets\/shipyard\/index\.html$/);
  await expect(designer.locator("#tree .part")).toHaveCount(8);
  expect(await designer.evaluate(() => window.opener)).toBeNull();
  expect(mock.actions).toEqual([]);
});

test("flight window starts without saving a configuration draft", async ({ page }) => {
  const mock = await openOperator(page);
  await expect(page).toHaveTitle("The Orbit Game · 启动器");
  await expect(page.getByTestId("operator-header").getByRole("link")).toContainText("The Orbit Game");
  await expect(page.getByRole("heading", { name: "The Orbit Game", exact: true })).toBeVisible();
  await expect(page.getByTestId("operator-preview")).toHaveCount(0);
  await page.getByRole("button", { name: "管理共享实况" }).click();
  await page.getByLabel("Time scale", { exact: true }).fill("4");
  await page.getByRole("button", { name: "启动", exact: true }).click();
  await page.getByRole("button", { name: "启动 Godot" }).click();
  await expect.poll(() => mock.actions.length).toBe(1);
  expect(mock.actions[0]).toMatchObject({ action: "workflow.startFlight", previewHash: "preview-7" });
  expect(mock.saveCalls).toBe(0);
  await expect(page.getByRole("button", { name: "关闭飞行界面" })).toBeDisabled();
  await expect(page.getByRole("button", { name: "启动物理演示" })).toHaveCount(0);
});

test("hydrates WSL values, previews once per edit, accepts manual paths, and preserves stop runId", async ({ page }, testInfo) => {
  const mock = await openOperator(page);
  await expect(page.getByTestId("operator-platform")).toContainText("LINUX · WSL · POSIX");
  await page.getByRole("button", { name: "管理共享实况" }).click();
  await expect(page.getByLabel("Time scale", { exact: true })).toHaveValue("2");
  await expect(page.locator(".op-process").filter({ hasText: "实况网关" })).toContainText("PID 4100");
  await page.waitForTimeout(700);
  expect(mock.previewCalls).toBe(0);

  await page.getByLabel("Time scale", { exact: true }).fill("4");
  await expect(page.locator(".op-notice--warning")).toBeVisible();
  await expect.poll(() => mock.previewCalls).toBe(1);
  await expect(page.getByTestId("operator-preview")).toContainText("python -m the_orbit_game.gateway");
  await page.waitForTimeout(800);
  expect(mock.previewCalls).toBe(1);
  await page.screenshot({ path: testInfo.outputPath("operator-run.png"), fullPage: false });

  await page.getByRole("button", { name: "组件", exact: true }).click();
  await expect(page.getByTestId("operator-components-page")).toBeVisible();
  await expect(page.getByLabel("WebSocket 端口", { exact: true })).toHaveValue("9099");
  await page.getByRole("button", { name: "回放 JSONL", exact: true }).click();
  const replay = page.getByLabel("Replay JSONL", { exact: true });
  await expect(page.getByRole("button", { name: "浏览", exact: true })).toHaveCount(0);
  await expect(page.getByText(/也接受绝对 WSL POSIX 路径/).first()).toBeVisible();
  await replay.fill("/workspace/fixtures/星历 1.jsonl");
  await expect(replay).toHaveValue("/workspace/fixtures/星历 1.jsonl");

  const savesBeforeStop = mock.saveCalls;
  await page.getByRole("button", { name: "停止实况网关", exact: true }).click();
  await expect.poll(() => mock.actions.some((action) => action.action === "process.stopGateway")).toBe(true);
  const stop = mock.actions.find((action) => action.action === "process.stopGateway");
  expect(stop?.runId).toBe("gateway-run-1");
  expect(mock.saveCalls).toBe(savesBeforeStop);

  await page.getByRole("button", { name: "Jolt", exact: true }).click();
  await page.getByRole("button", { name: "停止构建", exact: true }).click();
  await expect.poll(() => mock.actions.some((action) => action.action === "process.stopJoltBuild")).toBe(true);
  expect(mock.actions.find((action) => action.action === "process.stopJoltBuild")?.runId).toBe("build-run-1");

  await page.getByRole("button", { name: /^日志/ }).click();
  const drawer = page.getByTestId("operator-log-drawer");
  await expect(drawer).toContainText("bootstrap line");
  await expect(drawer).toContainText("event stream online");
  await expect(drawer).toContainText("gateway");
});

test("physics demo shares one simulation with Godot and stops only its own processes", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "管理共享实况" }).click();
  await page.getByText("Jolt 联动物理演示").click();
  const boundary = page.getByTestId("operator-demo-boundary");
  await expect(boundary).toContainText("Godot 主菜单");
  await expect(boundary).toContainText("Jolt 日志");
  await page.getByRole("button", { name: "启动物理演示", exact: true }).click();
  await expect(page.locator(".op-header__message")).toHaveText("accepted");
  expect(mock.actions[0].action).toBe("workflow.startPhysicsDemo");
  mock.sendEvent({ type: "processes", seq: 13, payload: { processes: {
    flight: { key: "flight", kind: "flight", state: "ready", runId: "pilot" },
    gateway: { key: "gateway", kind: "workflow.demo.gateway", state: "ready", runId: "data" },
    streamer: { key: "streamer", kind: "workflow.demo.streamer", state: "ready", runId: "producer" },
    jolt: { key: "jolt", kind: "workflow.demo.jolt", state: "ready", runId: "contacts" },
  } } });
  await page.getByRole("button", { name: "停止物理演示" }).click();
  await expect.poll(() => mock.actions.length).toBe(2);
  expect(mock.actions[1].action).toBe("workflow.stopPhysicsDemo");
  expect(mock.actions[1].params).toEqual({ runs: { gateway: "data", streamer: "producer", jolt: "contacts" } });
});

test("stopping shared flight data targets the observed service runs only", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "管理共享实况" }).click();
  mock.sendEvent({ type: "processes", seq: 13, payload: { processes: {
    flight: { key: "flight", kind: "flight", state: "ready", runId: "pilot" },
    gateway: { key: "gateway", kind: "workflow.gateway", state: "ready", runId: "data" },
    streamer: { key: "streamer", kind: "workflow.streamer", state: "ready", runId: "producer" },
  } } });
  await page.getByRole("button", { name: "停止共享实况" }).click();
  await expect.poll(() => mock.actions.length).toBe(1);
  expect(mock.actions[0].action).toBe("workflow.stopRealtime");
  expect(mock.actions[0].params).toEqual({ runs: { gateway: "data", streamer: "producer" } });
});

test("stop-workload and close controls expose different ownership scopes", async ({ page }) => {
  const mock = await openOperator(page);
  const stopWorkload = page.getByRole("button", { name: "停止运行组件", exact: true });
  await expect(stopWorkload).toHaveAttribute("title", /保留 Operator/);
  await expect(page.getByRole("button", { name: "关闭", exact: true })).toHaveAttribute("title", /关闭本地 Operator/);

  await stopWorkload.click();
  await expect.poll(() => mock.actions.some((action) => action.action === "system.stopAll")).toBe(true);
  expect(mock.actions.some((action) => action.action === "system.shutdown")).toBe(false);
});

test("component fields follow source, output, and future backend modes", async ({ page }) => {
  await openOperator(page);
  await page.getByRole("button", { name: "管理共享实况" }).click();
  await page.getByLabel("轨道来源", {exact:true}).selectOption("sim_core");
  await page.getByLabel("加载标准 Rail 星历（太阳系）").check();
  await page.getByLabel("仿真航天器数量").fill("0");
  await page.getByRole("button", { name: "组件", exact: true }).click();
  const source = page.getByLabel("Source", { exact: true });
  await expect(page.getByLabel("加载标准 Rail 星历（太阳系）")).toBeChecked();
  await expect(page.getByLabel("仿真航天器数量")).toHaveValue("0");
  await expect(page.getByLabel("标准 Rail 输入（data/rails）", {exact:true})).toBeVisible();
  await page.getByLabel("加载标准 Rail 星历（太阳系）").uncheck();
  await expect(page.getByLabel("标准 Rail 输入（data/rails）", {exact:true})).toHaveCount(0);
  await source.selectOption("rails");
  await expect(page.getByLabel("标准 Rail 输入（data/rails）", { exact: true })).toHaveValue("data/rails/solar_system_de440.trk");
  await expect(page.getByLabel("Dynamic backend", { exact: true })).toBeVisible();
  await expect(page.getByLabel("Integrator", { exact: true })).toHaveCount(0);

  await page.getByLabel("Output mode", { exact: true }).selectOption("file");
  await expect(page.getByLabel("JSONL output", { exact: true })).toBeVisible();
  await expect(page.getByLabel("Output host", { exact: true })).toHaveCount(0);

  await source.selectOption("rebound");
  await page.getByRole("button", { name: /Future trail prediction/ }).click();
  await page.getByLabel("Input units", { exact: true }).selectOption("km");
  await expect(page.getByLabel("Input units", { exact: true })).toHaveValue("km");
  await expect(page.getByLabel("Future workers", { exact: true })).toHaveCount(0);
  await source.selectOption("rails");
  await expect(page.getByLabel("Future workers", { exact: true })).toHaveValue("1");
});

test("rail lifecycle copy distinguishes generated candidates from the canonical input", async ({ page }) => {
  await openOperator(page);
  await page.getByRole("button", { name: "星历", exact: true }).click();
  const rootBoundary = page.getByTestId("ephemeris-root-boundary");
  await expect(rootBoundary).toContainText("third_party/ephemeris/... → EphemerisRoot");
  await expect(rootBoundary).toContainText("temp/ephemeris/... → TempRoot");
  await expect(rootBoundary).toContainText("data/rails/... → DataRoot");
  await expect(rootBoundary).toContainText("build 不会把 raw kernel 复制到 DataRoot");
  await expect(page.getByRole("button", { name: "将 keys 设为转换输入", exact: true })).toBeVisible();
  const bspField = page.locator(".op-field").filter({ hasText: "BSP / SPK files" });
  await expect(bspField).toContainText("推荐使用 third_party/...、temp/...、data/... 等逻辑路径");
  await expect(bspField).toContainText("也接受绝对 WSL POSIX 路径");
  await expect(page.getByText("临时生成输出（temp/ephemeris）", { exact: true })).toBeVisible();
  await expect(page.getByLabel("临时 Rail 候选", { exact: true })).toHaveValue("temp/ephemeris/rails/solar_system_de440.trk");
  await expect(page.getByLabel("Rail 插值", { exact: true })).toHaveValue("hermite-v1");
  await page.getByLabel("Rail 插值", { exact: true }).selectOption("linear-v1");
  await page.getByLabel("Sample dt (hours)", { exact: true }).fill("1");
  await page.getByRole("button", { name: "使用 120 秒 Hermite 参数" }).click();
  await expect(page.getByLabel("Rail 插值", { exact: true })).toHaveValue("hermite-v1");
  await expect(page.getByLabel("Sample dt (hours)", { exact: true })).toHaveValue(String(120 / 3600));
  await expect(page.getByRole("button", { name: "将临时 REBOUND 设为当前输入", exact: true })).toHaveAttribute("title", "只更新 Streamer 输入路径，不会复制到 DataRoot");
  await expect(page.getByRole("button", { name: "提升生成 Rail 为标准输入", exact: true })).toBeVisible();

  await page.getByRole("button", { name: "Jolt", exact: true }).click();
  await expect(page.getByRole("button", { name: "标准 Rail 直读", exact: true })).toBeVisible();
  await expect(page.getByLabel("标准 Rail 输入（data/rails）", { exact: true })).toHaveValue("data/rails/solar_system_de440.trk");
});

test("preview validation preserves invalid text and intentionally blank path rows", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "组件", exact: true }).click();
  const port = page.getByLabel("WebSocket 端口", { exact: true });
  await port.fill("abc");
  await expect.poll(() => mock.previewCalls).toBe(1);
  await page.waitForTimeout(500);
  await expect(port).toHaveValue("abc");
  await expect(page.getByText("Port must be an integer", { exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: "启动实况网关", exact: true })).toBeDisabled();

  await page.getByRole("button", { name: "星历", exact: true }).click();
  const bspField = page.locator(".op-field").filter({ hasText: "BSP / SPK files" });
  const rowsBefore = await bspField.locator(".op-path-item").count();
  await bspField.getByRole("button", { name: "手工添加", exact: true }).click();
  await expect(bspField.locator(".op-path-item")).toHaveCount(rowsBefore + 1);
  await page.waitForTimeout(700);
  await expect(bspField.locator(".op-path-item")).toHaveCount(rowsBefore + 1);
  const row = bspField.locator(".op-path-item").last();
  const path = row.getByRole("textbox");
  await path.pressSequentially("data/test.bsp");
  await expect(path).toHaveValue("data/test.bsp");
  await row.getByRole("button", { name: "移除 data/test.bsp" }).click();
  await expect(bspField.locator(".op-path-item")).toHaveCount(rowsBefore);
});

test("reload keeps the shared simulation page and its authenticated session", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "管理共享实况" }).click();
  await expect(page).toHaveURL(/#simulation$/);
  await page.reload();
  await expect(page.getByTestId("operator-simulation-page")).toBeVisible();
  await expect.poll(() => mock.bootstrapCalls).toBe(2);
  await page.getByRole("button", { name: "启动共享实况", exact: true }).click();
  await expect.poll(() => mock.actions.length).toBe(1);
  expect(mock.actions[0]).toMatchObject({ action: "workflow.startRealtime", configRevision: 7, previewHash: "preview-7" });
});

test("a JSONL replay starts the standalone gateway with its saved WebSocket settings", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "组件", exact: true }).click();
  await page.getByRole("button", { name: "监听 TCP" }).click();
  await page.getByLabel("Runtime control targets", { exact: true }).fill("127.0.0.1:7778, 127.0.0.1:7779");
  await page.getByRole("button", { name: "回放 JSONL" }).click();
  await page.getByLabel("WebSocket 端口", { exact: true }).fill("8791");
  await expect(page.getByLabel("Runtime control targets", { exact: true })).toHaveCount(0);
  const save = page.waitForRequest(request => request.url().endsWith("/config") && request.method() === "PUT");
  await page.getByRole("button", { name: "启动实况网关", exact: true }).click();
  const config = (await save).postDataJSON().config;
  expect(config.gateway).toMatchObject({
    source: "replay", port: "8791", replayPath: "/workspace/fixtures/original.jsonl",
    controlTargets: ["127.0.0.1:7778", "127.0.0.1:7779"],
  });
  await expect.poll(() => mock.actions.length).toBe(1);
  expect(mock.actions[0]).toMatchObject({ action: "process.startGateway", configRevision: 8, previewHash: "preview-8" });
});

test("launcher tracks live readiness and closes only the current Godot run", async ({ page }) => {
  const mock = await openOperator(page);
  const status = page.getByRole("heading", { name: /共享实况/ });
  await expect(status).toContainText("按需启动");
  mock.sendEvent({ type: "processes", seq: 13, payload: { processes: {
    flight: { key: "flight", state: "ready", runId: "pilot" },
    gateway: { key: "gateway", kind: "workflow.gateway", state: "ready", runId: "data" },
    streamer: { key: "streamer", kind: "workflow.streamer", state: "ready", runId: "producer" },
  } } });
  await expect(status).toContainText("可连接");
  await expect(page.getByRole("button", { name: "窗口已打开" })).toBeDisabled();
  await page.getByRole("button", { name: "关闭飞行界面" }).click();
  await expect.poll(() => mock.actions.length).toBe(1);
  expect(mock.actions[0]).toMatchObject({ action: "process.stopFlight", runId: "pilot" });
});

test("action conflicts retain actionable backend details", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "组件", exact: true }).click();
  mock.rejectNextAction({ code: "port_in_use", message: "127.0.0.1:7777 is already in use", path: "streamer.port", suggestedPort: 7778 });
  await page.getByRole("button", { name: "启动 Streamer", exact: true }).click();
  await expect(page.locator(".op-header__message--error")).toContainText("7778");
  await expect(page.locator(".op-header__message--error")).toContainText("streamer.port");
});

test("snapshot recovery syncs clean state without erasing a dirty draft", async ({ page }) => {
  const mock = await openOperator(page);
  await page.getByRole("button", { name: "管理共享实况" }).click();
  const timeScale = page.getByLabel("Time scale", { exact: true });

  mock.updateServerTimeScale("5");
  mock.sendEvent({ type: "snapshot", seq: 13, payload: { processes: {} } });
  await expect.poll(() => mock.bootstrapCalls).toBe(2);
  await expect(timeScale).toHaveValue("5");

  await timeScale.fill("4");
  await expect.poll(() => mock.previewCalls).toBe(1);
  mock.updateServerTimeScale("6");
  mock.sendEvent({ type: "snapshot", seq: 14, payload: { processes: {} } });
  await expect.poll(() => mock.bootstrapCalls).toBe(3);
  await expect(timeScale).toHaveValue("4");
  await expect(page.locator(".op-header__message--error")).toContainText("草稿已保留");
});

test("responsive DPR matrix never creates page-level horizontal overflow", async ({ browser }: { browser: Browser }) => {
  test.setTimeout(90_000);
  const cases = [
    { width: 1920, height: 1080, dpr: 1 }, { width: 1366, height: 768, dpr: 1.25 },
    { width: 980, height: 720, dpr: 1.75 }, { width: 620, height: 420, dpr: 1.75 },
    { width: 1024, height: 768, dpr: 2 }, { width: 768, height: 1024, dpr: 2 },
    { width: 342, height: 192, dpr: 4 },
  ];
  for (const item of cases) {
    const context = await browser.newContext({ viewport: { width: item.width, height: item.height }, deviceScaleFactor: item.dpr, reducedMotion: "reduce" });
    const page = await context.newPage();
    await openOperator(page);
    const metrics = await page.evaluate(() => ({
      dpr: window.devicePixelRatio,
      documentWidth: document.documentElement.scrollWidth,
      viewportWidth: document.documentElement.clientWidth,
      shellWidth: document.querySelector<HTMLElement>(".op-shell")?.getBoundingClientRect().width || 0,
      mainHeight: document.querySelector<HTMLElement>(".op-main")?.getBoundingClientRect().height || 0,
    }));
    expect(metrics.dpr).toBe(item.dpr);
    expect(metrics.documentWidth).toBe(metrics.viewportWidth);
    expect(metrics.shellWidth).toBeLessThanOrEqual(metrics.viewportWidth);
    expect(metrics.mainHeight).toBeGreaterThan(20);
    await context.close();
  }
});

test("native v4 config and navigation have no external maneuver service", async ({ page }) => {
  const normalized = normalizeConfig(backendConfig());
  expect(normalized.streamer.future).not.toHaveProperty("backend");
  expect(normalized.streamer.inputUnits).toBe("auto");
  expect(normalized).not.toHaveProperty("gmat");
  await openOperator(page);
  await expect(page.getByRole("button", { name: "GMAT", exact: true })).toHaveCount(0);
});
test("the launcher imports appearance preferences without replacing newer values or tokens", async ({ page }) => {
  await page.addInitScript(() => {
    localStorage.setItem("cde2.theme", "light");
    localStorage.setItem("cde2.glassOpacity", "40");
    localStorage.setItem("the_orbit_game.glassOpacity", "30");
    localStorage.setItem("cde2.operator.authToken.v1", "must-not-migrate");
  });
  await openOperator(page);
  await expect(page.locator("html")).toHaveAttribute("data-theme", "light");
  expect(await page.evaluate(() => [
    localStorage.getItem("the_orbit_game.theme"),
    localStorage.getItem("the_orbit_game.glassOpacity"),
    localStorage.getItem("the_orbit_game.operator.authToken.v1"),
  ])).toEqual(["light", "30", null]);
  await page.getByTestId("theme-toggle").getByRole("button", { name: "Dark", exact: true }).click();
  await page.reload();
  await expect(page.locator("html")).toHaveAttribute("data-theme", "dark");
});

test("appearance toggle switches theme and solid surfaces and persists across reload", async ({ page }) => {
  await openOperator(page);
  const html = page.locator("html");
  await expect(html).toHaveAttribute("data-theme", "dark");
  await expect.poll(() => page.evaluate(() => getComputedStyle(document.documentElement).colorScheme)).toBe("dark");
  const themes = page.getByTestId("theme-toggle");
  await themes.getByRole("button", { name: "Light", exact: true }).click();
  await expect(html).toHaveAttribute("data-theme", "light");
  await expect.poll(() => page.evaluate(() => getComputedStyle(document.documentElement).colorScheme)).toBe("light");
  await page.getByTestId("transparency-toggle").click();
  await expect(html).toHaveAttribute("data-transparency", "reduced");
  await expect.poll(() => page.locator(".op-card").first().evaluate((card) => getComputedStyle(card).backdropFilter)).toBe("none");
  await page.reload();
  await expect(page.getByTestId("operator-run-page")).toBeVisible();
  await expect(html).toHaveAttribute("data-theme", "light");
  await expect(html).toHaveAttribute("data-transparency", "reduced");
  await expect(themes.getByRole("button", { name: "Light", exact: true })).toHaveAttribute("aria-pressed", "true");
});
