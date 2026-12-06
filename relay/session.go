package main

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"log"
	"math"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

// session 是一路投屏：一个采集连接 + 一个目标实例（CDP）+ 若干观众。
type session struct {
	id      string
	account string
	cdpURL  string
	cdp     atomic.Pointer[cdpClient]

	owner string
	token string

	devMu   sync.Mutex
	devices map[string]time.Time

	captureMu   sync.Mutex
	captureConn net.Conn

	cdpOnce sync.Once

	started time.Time

	titleMu   sync.Mutex
	pageTitle string

	// 预览截图缓存：3 秒内复用；prevMu 同时用来串行化并发截图请求。
	prevMu   sync.Mutex
	prevJPEG []byte
	prevAt   time.Time

	statsMu     sync.Mutex
	stats       captureStats
	lastClick   string
	lastClickAt string

	capture atomic.Bool
	frames  atomic.Int64
	lastAt  atomic.Int64
	width   atomic.Int32
	height  atomic.Int32
	cropTop atomic.Int32
	metrics atomic.Pointer[pageMetrics]

	// 自适应码率：按观众端 RTCP 报告的丢包调整，下发给采集端。
	maxBitrate atomic.Int64
	curBitrate atomic.Int64
	lastAdapt  atomic.Int64

	// 滚轮泵：data channel 的回调是串行的，每次滚轮都同步等 CDP 往返会把后面的输入堵住。
	// 这里只把增量累加起来再踢一下泵，泵保证同一时刻只有一个 CDP 调用在途。
	wheelMu   sync.Mutex
	wheelDX   float64
	wheelDY   float64
	wheelX    float64
	wheelY    float64
	wheelHas  bool
	wheelKick chan struct{}

	mu      sync.Mutex
	viewers map[*viewer]struct{}
}

func newSession(id, account, cdpURL string) *session {
	return &session{
		id:        id,
		account:   account,
		owner:     account,
		cdpURL:    cdpURL,
		started:   time.Now(),
		devices:   map[string]time.Time{},
		viewers:   map[*viewer]struct{}{},
		wheelKick: make(chan struct{}, 1),
	}
}

func (s *session) startCDP() {
	if s.cdpURL == "" {
		return
	}
	s.cdpOnce.Do(func() {
		go s.ensureCDP()
		go s.refreshMetrics()
		go s.refreshTitle()
		go s.wheelPump()
	})
}

// ensureCDP 维持一条 CDP 连接；断了就每 3 秒重试一次。
func (s *session) ensureCDP() {
	if s.cdpURL == "" {
		return
	}
	for {
		c := s.cdp.Load()
		if c == nil || c.closed.Load() {
			if c2, target, err := dialCDP(s.cdpURL); err != nil {
				log.Printf("[%s] CDP 不可用，3 秒后重试: %v", s.id, err)
			} else {
				s.cdp.Store(c2)
				if target.Title != "" {
					s.setPageTitle(target.Title)
				}
				log.Printf("[%s] CDP 已连接: %q %s", s.id, target.Title, target.URL)
			}
		}
		time.Sleep(3 * time.Second)
	}
}

func (s *session) setPageTitle(t string) {
	s.titleMu.Lock()
	s.pageTitle = t
	s.titleMu.Unlock()
}

// title 返回当前页面标题，供 /sessions 展示。
func (s *session) title() string {
	s.titleMu.Lock()
	defer s.titleMu.Unlock()
	return s.pageTitle
}

// refreshTitle 每 5 秒用 CDP 读一次 document.title：
// dialCDP 拿到的 target.Title 只在连接那一刻是新的，页面导航后它不会变。
func (s *session) refreshTitle() {
	for {
		c := s.cdp.Load()
		if c != nil && !c.closed.Load() {
			if t, err := pageTitle(c); err == nil && t != "" {
				s.setPageTitle(t)
			}
		}
		time.Sleep(5 * time.Second)
	}
}

