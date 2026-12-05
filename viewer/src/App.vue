<script setup>
import { onBeforeUnmount, onMounted, reactive, ref } from 'vue';
import SpaceCard from './components/SpaceCard.vue';
import SpaceOverlay from './components/SpaceOverlay.vue';

const spaces = ref([]);
const starting = reactive({});     // spaceId -> true
const errors = reactive({});       // spaceId -> message
const versions = reactive({});     // spaceId -> 缩略图版本（哈希）
const overlay = ref(null);         // { spaceId, title }
const emptyText = ref('Loading…');

let events = null;

const READY_TEXT = 'No spaces yet. Open a window in ego lite and this page will list it.';

/// SSE：relay 每 3 秒轮询截图，只有内容真的变了才推一条 preview 事件。
function connectEvents() {
  events = new EventSource('/events');
  events.onmessage = (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch { return; }
    if (msg.type === 'hello') {
      // 先写版本号再写卡片列表，否则首帧会先用无版本 URL 拉一遍图
      Object.assign(versions, msg.previews || {});
      spaces.value = msg.spaces || [];
      emptyText.value = READY_TEXT;
    } else if (msg.type === 'spaces') {
      spaces.value = msg.spaces || [];
      emptyText.value = READY_TEXT;
    } else if (msg.type === 'preview') {
      versions[msg.id] = msg.hash;
    }
  };
  events.onerror = () => {
    // EventSource 会自己重连；只有还没拿到数据时才提示
    if (spaces.value.length === 0) emptyText.value = 'Cannot reach relay';
  };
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
  connectEvents();
  document.addEventListener('keydown', onKeydown);
  window.addEventListener('pageshow', resetCards);
  window.addEventListener('pagehide', resetCards);
});

onBeforeUnmount(() => {
  events?.close();
  document.removeEventListener('keydown', onKeydown);
  window.removeEventListener('pageshow', resetCards);
  window.removeEventListener('pagehide', resetCards);
});
</script>

<template>
  <div class="window">
    <div class="content">
      <div class="grid">
        <SpaceCard
          v-for="s in spaces"
          :key="s.id"
          :space="s"
          :version="versions[s.id] || ''"
          :starting="!!starting[s.id]"
          :error="errors[s.id] || ''"
          @open="openSpace"
        />
      </div>

      <p class="empty" v-show="spaces.length === 0">{{ emptyText }}</p>
    </div>
  </div>

  <SpaceOverlay
    v-if="overlay"
    :space-id="overlay.spaceId"
    :title="overlay.title"
    @close="closeOverlay"
  />
</template>
