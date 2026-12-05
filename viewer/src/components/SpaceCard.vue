<script setup>
import { computed, ref, watch } from 'vue';

const props = defineProps({
  space: { type: Object, required: true },
  version: { type: String, default: '' },
  starting: { type: Boolean, default: false },
  error: { type: String, default: '' },
});

defineEmits(['open']);

const title = computed(() => props.space.title || props.space.url || props.space.id);
const previewSrc = computed(() => {
  const q = props.version ? '?v=' + encodeURIComponent(props.version) : '';
  return '/preview/' + encodeURIComponent(props.space.id) + q;
});
const status = computed(() => props.error || (props.starting ? 'Starting…' : ''));

/// 缩略图状态：加载完成才淡入，失败退回占位文字（不留破图）。
const ready = ref(false);
const failed = ref(false);
watch(previewSrc, () => {
  ready.value = false;
  failed.value = false;
});
function onLoad() {
  ready.value = true;
  failed.value = false;
}
function onError() {
  ready.value = false;
  failed.value = true;
}
</script>

<template>
  <button
    class="card"
    type="button"
    :class="{ zooming: starting }"
    :title="title"
    @click="$emit('open', space)"
  >
    <div class="thumb">
      <img
        v-if="!failed"
        :class="{ ready }"
        :src="previewSrc"
        alt=""
        decoding="async"
        loading="lazy"
        @load="onLoad"
        @error="onError"
      />
      <div class="ph" :hidden="ready">
        <span v-if="failed">Preview unavailable</span>
        <span v-else class="spinner" role="status" aria-label="Loading"></span>
      </div>
    </div>
    <div class="meta">
      <div class="title">{{ title }}</div>
      <!-- 状态行默认不占位：只有 Starting… / 错误时出现 -->
      <div class="status" :class="{ error }" :hidden="!status">{{ status }}</div>
    </div>
  </button>
</template>