func pageTitle(c *cdpClient) (string, error) {
	raw, err := c.call("Runtime.evaluate", map[string]any{
		"expression": "document.title", "returnByValue": true,
	}, 2*time.Second)
	if err != nil {
		return "", err
	}
	var res struct {
		Result struct {
			Value string `json:"value"`
		} `json:"result"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return "", err
	}
	return res.Result.Value, nil
}

// preview 返回会话页面的 JPEG 截图（只截视口）。
// 3 秒内复用缓存；prevMu 在截图期间是持着的，所以并发请求会串行等同一个结果。
func (s *session) preview() ([]byte, error) {
	s.prevMu.Lock()
	defer s.prevMu.Unlock()

	if len(s.prevJPEG) > 0 && time.Since(s.prevAt) < 3*time.Second {
		return s.prevJPEG, nil
	}

	c := s.cdp.Load()
	if c == nil || c.closed.Load() {
		return nil, fmt.Errorf("CDP 不可用")
	}
	raw, err := c.call("Page.captureScreenshot", previewParams(c), 3*time.Second)
	if err != nil {
		return nil, err
	}
	var res struct {
		Data string `json:"data"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return nil, err
	}
	jpeg, err := base64.StdEncoding.DecodeString(res.Data)
	if err != nil {
		return nil, fmt.Errorf("截图解码失败: %w", err)
	}
	if len(jpeg) == 0 {
		return nil, fmt.Errorf("截图为空")
	}
	s.prevJPEG = jpeg
	s.prevAt = time.Now()
	return jpeg, nil
}

func (s *session) broadcast(hdr frameHeader, payload []byte) {
	s.frames.Add(1)
	s.lastAt.Store(time.Now().UnixNano())
	if hdr.W > 0 {
		s.width.Store(int32(hdr.W))
		s.height.Store(int32(hdr.H))
	}

	s.mu.Lock()
	vs := make([]*viewer, 0, len(s.viewers))
	for v := range s.viewers {
		vs = append(vs, v)
	}
	s.mu.Unlock()

	for _, v := range vs {
		if hdr.Key {
			v.needKey.Store(false)
		}
		// 新观众从关键帧开始，否则会一直解不出画面。
		if v.needKey.Load() {
			continue
		}
		start := time.Now()
		err := v.track.WriteSample(media.Sample{Data: payload, Duration: 33 * time.Millisecond})
		if d := time.Since(start); d > 100*time.Millisecond {
			// 观众端慢/链路拥塞时，这里会等网络发送；记一条便于对照画面卡顿。
			log.Printf("[%s] 写观众端耗时 %dms", s.id, d.Milliseconds())
		}
		if err != nil {
			log.Printf("[%s] 写观众端失败: %v", s.id, err)
		} else if !v.firstFrame.Swap(true) {
			log.Printf("[%s] 观众端首帧已发送", s.id)
		}
	}
}

// refreshMetrics 定期取页面尺寸，算出视频顶部那一段浏览器 chrome 的高度。
func (s *session) refreshMetrics() {
	for {
		c := s.cdp.Load()
		if c == nil || c.closed.Load() {
			time.Sleep(time.Second)
			continue
		}
		m, err := c.metrics()
		if err != nil {
			log.Printf("[%s] 取页面度量失败: %v", s.id, err)
		} else {
			s.metrics.Store(&m)

			w := float64(s.width.Load())
			ht := float64(s.height.Load())
			dpr := m.DPR
			if dpr <= 0 && m.CSSWidth > 0 && w > 0 {
				dpr = w / m.CSSWidth
			}
			crop := 0.0
			if ht > 0 && m.CSSHeight > 0 && dpr > 0 {
				crop = ht - m.CSSHeight*dpr
			}
			if crop < 0 {
				crop = 0
			}
			s.cropTop.Store(int32(crop))
		}
		time.Sleep(3 * time.Second)
	}
}

