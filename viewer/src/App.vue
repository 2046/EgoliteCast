<script setup>
import { nextTick, onBeforeUnmount, onMounted, reactive, ref } from 'vue';
import SpaceCard from './components/SpaceCard.vue';
import SpaceOverlay from './components/SpaceOverlay.vue';

const spaces = ref([]);
const starting = reactive({});     // spaceId -> true
const errors = reactive({});       // spaceId -> message
const overlay = ref(null);         // { spaceId, title }
const ready = ref(false);          // 收到过一条 SSE 消息
const emptyText = ref('');
// 调试：?skeleton=1 让骨架常驻，方便看样式。
const forceSkeleton = new URLSearchParams(location.search).has('skeleton');
// 骨架延迟 200ms 出现：数据在这个窗口内到达就完全看不到骨架，避免闪一下。
const showSkeleton = ref(forceSkeleton);
let skeletonTimer = 0;

let events = null;

const READY_TEXT = 'No spaces yet. Open a window in ego lite and this page will list it.';

/// SSE：relay 在卡片目录变化时推一条 spaces 事件；首帧是 hello。
function connectEvents() {
  events = new EventSource('/events');
  events.onmessage = (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch { return; }
    if (msg.type === 'hello' || msg.type === 'spaces') {
      spaces.value = msg.spaces || [];
      emptyText.value = READY_TEXT;
      clearTimeout(skeletonTimer);
      if (!forceSkeleton) ready.value = true;
    }
  };
  events.onerror = () => {
    // EventSource 会自己重连；只有还没拿到数据时才提示
    if (spaces.value.length === 0 && !forceSkeleton) {
      emptyText.value = 'Cannot reach relay';
      clearTimeout(skeletonTimer);
      ready.value = true;
    }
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
    showOverlay({
      spaceId: body.id,
      title: space.title || space.url || body.id,
    });
  } catch (err) {
    errors[space.id] = err.message;
  } finally {
    starting[space.id] = false;
  }
}

// 卡片缩略图和浮层面板共用这一个过渡名：浏览器把卡片原地放大成面板、关掉时收回卡片。
const VT_NAME = 'space-media';

function thumbOf(spaceId) {
  return document.querySelector(`[data-space-id="${CSS.escape(spaceId)}"] .thumb`);
}

function showOverlay(next) {
  const thumb = thumbOf(next.spaceId);
  if (typeof document.startViewTransition !== 'function' || !thumb) {
    overlay.value = next;
    return;
  }

  // 旧快照：缩略图叫 space-media（面板这时还没挂载）。新快照里同名的是面板（CSS 里写死），
  // 所以新快照前要把缩略图的名字摘掉，否则同一帧里两处重名。
  thumb.style.viewTransitionName = VT_NAME;
  document.startViewTransition(async () => {
    overlay.value = next;
    await nextTick();
    thumb.style.viewTransitionName = '';
  });
}

function closeOverlay() {
  const cur = overlay.value;
  if (!cur) {
    return;
  }

  const thumb = thumbOf(cur.spaceId);
  const hide = () => {
    overlay.value = null;
    // 卡片状态复位（bfcache 回来时也走这里）
    for (const id of Object.keys(starting)) starting[id] = false;
    fetch('/unwatch/' + encodeURIComponent(cur.spaceId), { method: 'POST', keepalive: true }).catch(() => {});
  };

  if (typeof document.startViewTransition !== 'function' || !thumb) {
    hide();
    return;
  }

  // 旧快照：面板叫 space-media（缩略图这时没名字）。新快照前给缩略图补上名字，过渡结束再摘。
  const vt = document.startViewTransition(async () => {
    hide();
    await nextTick();
    thumb.style.viewTransitionName = VT_NAME;
  });
  vt.finished.finally(() => { thumb.style.viewTransitionName = ''; });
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
  if (!forceSkeleton) {
    skeletonTimer = setTimeout(() => { showSkeleton.value = true; }, 200);
  }
  document.addEventListener('keydown', onKeydown);
  window.addEventListener('pageshow', resetCards);
  window.addEventListener('pagehide', resetCards);
});

onBeforeUnmount(() => {
  events?.close();
  clearTimeout(skeletonTimer);
  document.removeEventListener('keydown', onKeydown);
  window.removeEventListener('pageshow', resetCards);
  window.removeEventListener('pagehide', resetCards);
});
</script>

<template>
  <div class="window">
    <div class="content">
      <div class="grid" v-if="ready">
        <SpaceCard
          v-for="s in spaces"
          :key="s.id"
          :space="s"
          :data-space-id="s.id"
          :starting="!!starting[s.id]"
          :error="errors[s.id] || ''"
          @open="openSpace"
        />
      </div>
      <!-- 首帧骨架屏：和真卡片同样的栅格、同样的缩略图比例，数据到了原地替换 -->
      <div class="grid" v-else-if="showSkeleton" aria-hidden="true">
        <div class="card skeleton" v-for="n in 3" :key="n">
          <div class="thumb"></div>
        </div>
      </div>

      <p class="empty" v-if="ready && spaces.length === 0">{{ emptyText }}</p>
    </div>
  </div>

  <SpaceOverlay
    v-if="overlay"
    :space-id="overlay.spaceId"
    :title="overlay.title"
    @close="closeOverlay"
  />
</template>
