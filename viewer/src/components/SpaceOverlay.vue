<script setup>
import { onBeforeUnmount, onMounted, ref, shallowRef } from 'vue';
import { createSessionClient } from '../session-client.js';

const props = defineProps({
  spaceId: { type: String, required: true },
  title: { type: String, default: '' },
});
const emit = defineEmits(['close']);

const visible = ref(false);
const panelEl = ref(null);
const bodyEl = ref(null);
const videoEl = ref(null);
const imeEl = ref(null);
const statusEl = ref(null);
const client = shallowRef(null);

/// 面板跟随视频实际比例：高先吃满 86vh（上限 768），宽度按视频宽高比反推；
/// 宽度顶到 92vw（上限 1366）时反过来压高度。这样画面 1:1，不留黑边。
/// 首帧元数据到之前先按采集的默认比例摆好，否则打开后会缩一下。
const DEFAULT_ASPECT = 1168 / 768;

function fitPanel() {
  const panel = panelEl.value;
  if (!panel) {
    return;
  }

  const v = videoEl.value;
  const aspect = v && v.videoWidth && v.videoHeight ? v.videoWidth / v.videoHeight : DEFAULT_ASPECT;
  const maxW = Math.min(window.innerWidth * 0.92, 1366);
  const maxH = Math.min(window.innerHeight * 0.86, 768);
  // 标题栏 + 边框占掉的高度（与面板宽度无关，取一次即可）
  const chromeH = Math.max(0, panel.offsetHeight - (bodyEl.value?.offsetHeight || 0));
  let bodyH = Math.max(120, maxH - chromeH);
  let bodyW = bodyH * aspect;

  if (bodyW > maxW) {
    bodyW = maxW;
    bodyH = bodyW / aspect;
  }

  panel.style.width = `${Math.round(bodyW)}px`;
  panel.style.height = `${Math.round(bodyH + chromeH)}px`;
}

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
  const v = videoEl.value;
  if (v) {
    v.addEventListener('loadedmetadata', fitPanel);
    // 采集分辨率中途变了（源窗口被改）时 videoWidth 会变，重算一次
    v.addEventListener('resize', fitPanel);
  }
  window.addEventListener('resize', fitPanel);
  fitPanel();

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
  // 直接显示：打开动画交给视图过渡（App.vue 里的 startViewTransition），
  // 不在 rAF 里再翻一次，否则快照截到的是透明面板。
  visible.value = true;
});

onBeforeUnmount(() => {
  const v = videoEl.value;
  if (v) {
    v.removeEventListener('loadedmetadata', fitPanel);
    v.removeEventListener('resize', fitPanel);
  }
  window.removeEventListener('resize', fitPanel);
  if (client.value) {
    try { client.value.close(); } catch (err) {}
    client.value = null;
  }
});

defineExpose({ close });
</script>

<template>
  <div id="overlay" :class="{ show: visible }" @click.self="close">
    <div ref="panelEl" class="panel">
      <div class="bar">
        <span class="t">{{ title }}</span>
        <button aria-label="Close" @click="close">✕</button>
      </div>
      <div ref="bodyEl" class="body">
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