func (s *session) snapshot() map[string]any {
	s.mu.Lock()
	viewers := len(s.viewers)
	s.mu.Unlock()

	s.statsMu.Lock()
	profile := s.stats.Profile
	s.statsMu.Unlock()

	last := s.lastAt.Load()
	agoMs := int64(-1)
	if last > 0 {
		agoMs = time.Since(time.Unix(0, last)).Milliseconds()
	}

	state := "idle"
	if s.capture.Load() {
		state = "live"
	}
	return map[string]any{
		"id":             s.id,
		"account":        s.account,
		"state":          state,
		"capture":        s.capture.Load(),
		"frames":         s.frames.Load(),
		"viewers":        viewers,
		"width":          s.width.Load(),
		"height":         s.height.Load(),
		"lastFrameAgoMs": agoMs,
		"profile":        profile,
		"title":          s.title(),
	}
}

// --- 输入 ---

// 与 protocol/schema/input.schema.json 对应。
type inputEvent struct {
	V      int     `json:"v"`
	Seq    int64   `json:"seq"`
	Type   string  `json:"type"`
	T      string  `json:"t"`
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	DX     float64 `json:"dx"`
	DY     float64 `json:"dy"`
	Button string  `json:"button"`
	Count  int     `json:"count"`
	Key    string  `json:"key"`
	Action string  `json:"action"`
	// CDP 修饰键位掩码：Alt=1、Ctrl=2、Meta=4、Shift=8。
	Modifiers int    `json:"modifiers"`
	Text      string `json:"text"`
	Commit    *bool  `json:"commit"`
}

// queueWheel 只记录增量并踢一下泵，不在 data channel 回调里等 CDP 往返。
// 增量封顶：快速滚动时不在队列里攒出一大段「迟到」的滚动，松手后最多补两屏。
func (s *session) queueWheel(ev inputEvent) {
	const maxPending = 2000
	s.wheelMu.Lock()
	if s.wheelHas {
		s.wheelDX += ev.DX
		s.wheelDY += ev.DY
	} else {
		s.wheelDX, s.wheelDY = ev.DX, ev.DY
	}
	s.wheelDX = math.Max(-maxPending, math.Min(maxPending, s.wheelDX))
	s.wheelDY = math.Max(-maxPending, math.Min(maxPending, s.wheelDY))
	s.wheelX, s.wheelY = ev.X, ev.Y
	s.wheelHas = true
	s.wheelMu.Unlock()
	select {
	case s.wheelKick <- struct{}{}:
	default:
	}
}

// wheelPump 消费累积的滚轮增量：同一时刻只有一个 CDP 调用在途，
// 期间到达的事件会合并进下一次派发，不会在输入通道里排队。
func (s *session) wheelPump() {
	for range s.wheelKick {
		s.wheelMu.Lock()
		dx, dy, x, y, has := s.wheelDX, s.wheelDY, s.wheelX, s.wheelY, s.wheelHas
		s.wheelHas = false
		s.wheelDX, s.wheelDY = 0, 0
		s.wheelMu.Unlock()
		if !has {
			continue
		}
		c := s.cdp.Load()
		if c == nil {
			continue
		}
		m := s.metrics.Load()
		if m == nil {
			continue
		}
		cx, cy, ok := s.toCSS(x, y, *m)
		if !ok {
			continue
		}
		start := time.Now()
		c.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mouseWheel", "x": cx, "y": cy,
			"deltaX": clampWheel(dx), "deltaY": clampWheel(dy),
		}, time.Second)
		// 派发超过 150ms 说明目标页主线程忙，记一条，便于判断卡顿在输入还是视频。
		if d := time.Since(start); d > 150*time.Millisecond {
			log.Printf("[%s] 滚轮派发耗时 %dms（dx=%.0f dy=%.0f）", s.id, d.Milliseconds(), dx, dy)
		}
	}
}

// clampWheel 把滚轮增量钳到 [-1000, 1000]。NaN / ±Inf 一律当 0。
// JSON 里的 null 解成 float64 的零值，也不会进 IsNaN 分支，两端都安全。
func clampWheel(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return 0
	}
	return math.Max(-1000, math.Min(1000, v))
}

