<template>
  <div class="op-page launch" data-testid="operator-run-page">
    <section class="op-card launch-hero">
      <svg viewBox="0 0 480 320" aria-hidden="true">
        <g transform="rotate(-32 270 160)" stroke="currentColor" fill="none">
          <ellipse cx="270" cy="160" rx="228" ry="94" opacity=".4"/>
          <ellipse cx="280" cy="160" rx="205" ry="70" stroke-dasharray="3 7" opacity=".7"/>
          <circle cx="310" cy="160" r="63" fill="var(--op-surface-2)" />
          <path d="M247 160a63 25 0 0 0 126 0 M258 125a55 18 0 0 0 104 0 M259 196a55 18 0 0 0 102 0" opacity=".45" />
          <circle cx="133.2" cy="84.8" r="6" fill="currentColor"/>
          <circle cx="133.2" cy="84.8" r="14" opacity=".5"/>
        </g>
      </svg>
      <div class="launch-copy">
        <p class="op-eyebrow">轨道飞行 &nbsp; / &nbsp; GODOT</p>
        <h1>The Orbit Game</h1>
        <p>打开飞行窗口，从月轨近距教学开始，或进入百船自由模拟。本机飞行可独立运行。</p>
        <div class="launch-actions">
          <button class="op-button op-button--primary" :disabled="!runtime.canExecute('workflow.startFlight') || busy || active"
            @click="runtime.execute('workflow.startFlight')">{{ starting ? "正在启动…" : active ? "窗口已打开" : "启动 Godot" }}</button>
          <button class="op-button" :disabled="!runtime.canStop('flight') || !!runtime.safetyActing" @click="runtime.execute('process.stopFlight')">关闭飞行界面</button>
          <a class="op-button" href="/static/assets/shipyard/index.html" target="_blank" rel="noopener">飞船设计器 ↗</a>
        </div>
        <p v-if="!runtime.canExecute('workflow.startFlight')" role="alert">{{ runtime.actionReason('workflow.startFlight') }}</p>
      </div>
    </section>
    <div class="launch-tools">
      <div>
        <ProcessCard process-key="flight" label="Godot 飞行窗口" short="FL" />
        <button class="op-button op-button--quiet" @click="ui.toggleLogs(true)">查看进程日志</button>
      </div>
      <div>
        <h2>共享实况 · {{ ready ? "可连接" : "按需启动" }}</h2>
        <p>{{ ready ? "在 Godot 主菜单选择「连接实况」。" : "设置轨道数据源、仿真时钟和服务端口。" }}</p>
        <button class="op-button" @click="ui.setRoute('simulation')">管理共享实况</button>
      </div>
      <div>
        <h2>星历与数据</h2>
        <p>管理 SPICE 星历，生成和安装标准 Rail。</p>
        <button class="op-button" @click="ui.setRoute('ephemeris')">管理星历</button>
      </div>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed } from "vue";
import ProcessCard from "../components/ProcessCard.vue";
import { useOperatorRuntimeStore } from "../stores/runtime";
import { useOperatorUiStore } from "../stores/ui";
const runtime = useOperatorRuntimeStore();
const ui = useOperatorUiStore();
const busy = computed(() => !!(runtime.acting || runtime.safetyActing));
const starting = computed(() => runtime.acting === "workflow.startFlight");
const active = computed(() => runtime.canStop("flight") || runtime.process("flight")?.state === "stopping");
const ready = computed(() => {
  const gateway = runtime.process("gateway");
  if (gateway?.state !== "ready") return false;
  if (gateway.kind === "gateway") return true;
  const streamer = runtime.process("streamer");
  const jolt = runtime.process("jolt");
  if (streamer?.state !== "ready") return false;
  if (gateway.kind === "workflow.demo.gateway") {
    return streamer.kind === "workflow.demo.streamer" && jolt?.kind === "workflow.demo.jolt" && jolt.state === "ready";
  }
  return streamer.kind === "workflow.streamer";
});
</script>

<style scoped>
.launch { width: min(1080px, 100%); padding-top: clamp(16px, 7vh, 86px); }
.launch-tools > div { border-radius: var(--op-radius); border: 1px solid var(--op-line); background: var(--op-surface); min-width: 0; }
.launch-hero { position: relative; overflow: hidden; padding: clamp(22px, 5vw, 64px); background: radial-gradient(ellipse at right, var(--tog-accent-soft), transparent 68%), var(--glass-tint-strong); }
.launch-hero svg { position: absolute; width: 52%; height: 100%; right: -2%; top: 0; color: var(--op-accent-strong); }
.launch-copy { max-width: min(440px, 54%); position: relative; }
.launch h1 { font-size: clamp(26px, 4.3vw, 52px); margin: 10px 0; letter-spacing: -.025em; line-height: 1.15; text-wrap: balance; }
.launch h2 { font-size: 16px; margin: 0; }
.launch p:not(.op-eyebrow) { color: var(--op-muted); line-height: 1.8; margin: 8px 0 16px; }
.launch-actions { display: flex; flex-wrap: wrap; gap: 10px; margin-top: 26px; }
.launch-actions .op-button { min-height: 42px; padding-inline: 16px; }
.launch-actions a { display: inline-flex; align-items: center; border: 1px solid var(--op-line); border-radius: var(--radius-control); text-decoration: none; }
.launch-tools { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(260px, 100%), 1fr)); gap: 12px; }
.launch-tools > div { display: flex; flex-direction: column; align-items: start; padding: 18px; gap: 8px; }
.launch-tools button { margin-top: auto; }
.launch-tools .op-process { width: 100%; }
@media (max-width: 660px) { .launch-copy { max-width: none; } .launch-hero svg { opacity: .19; width: 92%; } }
</style>
