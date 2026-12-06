// 观看端的「连接 + 输入」：WebRTC 收流、data channel、指针/滚轮/键盘/IME/剪贴板。
//
// 页面只负责 UI（统计面板、右键菜单、浮层、剪贴板浮层），这里不碰页面结构，
// 只往传入的 video / ime / status 上挂东西。session.html 和首页浮层共用这一个模块。

const KEYS = new Set(['Enter', 'Tab', 'Backspace', 'Escape', 'Delete',
  'ArrowLeft', 'ArrowUp', 'ArrowRight', 'ArrowDown', 'Home', 'End',
  'PageUp', 'PageDown']);

/// CDP 的修饰键位掩码：Alt=1、Ctrl=2、Meta=4、Shift=8。
function modBits(e) {
  return (e.altKey ? 1 : 0) | (e.ctrlKey ? 2 : 0) | (e.metaKey ? 4 : 0) | (e.shiftKey ? 8 : 0);
}

/// 同步复制：观众页多半是普通 HTTP（非安全上下文），浏览器根本不给 navigator.clipboard，
/// 而 execCommand('copy') 必须在按键手势里同步调用，所以用临时 textarea。
function copyTextSync(text, focusEl) {
  if (!text) return false;
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.setAttribute('readonly', '');
  ta.style.position = 'fixed';
  ta.style.left = '-9999px';
  ta.style.top = '0';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  ta.setSelectionRange(0, text.length);
  let ok = false;
  try {
    ok = document.execCommand('copy');
  } catch (err) {
    ok = false;
  }
  ta.remove();
  if (focusEl && focusEl.focus) focusEl.focus({ preventScroll: true });
  return ok;
}

/** ICE 服务器由 relay 的 /ice 提供，只拉一次；拿不到就只用 host candidate */
let iceServersPromise = null;

/** @returns {Promise<Array<object>>} 浏览器可用的 ICE 列表 */
function loadIceServers() {
  if (!iceServersPromise) {
    iceServersPromise = fetch('/ice')
      .then((r) => (r.ok ? r.json() : []))
      .catch(() => []);
  }

  return iceServersPromise;
}