// keyInfo 是一个键的 CDP 描述。
type keyInfo struct {
	code string
	vk   int
	text string
}

var keyTable = map[string]keyInfo{
	"Enter":      {"Enter", 13, "\r"},
	"Tab":        {"Tab", 9, ""},
	"Backspace":  {"Backspace", 8, ""},
	"Escape":     {"Escape", 27, ""},
	"Delete":     {"Delete", 46, ""},
	"ArrowLeft":  {"ArrowLeft", 37, ""},
	"ArrowUp":    {"ArrowUp", 38, ""},
	"ArrowRight": {"ArrowRight", 39, ""},
	"ArrowDown":  {"ArrowDown", 40, ""},
	"Home":       {"Home", 36, ""},
	"End":        {"End", 35, ""},
	"PageUp":     {"PageUp", 33, ""},
	"PageDown":   {"PageDown", 34, ""},
}

// deriveKey 处理单个字母 / 数字：a-z → KeyA/65…，0-9 → Digit0/48…
// 快捷键（⌘A 之类）只要 key + code + vk，不带 text，否则会把字符插进页面。
func deriveKey(k string) (keyInfo, bool) {
	if len(k) != 1 {
		return keyInfo{}, false
	}
	c := k[0]
	switch {
	case c >= 'a' && c <= 'z':
		return keyInfo{code: "Key" + strings.ToUpper(k), vk: int(c-'a') + 65}, true
	case c >= 'A' && c <= 'Z':
		l := strings.ToLower(k)
		return keyInfo{code: "Key" + k, vk: int(c-'A') + 65, text: l}, true
	case c >= '0' && c <= '9':
		return keyInfo{code: "Digit" + k, vk: int(c-'0') + 48}, true
	}
	return keyInfo{}, false
}

func (s *session) handleInput(raw []byte, v *viewer) {
	c := s.cdp.Load()
	if c == nil {
		return
	}
	var ev inputEvent
	if err := json.Unmarshal(raw, &ev); err != nil {
		return
	}
	m := s.metrics.Load()
	if m == nil {
		log.Printf("[%s] 输入被丢弃：还没有页面度量", s.id)
		return
	}

	switch ev.Type {
	case "pointer.move":
		x, y, ok := s.toCSS(ev.X, ev.Y, *m)
		if !ok {
			return
		}
		c.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mouseMoved", "x": x, "y": y, "button": "none", "buttons": 0,
		}, time.Second)

	case "pointer.click":
		x, y, ok := s.toCSS(ev.X, ev.Y, *m)
		if !ok {
			log.Printf("[%s] 点击被丢弃：没有页面视口尺寸", s.id)
			s.recordClick("丢弃（无视口尺寸）")
			return
		}
		log.Printf("[%s] 点击 %.3f,%.3f → CSS %.1f,%.1f（button=%s）", s.id, ev.X, ev.Y, x, y, ev.Button)
		s.recordClick(fmt.Sprintf("%.3f,%.3f → %.0f,%.0f", ev.X, ev.Y, x, y))
		button := ev.Button
		if button == "" {
			button = "left"
		}
		count := ev.Count
		if count == 0 {
			count = 1
		}
		buttons := 1
		if button == "right" {
			buttons = 2
		}
		c.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mousePressed", "x": x, "y": y, "button": button,
			"buttons": buttons, "clickCount": count,
		}, time.Second)
		c.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mouseReleased", "x": x, "y": y, "button": button,
			"buttons": 0, "clickCount": count,
		}, time.Second)

	case "pointer.wheel":
		s.queueWheel(ev)

	case "text.insert":
		// 组合输入未确认时不发，避免把拼音写进网页。
		if ev.Commit != nil && !*ev.Commit {
			return
		}
		if ev.Text == "" {
			return
		}
		c.call("Input.insertText", map[string]any{"text": ev.Text}, 2*time.Second)

	case "key":
		info, ok := keyTable[ev.Key]
		if !ok {
			info, ok = deriveKey(ev.Key)
		}
		if !ok {
			return
		}
		mods := ev.Modifiers & 0xF
		if ev.Action == "up" {
			c.call("Input.dispatchKeyEvent", map[string]any{
				"type": "keyUp", "key": ev.Key, "code": info.code,
				"windowsVirtualKeyCode": info.vk, "nativeVirtualKeyCode": info.vk,
				"modifiers": mods,
			}, time.Second)
			return
		}
		params := map[string]any{
			"type": "keyDown", "key": ev.Key, "code": info.code,
			"windowsVirtualKeyCode": info.vk, "nativeVirtualKeyCode": info.vk,
			"modifiers": mods,
		}
		if info.text != "" {
			params["text"] = info.text
		}
		// ⌘A / Ctrl+A：Chrome 的 CDP 只发 keyDown + modifiers 不会真的全选，
		// 必须在同一次调用里带上 editing command。
		if info.code == "KeyA" && mods&(2|4) != 0 {
			params["commands"] = []string{"selectAll"}
		}
		c.call("Input.dispatchKeyEvent", params, time.Second)
		if ev.Action == "press" {
			c.call("Input.dispatchKeyEvent", map[string]any{
				"type": "keyUp", "key": ev.Key, "code": info.code,
				"windowsVirtualKeyCode": info.vk, "nativeVirtualKeyCode": info.vk,
				"modifiers": mods,
			}, time.Second)
		}

	case "clipboard.copy":
		// 取远端页面当前选区，只回给发起请求的这个观众。
		text, err := selectionText(c)
		if err != nil {
			log.Printf("[%s] 取选区失败: %v", s.id, err)
			return
		}
		sendToViewer(v, map[string]any{"type": "clipboard.text", "text": text})
	}
}

