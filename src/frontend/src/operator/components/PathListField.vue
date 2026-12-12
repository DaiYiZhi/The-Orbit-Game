<template>
  <div class="op-field op-field--wide" :class="{ 'op-field--invalid': issues.length }">
    <span class="op-field__label">{{ label }} <small v-if="optional">可选</small></span>
    <div v-if="modelValue.length" class="op-path-list">
      <div v-for="(pathValue, index) in modelValue" :key="index" class="op-path-item">
        <input :value="pathValue" :aria-label="`${label} ${index + 1}`" @input="replace(index, ($event.target as HTMLInputElement).value)">
        <button type="button" class="op-icon-button" :aria-label="`移除 ${pathValue}`" title="移除" @click="remove(index)">×</button>
      </div>
    </div>
    <p v-else class="op-empty">尚未添加路径</p>
    <div class="op-inline-actions">
      <button type="button" class="op-button op-button--quiet" @click="addBlank">手工添加</button>
    </div>
    <span class="op-field__hint">{{ PATH_HINT }}</span>
    <span v-for="issue in issues" :key="`${issue.path}:${issue.message}`" class="op-field__error">{{ issue.message }}</span>
  </div>
</template>

<script setup lang="ts">
import { computed } from "vue";
import { PATH_HINT } from "../types";
import { useOperatorConfigStore } from "../stores/config";

const props = defineProps<{
  modelValue: string[];
  label: string;
  path?: string;
  optional?: boolean;
}>();
const emit = defineEmits<{ "update:modelValue": [value: string[]] }>();
const store = useOperatorConfigStore();
const issues = computed(() => props.path ? store.issuesFor(props.path) : []);
const replace = (index: number, value: string) => {
  const next = [...props.modelValue]; next[index] = value; emit("update:modelValue", next);
};
const remove = (index: number) => emit("update:modelValue", props.modelValue.filter((_, itemIndex) => itemIndex !== index));
const addBlank = () => emit("update:modelValue", [...props.modelValue, ""]);
</script>