export function createSessionClient({
  id,
  video,
  ime,
  status = null,
  onStats = null,
  onClipboard = null,
  panelsSelector = '#panel, #menu, #clip',
  skipKeys = new Set(),
}) {
  let seq = 0;
  let pc = null;
  let dc = null;
  let lastMove = 0;
  let closed = false;
  let hostStats = null;
  let composing = false;
  /// 远端页面的选区文字缓存：⌘C 复制的是这份缓存（手势内没法等回传）。
  let lastSelection = '';
  /// ⌘C 走了「先请求再复制」的兜底路径时置 true，回传到达后交给页面处理。
  let awaitingCopy = false;
  /// compositionend 刚提交的那段文字，用来挡住浏览器随后可能补发的重复 input。
  const lastCommit = { text: '', at: 0 };

  // --- 诊断日志 ---
  // 观众端在别的机器上，console 看不到；关键事件 POST 回 relay，写进同一份日志。
  // 每秒最多 40 行，避免刷爆日志；超出直接丢。
  let logWindowAt = 0;
  let logWindowCount = 0;
  function emitLog(msg) {
    if (!id) return;
    const now = Date.now();
    if (now - logWindowAt > 1000) { logWindowAt = now; logWindowCount = 0; }
    if (logWindowCount++ > 40) return;
    try {
      const body = now + ' ' + msg;
      const url = '/log?session=' + encodeURIComponent(id);
      if (navigator.sendBeacon) navigator.sendBeacon(url, body);
      else fetch(url, { method: 'POST', body, keepalive: true }).catch(() => {});
    } catch (err) {}
  }

  function setStatus(text) {
    if (!status) return;
    if (typeof status === 'function') {
      status(text);
      return;
    }
    status.textContent = text;
    status.style.display = text ? '' : 'none';
  }

  // 短暂提示，用完把原来的状态文字还回去，别把连接状态抹掉。
  let flashTimer = null;
  function flash(text) {
    if (typeof status === 'function') {
      status(text);
      return;
    }
    const prev = status ? status.textContent : '';
    setStatus(text);
    clearTimeout(flashTimer);
    flashTimer = setTimeout(() => {
      if (status && status.textContent === text) setStatus(prev);
    }, 1500);
  }

  function send(event) {
    if (!dc || dc.readyState !== 'open') return;
    event.v = 0;
    event.seq = ++seq;
    event.t = new Date().toISOString();
    dc.send(JSON.stringify(event));
  }

  function streamReady() {
    return !!dc && dc.readyState === 'open';
  }

  // 视频是 object-fit: contain，要把指针位置换算到视频内容区内。
  function normPoint(clientX, clientY) {
    const vw = video.videoWidth || 1;
    const vh = video.videoHeight || 1;
    const r = video.getBoundingClientRect();
    const scale = Math.min(r.width / vw, r.height / vh);
    const cw = vw * scale;
    const ch = vh * scale;
    const ox = r.left + (r.width - cw) / 2;
    const x = (clientX - ox) / cw;
    const oy = r.top + (r.height - ch) / 2;
    const y = (clientY - oy) / ch;
    if (x < 0 || x > 1 || y < 0 || y > 1) return null;
    return { x, y };
  }

  /// 在视频外就 clamp 到最近的边：鼠标落在 letterbox 黑边上滚轮也能带动远端页面。
  function normPointClamped(clientX, clientY) {
    const vw = video.videoWidth || 1;
    const vh = video.videoHeight || 1;
    const r = video.getBoundingClientRect();
    const scale = Math.min(r.width / vw, r.height / vh);
    const cw = vw * scale;
    const ch = vh * scale;
    const ox = r.left + (r.width - cw) / 2;
    const oy = r.top + (r.height - ch) / 2;
    const x = Math.min(1, Math.max(0, (clientX - ox) / cw));
    const y = Math.min(1, Math.max(0, (clientY - oy) / ch));
    return { x, y };
  }

  // --- 指针 ---

  function onPointerDown(e) {
    if (e.button === 2) return; // 右键交给页面的菜单
    e.preventDefault();
    ime.focus({ preventScroll: true });
    const p = normPoint(e.clientX, e.clientY);
    if (!p) return;
    const button = e.button === 1 ? 'middle' : 'left';
    send({ type: 'pointer.click', x: p.x, y: p.y, button, count: 1 });
  }

  // 指针抬起：远端的选区刚刚定下来（拖选结束，或点击改了插入点），刷新一次缓存。
  function onPointerUp() {
    if (!streamReady()) return;
    send({ type: 'clipboard.copy' });
  }

  function onPointerMove(e) {
    const now = performance.now();
    if (now - lastMove < 33) return;
    lastMove = now;
    const p = normPoint(e.clientX, e.clientY);
    if (!p) return;
    const buffered = dc && typeof dc.bufferedAmount === 'number' ? dc.bufferedAmount : 0;
    if (buffered > 8192) return;
    send({ type: 'pointer.move', x: p.x, y: p.y });
  }

  let wheelSumX = 0;
  let wheelSumY = 0;
  let wheelTimer = 0;
  // 诊断：每 500ms 汇总一次滚轮事件数、累计增量、发送缓冲，看看是不是在客户端排队。
  let wheelCount = 0;
  let wheelLogTimer = 0;
  // 滚轮挂在 document 上（不只是 <video>）：黑边也能滚。面板自己需要滚动时放行。
  // trackpad 的 wheel 事件有 60–120Hz，逐个发会让 data channel 和 CDP 排队；
  // 这里按 ~33ms（约视频帧率）合并成一条，累加增量。
  let wheelPending = null;
  function flushWheelLog() {
    wheelLogTimer = 0;
    if (!wheelCount) return;
    const buffered = dc && typeof dc.bufferedAmount === 'number' ? dc.bufferedAmount : -1;
    emitLog('wheel n=' + wheelCount + ' dx=' + Math.round(wheelSumX) + ' dy=' + Math.round(wheelSumY)
      + ' buffered=' + buffered + ' state=' + (pc ? pc.connectionState : '-'));
    wheelCount = 0;
    wheelSumX = 0;
    wheelSumY = 0;
  }
  function flushWheel() {
    wheelTimer = 0;
    const w = wheelPending;
    if (!w) return;
    // 发送缓冲积压时先不发：继续攒增量，等缓冲排空再一次性补上。
    const buffered = dc && typeof dc.bufferedAmount === 'number' ? dc.bufferedAmount : 0;
    if (buffered > 8192) {
      wheelTimer = setTimeout(flushWheel, 33);
      return;
    }
    wheelPending = null;
    send({ type: 'pointer.wheel', x: w.x, y: w.y, dx: w.dx, dy: w.dy });
  }
  function onWheel(e) {
    if (panelsSelector && e.target instanceof Element && e.target.closest(panelsSelector)) return;
    e.preventDefault();
    wheelCount++;
    wheelSumX += e.deltaX;
    wheelSumY += e.deltaY;
    if (!wheelLogTimer) wheelLogTimer = setTimeout(flushWheelLog, 500);
    const p = normPointClamped(e.clientX, e.clientY);
    if (wheelPending) {
      wheelPending.x = p.x;
      wheelPending.y = p.y;
      wheelPending.dx += e.deltaX;
      wheelPending.dy += e.deltaY;
    } else {
      wheelPending = { x: p.x, y: p.y, dx: e.deltaX, dy: e.deltaY };
    }
    if (!wheelTimer) wheelTimer = setTimeout(flushWheel, 33);
  }

  // --- 键盘 / IME / 粘贴 ---

  function onKeyDown(e) {
    // 组合过程中（拼音还没上屏）的 Backspace / Enter / Esc 都是给输入法用的，
    // 不能转发到远端：否则会删掉远端的字、或让远端表单提前提交。
    if (e.isComposing || composing) return;

    // 页面自己要处理的键（比如首页浮层的 Esc）就不转发。
    if (skipKeys.has(e.key)) return;

    // ⌘/Ctrl 组合：全选、复制、粘贴。macOS 看 metaKey，Windows 看 ctrlKey。
    const optLike = (e.metaKey || e.ctrlKey) && !e.altKey;
    if (optLike) {
      const k = e.key.length === 1 ? e.key.toLowerCase() : '';
      if (k === 'a') {
        e.preventDefault();  // 别让观众页自己全选
        send({ type: 'key', key: 'a', action: 'press', modifiers: modBits(e) });
        // 全选生效后把缓存刷一遍，接着按 ⌘C 才能同步复制。
        setTimeout(() => send({ type: 'clipboard.copy' }), 150);
        return;
      }
      if (k === 'c') {
        e.preventDefault();
        // 缓存里已经有远端选区 → 同步复制，不弹任何东西。
        if (copyTextSync(lastSelection, ime)) {
          flash('Copied to clipboard');
          return;
        }
        // 缓存是空的（或同步复制失败）→ 请 relay 取一次，回传后再交给页面。
        awaitingCopy = true;
        send({ type: 'clipboard.copy' });
        return;
      }
      if (k === 'v') {
        // 不 preventDefault：让浏览器发起粘贴，走 paste 事件统一处理。
        return;
      }
    }

    if (!KEYS.has(e.key)) return;
    e.preventDefault();
    send({ type: 'key', key: e.key, action: 'press', modifiers: modBits(e) });
  }

  // ⌘V / Ctrl+V：浏览器把内容放进 textarea 前先截下来，按 text.insert 发给远端。
  function onPaste(e) {
    const text = e.clipboardData ? e.clipboardData.getData('text') : '';
    e.preventDefault();
    if (text) send({ type: 'text.insert', text, commit: true });
  }

  function onCompositionStart() { composing = true; }

  function onCompositionEnd(e) {
    composing = false;
    const text = e.data || '';
    if (text) {
      send({ type: 'text.insert', text, commit: true });
      lastCommit.text = text;
      lastCommit.at = performance.now();
    }
    ime.value = '';
  }

  function onInput(e) {
    if (composing || e.isComposing) return;
    const value = ime.value;
    if (!value) return;
    ime.value = '';
    // compositionend 之后（Safari 尤其）浏览器可能再补一次 input，内容与刚提交的一致，
    // 直接丢掉；给 150ms 窗口是为了不误伤紧接着的、真的相同的输入。
    if (value === lastCommit.text && performance.now() - lastCommit.at < 150) return;
    send({ type: 'text.insert', text: value, commit: true });
  }

  // --- 连接 ---

  let discTimer = 0;
  let retryTimer = 0;

  /// 断线重连：旧 PeerConnection 已经 failed，不会自己恢复，只能整条重建。
  function scheduleReconnect() {
    if (closed || retryTimer) return;
    retryTimer = setTimeout(async () => {
      retryTimer = 0;
      if (closed) return;
      teardownPeer();
      const ok = await start().catch(() => null);
      if (!ok) scheduleReconnect();
    }, 1500);
  }

  function teardownPeer() {
    try { if (dc) dc.close(); } catch (err) {}
    try { if (pc) pc.close(); } catch (err) {}
    dc = null;
    pc = null;
  }

  async function waitIce(conn, timeoutMs = 3000) {
    if (conn.iceGatheringState === 'complete') return;
    await new Promise((resolve) => {
      const done = () => { clearTimeout(timer); resolve(); };
      const timer = setTimeout(done, timeoutMs);
      conn.addEventListener('icegatheringstatechange', () => {
        if (conn.iceGatheringState === 'complete') done();
      });
    });
  }

  async function start() {
    if (!id) {
      setStatus('Missing session id');
      return null;
    }

    const iceServers = await loadIceServers();
    const conn = new RTCPeerConnection({ iceServers });
    pc = conn;
    conn.addTransceiver('video', { direction: 'recvonly' });

    const channel = conn.createDataChannel('input', { ordered: true });
    dc = channel;
    channel.onopen = () => {
      emitLog('dc open');
      document.body.classList.add('controlling');
      // 接管后让输入框拿到焦点，键盘和粘贴都落在它身上。
      ime.focus({ preventScroll: true });
    };
    channel.onclose = () => {
      emitLog('dc close');
      document.body.classList.remove('controlling');
    };
    channel.onmessage = (e) => {
      try {
        const msg = JSON.parse(e.data);
        if (msg.type === 'stats') {
          hostStats = msg;
          if (msg.ageMs != null && msg.ageMs > 1500) emitLog('host stale ageMs=' + msg.ageMs);
          if (onStats) onStats(msg);
        } else if (msg.type === 'clipboard.text') {
          // 空字符串也要存：那是「远端现在没有选区」，用来清掉旧内容。
          lastSelection = msg.text || '';
          if (awaitingCopy) {
            awaitingCopy = false;
            if (onClipboard) onClipboard(lastSelection);
          }
        }
      } catch (err) {}
    };

    conn.ontrack = (event) => {
      if (closed) return;
      video.srcObject = event.streams[0];
      setStatus('');
    };
    // 只显示对用户有意义的状态：短暂抖动先不打扰，超过 2 秒才提示；
    // failed 就整条重建，别让页面停在一个死连接上。
    conn.onconnectionstatechange = () => {
      if (pc !== conn) return;
      const st = conn.connectionState;
      emitLog('pc state=' + st);
      if (st === 'connected') {
        clearTimeout(discTimer);
        discTimer = 0;
        setStatus('');
      } else if (st === 'disconnected') {
        clearTimeout(discTimer);
        discTimer = setTimeout(() => {
          if (pc === conn && conn.connectionState === 'disconnected') setStatus('Reconnecting…');
        }, 2000);
      } else if (st === 'failed') {
        setStatus('Reconnecting…');
        scheduleReconnect();
      }
    };

    const offer = await conn.createOffer();
    await conn.setLocalDescription(offer);
    await waitIce(conn);

    const res = await fetch('/offer?session=' + encodeURIComponent(id), {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ sdp: conn.localDescription.sdp }),
    });
    if (!res.ok) {
      setStatus('Signaling failed ' + res.status);
      return null;
    }
    const { sdp } = await res.json();
    await conn.setRemoteDescription({ type: 'answer', sdp });

    video.play().catch(() => setStatus('Click the video to start playback'));
    return conn;
  }

  // 诊断：视频卡顿（waiting/stalled）和恢复（playing）各记一条；每 3 秒记一次播放统计。
  function onVideoEvent(e) {
    emitLog('video ' + e.type + ' t=' + (video.currentTime || 0).toFixed(2));
  }
  // 诊断：WebRTC 接收统计，判断远端链路是不是瓶颈（码率、丢包、RTT、解码帧数）。
  let lastRtc = { bytes: 0, at: 0, lost: 0 };
  async function logRtcStats() {
    const conn = pc;
    if (!conn || closed) return;
    try {
      const report = await conn.getStats();
      let inb = null, pair = null;
      report.forEach((r) => {
        if (r.type === 'inbound-rtp' && r.kind === 'video') inb = r;
        if (r.type === 'candidate-pair' && (r.selected || r.nominated)) pair = r;
      });
      if (!inb && !pair) return;
      const now = Date.now();
      const dt = lastRtc.at ? (now - lastRtc.at) / 1000 : 0;
      const lost = inb && inb.packetsLost ? inb.packetsLost : 0;
      const bytes = inb && inb.bytesReceived ? inb.bytesReceived : 0;
      const kbps = dt > 0 && bytes >= lastRtc.bytes ? Math.round((bytes - lastRtc.bytes) * 8 / dt / 1000) : -1;
      emitLog('rtc kbps=' + kbps
        + ' lost=' + lost + '/' + (lost - lastRtc.lost)
        + ' frames=' + (inb && inb.framesDecoded != null ? inb.framesDecoded : '-')
        + ' dropped=' + (inb && inb.framesDropped != null ? inb.framesDropped : '-')
        + ' jitter=' + (inb && inb.jitter != null ? Math.round(inb.jitter * 1000) + 'ms' : '-')
        + ' rtt=' + (pair && pair.currentRoundTripTime != null ? Math.round(pair.currentRoundTripTime * 1000) + 'ms' : '-'));
      lastRtc = { bytes, at: now, lost };
    } catch (err) {}
  }
  video.addEventListener('waiting', onVideoEvent);
  video.addEventListener('playing', onVideoEvent);
  video.addEventListener('stalled', onVideoEvent);
  const diagTimer = setInterval(() => {
    if (closed) return;
    const vf = video.getVideoPlaybackQuality ? video.getVideoPlaybackQuality().totalVideoFrames : -1;
    emitLog('stats vf=' + vf + ' t=' + (video.currentTime || 0).toFixed(1)
      + ' vw=' + (video.videoWidth || 0) + ' paused=' + video.paused
      + ' state=' + (pc ? pc.connectionState : '-')
      + ' ageMs=' + (hostStats && hostStats.ageMs != null ? hostStats.ageMs : '-'));
    logRtcStats();
  }, 3000);

  video.addEventListener('pointerdown', onPointerDown);
  video.addEventListener('pointerup', onPointerUp);
  video.addEventListener('pointermove', onPointerMove);
  document.addEventListener('wheel', onWheel, { passive: false });
  ime.addEventListener('keydown', onKeyDown);
  ime.addEventListener('paste', onPaste);
  ime.addEventListener('compositionstart', onCompositionStart);
  ime.addEventListener('compositionend', onCompositionEnd);
  ime.addEventListener('input', onInput);

  function close() {
    closed = true;
    video.removeEventListener('pointerdown', onPointerDown);
    video.removeEventListener('pointerup', onPointerUp);
    video.removeEventListener('pointermove', onPointerMove);
    video.removeEventListener('waiting', onVideoEvent);
    video.removeEventListener('playing', onVideoEvent);
    video.removeEventListener('stalled', onVideoEvent);
    clearInterval(diagTimer);
    clearTimeout(wheelLogTimer);
    document.removeEventListener('wheel', onWheel, { passive: false });
    ime.removeEventListener('keydown', onKeyDown);
    ime.removeEventListener('paste', onPaste);
    ime.removeEventListener('compositionstart', onCompositionStart);
    ime.removeEventListener('compositionend', onCompositionEnd);
    ime.removeEventListener('input', onInput);
    clearTimeout(flashTimer);
    if (wheelTimer) clearTimeout(wheelTimer);
    clearTimeout(retryTimer);
    clearTimeout(discTimer);
    retryTimer = 0;
    discTimer = 0;
    wheelTimer = 0;
    wheelPending = null;
    try { if (dc) dc.close(); } catch (err) {}
    try { if (pc) pc.close(); } catch (err) {}
    dc = null;
    pc = null;
    try { video.srcObject = null; } catch (err) {}
    document.body.classList.remove('controlling');
  }

  const ready = start().catch((err) => {
    setStatus(String(err));
    return null;
  });

  return {
    ready,
    close,
    send,
    get pc() { return pc; },
    get dc() { return dc; },
    get seq() { return seq; },
    get hostStats() { return hostStats; },
    get lastSelection() { return lastSelection; },
  };
}
