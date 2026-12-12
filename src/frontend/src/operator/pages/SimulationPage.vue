<template>
  <div class="op-page" data-testid="operator-simulation-page">
    <div class="op-page__intro">
      <div><p class="op-eyebrow">LIVE SIMULATION</p><h1>共享实况</h1><p>启动数据服务后，在 Godot 主菜单选择「连接实况」。</p></div>
      <span class="op-revision">配置 r{{ config.revision }}</span>
    </div>

    <section class="op-process-grid" aria-label="主要进程状态">
      <ProcessCard process-key="gateway" label="实况网关" short="GW" />
      <ProcessCard process-key="streamer" label="仿真数据流" short="SIM" />
      <ProcessCard process-key="jolt" label="JoltConsumer" short="JO" />
    </section>

    <div v-if="config.dirty" class="op-notice op-notice--warning" role="status">
      <strong>草稿有变更</strong><span>正在运行的进程继续使用其 active config；下次启动才会采用当前草稿。</span>
    </div>

    <SectionCard title="实时数据链" description="选择 REBOUND、星历 Rail 或 sim_core 轨道星座。">
      <div class="op-form-grid">
        <TextField v-model="draft.streamer.source" label="轨道来源" path="streamer.source" :options="[{ value: 'rebound', label: 'REBOUND 动态积分' }, { value: 'rails', label: 'CDE2TRK1 标准 Rail' }, { value: 'sim_core', label: 'sim_core 轨道星座' }]" />
        <TextField :hint="PATH_HINT" v-if="draft.streamer.source === 'rebound'" v-model="draft.streamer.inputPath" label="REBOUND input" path="streamer.inputPath" />
        <TextField :hint="PATH_HINT" v-else-if="draft.streamer.source === 'rails'" v-model="draft.streamer.railsPath" label="标准 Rail 输入（data/rails）" path="streamer.railsPath" />
        <template v-else>
          <label class="op-toggle"><input v-model="draft.streamer.simUseRails" type="checkbox"><span>加载标准 Rail 星历（太阳系）</span></label>
          <TextField :hint="PATH_HINT" v-if="draft.streamer.simUseRails" v-model="draft.streamer.railsPath" label="标准 Rail 输入（data/rails）" path="streamer.railsPath" />
          <TextField v-model="draft.streamer.simEntities" label="仿真航天器数量" path="streamer.simEntities" numeric />
          <TextField v-model="draft.streamer.displayLimit" label="显示名册上限（含天体）" path="streamer.displayLimit" numeric />
        </template>
        <TextField v-model="draft.gateway.listenHost" label="数据监听地址" path="gateway.listenHost" />
        <TextField v-model="draft.gateway.listenPort" label="数据端口" path="gateway.listenPort" numeric />
      </div>
      <template #footer>
        <button type="button" class="op-button op-button--primary" :disabled="!config.canRun || Boolean(runtime.acting)" @click="run('workflow.startRealtime')">{{ runtime.acting === "workflow.startRealtime" ? "启动中…" : "启动共享实况" }}</button>
        <button type="button" class="op-button op-button--danger" :disabled="Boolean(runtime.safetyActing) || !runtime.workflowRunning(false)" title="仅停止这组共享实况进程" @click="runtime.stopWorkflow(false)">停止共享实况</button>
      </template>
    </SectionCard>

    <SectionCard title="运行时钟" description="同步调整 rail/streamer 时间倍率、输出频率与暂停状态。">
      <div class="op-form-grid op-form-grid--three">
        <TextField v-model="draft.runtime.timeScale" label="Time scale" path="runtime.timeScale" hint="每秒墙钟时间对应的模拟秒数" numeric />
        <TextField v-model="draft.runtime.outputFps" label="Output FPS" path="runtime.outputFps" numeric />
        <label class="op-toggle"><input v-model="draft.runtime.paused" type="checkbox"><span><strong>暂停模拟</strong><small>命令仍会保留当前 time scale</small></span></label>
      </div>
      <template #footer><button type="button" class="op-button" :disabled="Boolean(runtime.acting)" @click="run('runtime.applyTiming')">应用到运行时</button></template>
    </SectionCard>

    <section class="op-advanced">
      <button type="button" class="op-advanced__toggle" :aria-expanded="Boolean(ui.advanced.run)" @click="ui.toggleAdvanced('run')">
        <span><strong>高级运行设置</strong><small>时间范围、控制端口与 WebSocket 端口</small></span><b>{{ ui.advanced.run ? "−" : "+" }}</b>
      </button>
      <div v-if="ui.advanced.run" class="op-advanced__body op-form-grid op-form-grid--three">
        <TextField v-model="draft.streamer.tEnd" label="End time (s)" path="streamer.tEnd" numeric />
        <TextField v-model="draft.streamer.dtOut" :label="draft.streamer.source === 'sim_core' ? 'Physics step (s)' : 'Output interval (s)'" path="streamer.dtOut" numeric />
        <TextField v-model="draft.gateway.port" label="WebSocket 端口" path="gateway.port" numeric />
        <TextField v-model="draft.streamer.controlHost" label="Control host" path="streamer.controlHost" />
        <TextField v-model="draft.streamer.controlPort" label="Control port" path="streamer.controlPort" numeric />
        <label class="op-toggle"><input v-model="draft.streamer.realtime" type="checkbox"><span><strong>Realtime pacing</strong><small>跟随墙钟时间输出</small></span></label>
      </div>
    </section>
    <details class="op-advanced">
      <summary style="cursor: pointer; padding: 14px">Jolt 联动物理演示</summary>
      <SectionCard title="物理演示" description="由同一份 REBOUND 实况驱动 Godot 和 Jolt。" accent>
        <div class="op-notice" data-testid="operator-demo-boundary">
          <strong>碰撞与画面共享仿真状态</strong>
          <span>启动后，在 Godot 主菜单选择「连接实况」。Jolt 同时接收新建飞船和已执行机动的物理采样，可在 Jolt 日志中查看接触事件。</span>
        </div>
        <template #footer>
          <button type="button" class="op-button op-button--primary" :disabled="!config.canRun || Boolean(runtime.acting)" @click="run('workflow.startPhysicsDemo')">{{ runtime.acting === "workflow.startPhysicsDemo" ? "编排中…" : "启动物理演示" }}</button>
          <button type="button" class="op-button op-button--danger" :disabled="Boolean(runtime.safetyActing) || !runtime.workflowRunning(true)" title="仅停止演示进程" @click="runtime.stopWorkflow(true)">停止物理演示</button>
        </template>
      </SectionCard>
    </details>
  </div>
</template>

<script setup lang="ts">
import { storeToRefs } from "pinia";
import ProcessCard from "../components/ProcessCard.vue";
import SectionCard from "../components/SectionCard.vue";
import TextField from "../components/TextField.vue";
import { useOperatorConfigStore } from "../stores/config";
import { useOperatorRuntimeStore } from "../stores/runtime";
import { useOperatorUiStore } from "../stores/ui";
import { PATH_HINT, type OperatorAction } from "../types";
const config = useOperatorConfigStore();
const runtime = useOperatorRuntimeStore();
const ui = useOperatorUiStore();
const { draft } = storeToRefs(config);
const run = (action: OperatorAction) => runtime.execute(action);
</script>