// selectionText 取远端页面当前选区的文字。
//
// <input>/<textarea> 里选中文字时 window.getSelection() 是空的（表单控件的选区在 shadow 里），
// 所以补一条表单分支；两处都没有就返回空串。
func selectionText(c *cdpClient) (string, error) {
	const expr = `(() => {
		const sel = window.getSelection ? window.getSelection().toString() : '';
		if (sel) return sel;
		const el = document.activeElement;
		if (el && (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') &&
			typeof el.selectionStart === 'number' && el.selectionEnd > el.selectionStart) {
			return el.value.substring(el.selectionStart, el.selectionEnd);
		}
		return '';
	})()`
	raw, err := c.call("Runtime.evaluate", map[string]any{
		"expression": expr, "returnByValue": true,
	}, 2*time.Second)
	if err != nil {
		return "", err
	}
	var res struct {
		Result struct {
			Value string `json:"value"`
		} `json:"result"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return "", err
	}
	text := res.Result.Value
	const maxRunes = 20000
	if r := []rune(text); len(r) > maxRunes {
		text = string(r[:maxRunes])
	}
	return text, nil
}

// sendToViewer 只回给一个观众。统计那条走广播，剪贴板回传不能复用。
func sendToViewer(v *viewer, msg map[string]any) {
	if v == nil || v.dc == nil || v.dc.ReadyState() != webrtc.DataChannelStateOpen {
		return
	}
	payload, err := json.Marshal(msg)
	if err != nil {
		return
	}
	if err := v.dc.SendText(string(payload)); err != nil {
		log.Printf("回传给观众失败: %v", err)
	}
}

// --- 采集侧统计 ---

type captureStats struct {
	App, Title                     string
	PID, WindowID                  int
	Width, Height                  int
	FramesIn, FramesOut, Keyframes int
	EncodeP50, EncodeP95           float64
	Uptime                         int
	Profile                        string
	Bitrate                        int
	Updated                        time.Time
}

func (s *session) applyStats(raw []byte) {
	var st struct {
		App       string  `json:"app"`
		Title     string  `json:"title"`
		PID       int     `json:"pid"`
		WindowID  int     `json:"windowId"`
		Width     int     `json:"width"`
		Height    int     `json:"height"`
		FramesIn  int     `json:"framesIn"`
		FramesOut int     `json:"framesOut"`
		Keyframes int     `json:"keyframes"`
		EncodeP50 float64 `json:"encodeP50"`
		EncodeP95 float64 `json:"encodeP95"`
		Uptime    int     `json:"uptime"`
		Profile   string  `json:"profile"`
		Bitrate   int     `json:"bitrate"`
	}
	if json.Unmarshal(raw, &st) != nil {
		return
	}
	if st.Bitrate > 0 {
		s.maxBitrate.Store(int64(st.Bitrate))
		if s.curBitrate.Load() == 0 {
			s.curBitrate.Store(int64(st.Bitrate))
		}
	}
	if s.stats.Updated.IsZero() {
		log.Printf("[%s] 采集统计已就绪: %s — %q %dx%d", s.id, st.App, st.Title, st.Width, st.Height)
	}
	s.statsMu.Lock()
	s.stats = captureStats{
		App: st.App, Title: st.Title, PID: st.PID, WindowID: st.WindowID,
		Width: st.Width, Height: st.Height,
		FramesIn: st.FramesIn, FramesOut: st.FramesOut, Keyframes: st.Keyframes,
		EncodeP50: st.EncodeP50, EncodeP95: st.EncodeP95,
		Uptime: st.Uptime, Profile: st.Profile, Updated: time.Now(),
	}
	s.statsMu.Unlock()
	s.broadcastStats()
}

// broadcastStats 把采集、输入和会话状态合成一条消息发给观众端。
func (s *session) broadcastStats() {
	s.mu.Lock()
	vs := make([]*viewer, 0, len(s.viewers))
	for v := range s.viewers {
		vs = append(vs, v)
	}
	viewers := len(s.viewers)
	s.mu.Unlock()

	s.statsMu.Lock()
	st := s.stats
	lastClick, lastClickAt := s.lastClick, s.lastClickAt
	s.statsMu.Unlock()

	fps := 0.0
	if st.Uptime > 0 {
		fps = float64(st.FramesIn) / float64(st.Uptime)
	}
	fps = float64(int(fps*10+0.5)) / 10

	m := s.metrics.Load()
	dpr, viewportW, viewportH := 0.0, 0.0, 0.0
	if m != nil {
		dpr, viewportW, viewportH = m.DPR, m.CSSWidth, m.CSSHeight
	}

	last := s.lastAt.Load()
	frameAge := int64(-1)
	if last > 0 {
		frameAge = time.Since(time.Unix(0, last)).Milliseconds()
	}

	msg := map[string]any{
		"type":    "stats",
		"session": s.id,
		"account": s.account,
		"viewers": viewers,
		"uptime":  int(time.Since(s.started).Seconds()),
		"ageMs":   frameAge,
		"capture": map[string]any{
			"app": st.App, "title": st.Title, "pid": st.PID, "windowId": st.WindowID,
			"width": st.Width, "height": st.Height, "fps": fps,
			"framesIn": st.FramesIn, "framesOut": st.FramesOut, "keyframes": st.Keyframes,
			"encodeP50": st.EncodeP50, "encodeP95": st.EncodeP95,
			"profile": st.Profile,
		},
		"input": map[string]any{
			"viewportW": viewportW, "viewportH": viewportH, "dpr": dpr,
			"lastClick": lastClick, "lastClickAt": lastClickAt,
		},
	}
	payload, _ := json.Marshal(msg)
	for _, v := range vs {
		if v.dc == nil {
			continue
		}
		if v.dc.ReadyState() != webrtc.DataChannelStateOpen {
			continue
		}
		if err := v.dc.SendText(string(payload)); err != nil {
			log.Printf("[%s] 统计下发失败: %v", s.id, err)
		}
	}
}

func (s *session) recordClick(text string) {
	s.statsMu.Lock()
	s.lastClick = text
	s.lastClickAt = time.Now().Format("15:04:05")
	s.statsMu.Unlock()
}

// toCSS 把归一化坐标换成页面 CSS 坐标。
// 采集端已经把画面裁到页面内容区，所以直接乘视口尺寸；
// 不用采集像素或 devicePixelRatio：输出可能被缩放过，那个比例不可靠。
func (s *session) toCSS(nx, ny float64, m pageMetrics) (float64, float64, bool) {
	if m.CSSWidth <= 0 || m.CSSHeight <= 0 {
		return 0, 0, false
	}
	return nx * m.CSSWidth, ny * m.CSSHeight, true
}

// --- 设备凭证（capability 模式） ---

func (s *session) hasDevice(r *http.Request) bool {
	cookie, err := r.Cookie("egolite_" + s.id)
	if err != nil || cookie.Value == "" {
		return false
	}
	s.devMu.Lock()
	defer s.devMu.Unlock()
	_, ok := s.devices[cookie.Value]
	return ok
}

// consumeToken 校验一次性 token，成功则发放设备凭证并写 cookie。
func (s *session) consumeToken(w http.ResponseWriter, token string) bool {
	if token == "" || s.token == "" || token != s.token {
		return false
	}
	secret := randomSecret()
	if secret == "" {
		return false
	}
	s.devMu.Lock()
	s.devices[secret] = time.Now()
	s.devMu.Unlock()

	http.SetCookie(w, &http.Cookie{
		Name:     "egolite_" + s.id,
		Value:    secret,
		Path:     "/",
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
		MaxAge:   60 * 60 * 24 * 365,
	})
	return true
}

func (s *session) deviceCount() int {
	s.devMu.Lock()
	defer s.devMu.Unlock()
	return len(s.devices)
}

// sendControl 往采集端写一条控制帧（force-key / set-bitrate）。
func (s *session) sendControl(payload map[string]any) {
	s.captureMu.Lock()
	defer s.captureMu.Unlock()
	if s.captureConn == nil {
		return
	}
	header, err := json.Marshal(payload)
	if err != nil {
		return
	}
	buf := make([]byte, 8+len(header))
	binary.BigEndian.PutUint32(buf[0:4], uint32(len(header)))
	binary.BigEndian.PutUint32(buf[4:8], uint32(len(header)))
	copy(buf[8:], header)
	if _, err := s.captureConn.Write(buf); err != nil {
		log.Printf("[%s] 写控制帧失败: %v", s.id, err)
	}
}

// requestKeyframe 让采集端立刻出一个关键帧，新观众不用等 GOP。
func (s *session) requestKeyframe() {
	s.sendControl(map[string]any{"v": 0, "kind": "force-key"})
}

// adaptBitrate 根据观众端报告的丢包率调整编码码率。
// lost 是 0–1 的比例；同一会话最多每秒调一次，变化不到 15% 不下发。
func (s *session) adaptBitrate(lost float64) {
	max := s.maxBitrate.Load()
	if max <= 0 {
		return
	}
	now := time.Now().UnixNano()
	last := s.lastAdapt.Load()
	if now-last < int64(time.Second) {
		return
	}
	if !s.lastAdapt.CompareAndSwap(last, now) {
		return
	}
	cur := s.curBitrate.Load()
	if cur <= 0 {
		cur = max
	}
	target := cur
	switch {
	case lost >= 0.20:
		// 链路已经明显撑不住：直接砍半，别一秒 20% 慢慢探。
		target = cur / 2
	case lost >= 0.05:
		target = cur * 7 / 10
	case lost <= 0.01:
		target = cur * 11 / 10
	default:
		return
	}
	if target > max {
		target = max
	}
	if target < 700_000 {
		target = 700_000
	}
	if target == cur {
		return
	}
	diff := target - cur
	if diff < 0 {
		diff = -diff
	}
	s.curBitrate.Store(target)
	if float64(diff)/float64(cur) >= 0.15 {
		log.Printf("[%s] 自适应码率 → %dkbps（丢包 %.1f%%）", s.id, target/1000, lost*100)
		s.sendControl(map[string]any{"v": 0, "kind": "set-bitrate", "bps": target})
	}
}
