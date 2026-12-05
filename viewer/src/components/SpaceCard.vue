<script setup>
import { computed, ref, watch } from 'vue';

const props = defineProps({
  space: { type: Object, required: true },
  bucket: { type: Number, required: true },
  starting: { type: Boolean, default: false },
  error: { type: String, default: '' },
  live: { type: Boolean, default: false },
});

defineEmits(['open']);

/// 卡片右侧的小标签：在采显示 Live，否则是页面 hostname / Local file。
const tag = computed(() => {
  if (props.live || props.space.watching) return 'Live';
  const u = props.space.url || '';
  try {
    if (u.startsWith('http://') || u.startsWith('https://')) {
      return new URL(u).hostname.replace(/^www\./, '');
    }
  } catch (err) {
    // 解析不了就留空
  }
  if (u.startsWith('file://')) return 'Local file';
  return '';
});

const title = computed(() => props.space.title || props.space.url || props.space.id);
const previewSrc = computed(
  () => '/preview/' + encodeURIComponent(props.space.id) + '?t=' + props.bucket,
);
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
      <div class="ph" :hidden="ready">{{ failed ? 'Preview unavailable' : 'Loading…' }}</div>
    </div>
    <div class="meta">
      <div class="titleRow">
        <div class="title">{{ title }}</div>
        <div class="tag">{{ tag }}</div>
      </div>
      <!-- 状态行默认不占位：只有 Starting… / 错误时出现 -->
      <div class="status" :class="{ error }" :hidden="!status">{{ status }}</div>
    </div>
  </button>
</template>
