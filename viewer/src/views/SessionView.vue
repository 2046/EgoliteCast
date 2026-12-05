<script setup>
import { computed, nextTick, onBeforeUnmount, onMounted, ref, shallowRef } from 'vue';
import { createSessionClient } from '../session-client.js';

const videoEl = ref(null);
const imeEl = ref(null);
const statusEl = ref(null);
const panelEl = ref(null);
const rowsEl = ref(null);
const menuEl = ref(null);
const clipEl = ref(null);
const clipTextEl = ref(null);

const sid = computed(() => decodeURIComponent(location.pathname.replace(/^\/s\//, '').replace(/\/$/, '')));

const client = shallowRef(null);
const panelOpen = ref(false);
const menuOpen = ref(false);
const clipOpen = ref(false);
const fullscreenLabel = ref('Enter Full Screen');
const menuPos = ref({ left: '0px', top: '0px' });
const panelHtml = ref('');

/// 统计消息由 client 回调进来，面板渲染用它。
let hostStats = null;
let panelTimer = null;
let flashTimer = null;

// --- 悬浮提示 ---

function show(text) {
  if (!statusEl.value) return;
  statusEl.value.textContent = text;
  statusEl.value.style.display = text ? '' : 'none';
}

function flash(text) {
  if (!statusEl.value) return;
  const prev = statusEl.value.textContent;
  show(text);
  clearTimeout(flashTimer);
  flashTimer = setTimeout(() => {
    if (statusEl.value && statusEl.value.textContent === text) show(prev);
  }, 1500);
}

// --- 剪贴板浮层（兜底） ---

/// 兜底路径：relay 回传的选区。安全上下文里可以直接 writeText；
/// 否则（或写入失败）弹浮层让人手动复制，别静默失败。
async function applyClipboard(text) {
  if (!text) {
    flash('Nothing selected on host');
    return;
  }
  if (navigator.clipboard && navigator.clipboard.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      flash('Copied to clipboard');
      return;
    } catch (err) {
      // 落到浮层
    }
  }
  clipOpen.value = true;
  await nextTick();
  if (clipTextEl.value) {
    clipTextEl.value.value = text;
    clipTextEl.value.focus();
    clipTextEl.value.select();
  }
}

function closeClip() {
  clipOpen.value = false;
}

// --- 统计面板 ---

function togglePanel(force) {
  panelOpen.value = force === undefined ? !panelOpen.value : force;
  if (panelOpen.value) renderPanel();
}

function row(key, value, warn) {
  return `<div class="r"><span class="k">${key}</span><span class="v${warn ? ' warn' : ''}">${value}</span></div>`;
}
function section(title) {
  return `<div class="sec">${title}</div>`;
}
function num(v, digits = 0) {
  return typeof v === 'number' && isFinite(v) ? v.toFixed(digits) : '—';
}

async function localStats() {
  const out = {};
  const pc = client.value ? client.value.pc : null;
  if (!pc) return out;
  let pair = null;
  const candidates = new Map();
  const report = await pc.getStats();
  report.forEach((s) => {
    if (s.type === 'local-candidate') {
      candidates.set(s.id, s);
    } else if (s.type === 'inbound-rtp' && (s.kind === 'video' || s.mediaType === 'video')) {
      out.width = s.frameWidth;
      out.height = s.frameHeight;
      out.fps = s.framesPerSecond;
      out.decoded = s.framesDecoded;
      out.dropped = s.framesDropped;
      out.jitter = s.jitter;
      out.bytes = s.bytesReceived;
    } else if (s.type === 'candidate-pair' && s.state === 'succeeded') {
      pair = s;
    }
  });
  if (pair) {
    out.rtt = pair.currentRoundTripTime;
    const c = candidates.get(pair.localCandidateId);
    if (c) out.path = c.candidateType + (c.protocol ? ' / ' + c.protocol : '');
  }
  return out;
}

async function renderPanel() {
  if (!panelOpen.value) return;
  const local = await localStats();
  const pc = client.value ? client.value.pc : null;
  const dc = client.value ? client.value.dc : null;
  const h = hostStats || {};
  const cap = h.capture || {};
  const inp = h.input || {};

  const connected = pc && pc.connectionState === 'connected';
  const parts = [];

  parts.push(section('Session'));
  parts.push(row('Session', `${h.session || sid.value}${h.account ? ' · ' + h.account : ''}`));
  parts.push(row('Viewers / uptime', `${num(h.viewers)} · ${h.uptime != null ? h.uptime + 's' : '—'}`));
  parts.push(row('Last frame', h.ageMs >= 0 ? `${h.ageMs}ms ago` : '—', h.ageMs > 1000));

  parts.push(section('Capture (host)'));
  parts.push(row('Window', cap.app ? `${cap.app} — ${cap.title || '(untitled)'}` : '—'));
  parts.push(row('pid / window', cap.pid ? `${cap.pid} / ${cap.windowId}` : '—'));
  parts.push(row('Source', cap.width ? `${cap.width}×${cap.height} @ ${num(cap.fps, 1)}fps` : '—'));
  parts.push(row('Quality', cap.profile ? cap.profile : '—'));
  parts.push(row('Encode', `p50 ${num(cap.encodeP50, 1)} · p95 ${num(cap.encodeP95, 1)} ms`));
  parts.push(row('Frames', cap.framesOut != null ? `${cap.framesOut} frames · ${cap.keyframes} keyframes` : '—'));

  parts.push(section('Receive (local)'));
  parts.push(row('Connection', pc ? pc.connectionState : '—', !connected));
  parts.push(row('Resolution', local.width ? `${local.width}×${local.height} · ${num(local.fps, 1)} fps` : '—'));
  parts.push(row('Decoded / dropped', `${num(local.decoded)} / ${num(local.dropped)}`, local.dropped > 0));
  parts.push(row('Jitter / RTT', `${local.jitter != null ? num(local.jitter * 1000, 1) : '—'} / ${local.rtt != null ? num(local.rtt * 1000, 1) : '—'} ms`));
  parts.push(row('Path', local.path || '—'));
  parts.push(row('Received', local.bytes ? `${(local.bytes / 1024 / 1024).toFixed(2)} MB` : '—'));

  parts.push(section('Input'));
  parts.push(row('Channel', `${dc ? dc.readyState : 'none'} · sent ${client.value ? client.value.seq : 0}`, dc && dc.readyState !== 'open'));
  parts.push(row('Last click', inp.lastClick ? `${inp.lastClick} (${inp.lastClickAt})` : '—'));
  parts.push(row('Viewport', inp.viewportW ? `${num(inp.viewportW)}×${num(inp.viewportH)} · DPR ${num(inp.dpr, 1)}` : '—'));

  panelHtml.value = parts.join('');
}

// --- 右键菜单 ---

function openMenu(x, y) {
  fullscreenLabel.value = document.fullscreenElement ? 'Exit Full Screen' : 'Enter Full Screen';
  menuOpen.value = true;
  requestAnimationFrame(() => {
    if (!menuEl.value) return;
    const r = menuEl.value.getBoundingClientRect();
    const left = Math.max(8, Math.min(x, window.innerWidth - r.width - 8));
    const top = Math.max(8, Math.min(y, window.innerHeight - r.height - 8));
    menuPos.value = { left: left + 'px', top: top + 'px' };
  });
}

function closeMenu() {
  menuOpen.value = false;
}

function onMenuClick(act) {
  closeMenu();
  if (act === 'stats') {
    togglePanel();
  } else if (act === 'fullscreen') {
    if (document.fullscreenElement) {
      document.exitFullscreen().catch(() => {});
    } else {
      document.documentElement.requestFullscreen().catch(() => {});
    }
  } else if (act === 'reload') {
    location.reload();
  }
}

function onContextMenu(e) {
  e.preventDefault();
  openMenu(e.clientX, e.clientY);
}

// 菜单开着时：点菜单外关掉；点在画面上顺手吞掉，免得误触发远端点击。
function onDocumentPointerDown(e) {
  if (!menuOpen.value) return;
  if (menuEl.value && menuEl.value.contains(e.target)) return;
  closeMenu();
  if (e.target === videoEl.value) {
    e.preventDefault();
    e.stopPropagation();
  }
}

function onKeydown(e) {
  if (e.key !== 'Escape') return;
  closeMenu();
  togglePanel(false);
  closeClip();
}

function onWindowClose() {
  closeMenu();
}

onMounted(() => {
  client.value = createSessionClient({
    id: sid.value,
    video: videoEl.value,
    ime: imeEl.value,
    status: statusEl.value,
    panelsSelector: '#panel, #menu, #clip',
    onStats: (msg) => { hostStats = msg; },
    onClipboard: (text) => { applyClipboard(text); },
  });

  panelTimer = setInterval(() => { if (panelOpen.value) renderPanel(); }, 1000);
  document.addEventListener('pointerdown', onDocumentPointerDown, true);
  document.addEventListener('keydown', onKeydown);
  window.addEventListener('blur', onWindowClose);
  window.addEventListener('resize', onWindowClose);
  window.addEventListener('pagehide', () => { if (client.value) client.value.close(); });

  // 给测试和自动化用。
  window.__egolite = {
    state: () => ({
      session: sid.value,
      connection: videoEl.value && videoEl.value.srcObject ? 'stream' : 'none',
      width: videoEl.value ? videoEl.value.videoWidth : 0,
      height: videoEl.value ? videoEl.value.videoHeight : 0,
      readyState: videoEl.value ? videoEl.value.readyState : 0,
      currentTime: videoEl.value ? videoEl.value.currentTime : 0,
      status: statusEl.value ? statusEl.value.textContent : '',
      dataChannel: client.value && client.value.dc ? client.value.dc.readyState : 'none',
      seq: client.value ? client.value.seq : 0,
      panelOpen: panelOpen.value,
      menuOpen: menuOpen.value,
      stats: hostStats,
    }),
    panelText: () => (rowsEl.value ? rowsEl.value.innerText : ''),
    togglePanel,
  };
});

onBeforeUnmount(() => {
  clearInterval(panelTimer);
  clearTimeout(flashTimer);
  document.removeEventListener('pointerdown', onDocumentPointerDown, true);
  document.removeEventListener('keydown', onKeydown);
  window.removeEventListener('blur', onWindowClose);
  window.removeEventListener('resize', onWindowClose);
  if (client.value) {
    try { client.value.close(); } catch (err) {}
    client.value = null;
  }
});
</script>

<template>
  <video
    id="v"
    ref="videoEl"
    autoplay
    playsinline
    muted
    @contextmenu="onContextMenu"
  ></video>
  <textarea
    id="ime"
    ref="imeEl"
    autocapitalize="off"
    autocomplete="off"
    spellcheck="false"
  ></textarea>
  <div id="status" ref="statusEl">Connecting…</div>

  <div id="panel" ref="panelEl" :hidden="!panelOpen">
    <div class="hd">
      <span>Stats</span>
      <button aria-label="Close" @click.stop="togglePanel(false)">✕</button>
    </div>
    <div id="rows" ref="rowsEl" v-html="panelHtml"></div>
  </div>

  <div id="clip" ref="clipEl" :hidden="!clipOpen">
    <div class="hd">
      <span>Copied from host</span>
      <button aria-label="Close" @click="closeClip">✕</button>
    </div>
    <p class="hint">Can't write to your clipboard automatically — press ⌘C / Ctrl+C to copy the selected text.</p>
    <textarea id="clipText" ref="clipTextEl" readonly spellcheck="false"></textarea>
  </div>

  <div
    id="menu"
    ref="menuEl"
    v-show="menuOpen"
    :style="{ left: menuPos.left, top: menuPos.top }"
  >
    <button @click="onMenuClick('stats')">Stats</button>
    <button @click="onMenuClick('fullscreen')">{{ fullscreenLabel }}</button>
    <button @click="onMenuClick('reload')">Reconnect</button>
  </div>
</template>
