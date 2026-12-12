import { defineStore } from "pinia";
import { getBootstrap, normalizeProcess, normalizeProcesses, OperatorApiError, sendAction } from "../transport";
import {
  DEFAULT_OPERATOR_PLATFORM,
  type ActionResponse,
  type Availability,
  type EventEnvelope,
  type OperatorAction,
  type OperatorCapabilities,
  type OperatorPlatform,
  type ProcessSnapshot,
} from "../types";
import { useOperatorConfigStore } from "./config";

function capabilityFor(capabilities: OperatorCapabilities, action: OperatorAction): Availability {
  return capabilities.actions[action] || { available: true };
}

export const useOperatorRuntimeStore = defineStore("operatorRuntime", {
  state: () => ({
    processes: [] as ProcessSnapshot[],
    eventSeq: 0,
    socketState: "disconnected" as "connecting" | "connected" | "disconnected",
    loading: true,
    acting: "" as OperatorAction | "",
    safetyActing: "" as OperatorAction | "",
    message: "",
    error: "",
    platform: { ...DEFAULT_OPERATOR_PLATFORM },
    platformAdvertised: false,
    capabilities: { actions: {} } as OperatorCapabilities,
  }),
  getters: {
    process: (state) => (key: string) => state.processes.find((item) => item.key === key),
    canStop: (state) => (key: string) => {
      const process = state.processes.find((item) => item.key === key);
      return Boolean(process?.runId && ["starting", "ready", "running"].includes(process.state));
    },
    workflowRuns: (state) => (demo: boolean) => Object.fromEntries(state.processes
      .filter(p => p.runId && ["starting", "running", "ready", "stopping"].includes(p.state)
        && p.kind === (demo ? "workflow.demo." : "workflow.") + p.key)
      .map(p => [p.key, p.runId])),
    workflowRunning(): (demo: boolean) => boolean {
      return demo => Object.keys(this.workflowRuns(demo)).length > 0;
    },
    platformLabel: (state) => state.platform.environment === "wsl" ? `${state.platform.os.toUpperCase()} · WSL · ${state.platform.pathStyle.toUpperCase()}` : `${state.platform.os.toUpperCase()} · ${state.platform.pathStyle.toUpperCase()}`,
    actionReason: (state) => (action: OperatorAction): string => capabilityFor(state.capabilities, action).reason || "此操作在当前运行环境中不可用。",
    canExecute: (state) => (action: OperatorAction): boolean => capabilityFor(state.capabilities, action).available,
  },
  actions: {
    setProcesses(source: ProcessSnapshot[] | Record<string, ProcessSnapshot> | undefined) {
      this.processes = normalizeProcesses(source);
    },
    applyEnvironment(data: { platform?: OperatorPlatform; capabilities?: OperatorCapabilities }) {
      if (data.platform) {
        this.platform = { ...DEFAULT_OPERATOR_PLATFORM, ...data.platform };
        this.platformAdvertised = true;
      }
      if (data.capabilities) this.capabilities = data.capabilities;
    },
    async saveConfig() {
      const config = useOperatorConfigStore();
      const data = await config.save();
      if (!data) return false;
      this.applyEnvironment(data);
      this.setProcesses(data.processes);
      this.eventSeq = Math.max(this.eventSeq, data.eventSeq || 0);
      return true;
    },
    async bootstrap() {
      this.loading = true;
      this.error = "";
      try {
        const data = await getBootstrap();
        this.applyEnvironment(data);
        const config = useOperatorConfigStore();
        // Reconnect/gap recovery must never erase an in-progress form. Keep
        // the original revision as well, so a later save still receives the
        // server's normal revision-conflict protection instead of overwriting
        // another window's changes.
        if (config.hydrated && config.dirty) {
          if (data.revision !== config.revision) {
            config.error = "服务端配置已在其他窗口变化；当前未保存草稿已保留，请复制或重新载入后再提交。";
          }
        } else {
          config.hydrate(data);
        }
        this.setProcesses(data.processes);
        this.eventSeq = data.eventSeq || 0;
      } catch (error) {
        this.error = error instanceof Error ? error.message : String(error);
      } finally {
        this.loading = false;
      }
    },
    stopWorkflow(demo: boolean) {
      return this.execute(demo ? "workflow.stopPhysicsDemo" : "workflow.stopRealtime", { params: { runs: this.workflowRuns(demo) } });
    },
    async execute(action: OperatorAction, options: { runId?: string; params?: Record<string, unknown> } = {}): Promise<ActionResponse | null> {
      const safetyActions = new Set<OperatorAction>([
        "workflow.stopRealtime", "workflow.stopPhysicsDemo", "process.stopFlight",
        "process.stopGateway", "process.stopStreamer", "process.stopJolt", "process.stopJoltBuild", "ephemeris.stop",
        "system.stopAll", "system.shutdown",
      ]);
      const isSafetyAction = safetyActions.has(action);
      if ((isSafetyAction && this.safetyActing) || (!isSafetyAction && (this.acting || this.safetyActing))) return null;
      const availability = capabilityFor(this.capabilities, action);
      if (!availability.available) {
        this.error = availability.reason || "此操作在当前运行环境中不可用。";
        return null;
      }
      const config = useOperatorConfigStore();
      if (config.dirty && !isSafetyAction && action !== "workflow.startFlight") {
        const saved = await this.saveConfig();
        if (!saved) return null;
      }
      if (isSafetyAction) this.safetyActing = action;
      else this.acting = action;
      this.error = "";
      this.message = "";
      try {
        const stopSlots: Partial<Record<OperatorAction, string>> = {
          "process.stopFlight": "flight",
          "process.stopGateway": "gateway", "process.stopStreamer": "streamer", "process.stopJolt": "jolt",
          "process.stopJoltBuild": "jolt_build",
          "ephemeris.stop": "ephemeris",
        };
        const runId = options.runId || (stopSlots[action] ? this.process(stopSlots[action]!)?.runId : undefined);
        if (stopSlots[action] && !runId) {
          this.error = `${stopSlots[action]} 没有可停止的 active run`;
          return null;
        }
        // Flight starts independently of the simulation configuration. Keep unsaved edits local.
        const active = action === "workflow.startFlight" && config.dirty ? await getBootstrap() : null;
        const response = await sendAction({ action, configRevision: active?.revision ?? config.revision,
          previewHash: active?.previews.previewHash ?? config.preview.previewHash, runId, params: options.params });
        if (response.processes) this.setProcesses(response.processes);
        if (response.config && typeof response.revision === "number") config.applyServerUpdate({ revision: response.revision, config: response.config, previews: response.previews });
        this.message = response.message || `${action} 已提交`;
        return response;
      } catch (error) {
        if (error instanceof OperatorApiError) {
          const payload = (error.payload || {}) as {
            code?: string;
            message?: string;
            suggestedPort?: number;
            path?: string;
          };
          if (error.status === 409 && (payload.code === "revision_conflict" || payload.code === "preview_conflict")) {
            this.error = "配置或命令预览已变化，请重新载入后重试。";
          } else if (error.status === 409 && payload.code === "port_in_use" && payload.suggestedPort) {
            const field = payload.path ? `（${payload.path}）` : "";
            this.error = `端口已被占用${field}；建议改为 ${payload.suggestedPort}，保存后重试。`;
          } else if (error.status === 409 && (payload.code === "restart_required" || payload.code === "resource_conflict" || payload.code === "process_stopping")) {
            this.error = "对应组件已有不同命令运行或正在停止；请先停止并等待状态结束，再重新启动。";
          } else if (error.status === 409 && (payload.code === "run_conflict" || payload.code === "run_id_required")) {
            this.error = "目标 run 已变化或结束；请按当前进程状态重新操作。";
          } else {
            this.error = payload.message || error.message;
          }
        } else this.error = error instanceof Error ? error.message : String(error);
        return null;
      } finally {
        if (isSafetyAction) this.safetyActing = "";
        else this.acting = "";
      }
    },
    applyEvent(event: EventEnvelope) {
      this.eventSeq = Math.max(this.eventSeq, event.seq);
      const payload = event.payload as Record<string, unknown> | null;
      if (!payload) return;
      if (event.type === "processes" || event.type === "snapshot") {
        const source = (payload.processes || payload) as ProcessSnapshot[] | Record<string, ProcessSnapshot>;
        this.setProcesses(source);
      } else if (event.type === "process") {
        const item = normalizeProcess((payload.process || payload) as unknown as ProcessSnapshot);
        const index = this.processes.findIndex((process) => process.key === item.key);
        if (index >= 0) this.processes[index] = item;
        else this.processes.push(item);
      } else if (event.type === "message") {
        this.message = String(payload.message || "");
      }
    },
  },
});
