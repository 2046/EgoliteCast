<script setup>
import { onBeforeUnmount, onMounted, ref, shallowRef } from 'vue';
import { createSessionClient } from '../session-client.js';

const props = defineProps({
  spaceId: { type: String, required: true },
  title: { type: String, default: '' },
});
const emit = defineEmits(['close']);

const visible = ref(false);
const videoEl = ref(null);
const imeEl = ref(null);
const statusEl = ref(null);
const client = shallowRef(null);

function setStatus(text) {
  if (!statusEl.value) return;
  statusEl.value.textContent = text;
  statusEl.value.hidden = !text;
}

/// 浮层里的「复制远端选区」：能写就写，写不了给一句提示（没有统计/剪贴板浮层可用）。
async function copyFromHost(text) {
  const say = (msg) => {
    setStatus(msg);
    setTimeout(() => {
      if (statusEl.value && statusEl.value.textContent === msg) setStatus('');
    }, 1500);
  };
  if (!text) {
    say('Nothing selected on host');
    return;
  }
  if (navigator.clipboard && navigator.clipboard.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      say('Copied to clipboard');
      return;
    } catch (err) {
      // 落到提示
    }
  }
  say('Copy blocked by the browser — open the session page to copy manually');
}

function close() {
  emit('close');
}

onMounted(() => {
  client.value = createSessionClient({
    id: props.spaceId,
    video: videoEl.value,
    ime: imeEl.value,
    status: (text) => setStatus(text),
    // 首页浮层没有统计面板，统计消息直接丢掉。
    onStats: null,
    onClipboard: (text) => copyFromHost(text),
    skipKeys: new Set(['Escape']), // Esc 留给浮层自己关
    panelsSelector: '',
  });
  // 下一帧再加 show，保证过渡生效
  requestAnimationFrame(() => { visible.value = true; });
});

onBeforeUnmount(() => {
  if (client.value) {
    try { client.value.close(); } catch (err) {}
    client.value = null;
  }
});

defineExpose({ close });
</script>

<template>
  <div id="overlay" :class="{ show: visible }" @click.self="close">
    <div class="panel">
      <div class="bar">
        <span class="t">{{ title }}</span>
        <button aria-label="Close" @click="close">✕</button>
      </div>
      <div class="body">
        <video ref="videoEl" autoplay playsinline muted></video>
        <textarea
          ref="imeEl"
          class="ime"
          autocapitalize="off"
          autocomplete="off"
          spellcheck="false"
        ></textarea>
        <div ref="statusEl" class="status" hidden></div>
      </div>
    </div>
  </div>
</template>
