<script setup>
import { onBeforeUnmount, onMounted, reactive, ref } from 'vue';
import SpaceCard from './components/SpaceCard.vue';
import SpaceOverlay from './components/SpaceOverlay.vue';

const spaces = ref([]);
const starting = reactive({});     // spaceId -> true
const errors = reactive({});       // spaceId -> message
const live = reactive({});         // spaceId -> true（浮层打开后立刻显示 Live）
const overlay = ref(null);         // { spaceId, title }
/// 预览图 URL 的 5 秒时间桶。
const bucket = ref(Math.floor(Date.now() / 5000));
const emptyText = ref('No spaces yet. Open a window in ego lite and this page will list it.');

let refreshTimer = null;
let bucketTimer = null;

async function refresh() {
  try {
    const res = await fetch('/spaces', { cache: 'no-store' });
    if (!res.ok) throw new Error(await res.text());
    const list = await res.json();
    spaces.value = list;
    emptyText.value = 'No spaces yet. Open a window in ego lite and this page will list it.';
  } catch (err) {
    emptyText.value = 'Cannot reach relay';
  }
}

async function openSpace(space) {
  if (starting[space.id] || overlay.value) return;
  starting[space.id] = true;
  errors[space.id] = '';
  try {
    const res = await fetch('/watch/' + encodeURIComponent(space.id), { method: 'POST' });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.id) {
      throw new Error(body.error || 'Cannot start capture (' + res.status + ')');
    }
    overlay.value = {
      spaceId: body.id,
      title: space.title || space.url || body.id,
    };
    live[space.id] = true;
  } catch (err) {
    errors[space.id] = err.message;
  } finally {
    starting[space.id] = false;
  }
}

function closeOverlay() {
  const cur = overlay.value;
  overlay.value = null;
  if (!cur) return;
  // 卡片状态复位（bfcache 回来时也走这里）
  for (const id of Object.keys(starting)) starting[id] = false;
  fetch('/unwatch/' + encodeURIComponent(cur.spaceId), { method: 'POST', keepalive: true }).catch(() => {});
}

/// bfcache 恢复 / 关闭浮层时把卡片状态复位，避免卡住点不动。
function resetCards() {
  for (const id of Object.keys(starting)) starting[id] = false;
}

function onKeydown(e) {
  if (e.key === 'Escape' && overlay.value) closeOverlay();
}

onMounted(() => {
  refresh();
  refreshTimer = setInterval(refresh, 3000);
  bucketTimer = setInterval(() => {
    bucket.value = Math.floor(Date.now() / 5000);
  }, 1000);
  document.addEventListener('keydown', onKeydown);
  window.addEventListener('pageshow', resetCards);
  window.addEventListener('pagehide', resetCards);
});

onBeforeUnmount(() => {
  clearInterval(refreshTimer);
  clearInterval(bucketTimer);
  document.removeEventListener('keydown', onKeydown);
  window.removeEventListener('pageshow', resetCards);
  window.removeEventListener('pagehide', resetCards);
});
</script>

<template>
  <div class="window">
    <div class="chrome">
      <div class="dots"><i></i><i></i><i></i></div>
      <div class="count">{{ spaces.length }}</div>
    </div>

    <div class="grid">
      <SpaceCard
        v-for="s in spaces"
        :key="s.id"
        :space="s"
        :bucket="bucket"
        :starting="!!starting[s.id]"
        :error="errors[s.id] || ''"
        :live="!!live[s.id]"
        @open="openSpace"
      />
    </div>

    <p class="empty" v-show="spaces.length === 0">{{ emptyText }}</p>
  </div>

  <SpaceOverlay
    v-if="overlay"
    :space-id="overlay.spaceId"
    :title="overlay.title"
    @close="closeOverlay"
  />
</template>
