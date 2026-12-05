package main

import (
	"encoding/json"
	"log"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/webrtc/v4/pkg/media"
)

// session 是一路投屏：一个采集连接 + 一个目标实例（CDP）+ 若干观众。
type session struct {
	id      string
	account string
	cdpURL  string
	cdp     *cdpClient
	cdpMu   sync.Mutex

	capture atomic.Bool
	frames  atomic.Int64
	lastAt  atomic.Int64
	width   atomic.Int32
	height  atomic.Int32
	cropTop atomic.Int32
	metrics atomic.Pointer[pageMetrics]

	mu      sync.Mutex
	viewers map[*viewer]struct{}
}

func newSession(id, account, cdpURL string) *session {
	return &session{
		id:      id,
		account: account,
		cdpURL:  cdpURL,
		viewers: map[*viewer]struct{}{},
	}
}

func (s *session) connectCDP() {
	if s.cdpURL == "" {
		return
	}
	s.cdpMu.Lock()
	defer s.cdpMu.Unlock()
	if s.cdp != nil {
		return
	}
	c, target, err := dialCDP(s.cdpURL)
	if err != nil {
		log.Printf("[%s] CDP 不可用，输入关闭: %v", s.id, err)
		return
	}
	s.cdp = c
	log.Printf("[%s] CDP 已连接: %q %s", s.id, target.Title, target.URL)
	go s.refreshMetrics()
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
		if err := v.track.WriteSample(media.Sample{Data: payload, Duration: 33 * time.Millisecond}); err != nil {
			log.Printf("[%s] 写观众端失败: %v", s.id, err)
		}
	}
}

// refreshMetrics 定期取页面尺寸，算出视频顶部那一段浏览器 chrome 的高度。
func (s *session) refreshMetrics() {
	for {
		if s.cdp == nil || s.cdp.closed.Load() {
			return
		}
		m, err := s.cdp.metrics()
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
	Text   string  `json:"text"`
	Commit *bool   `json:"commit"`
}

var keyTable = map[string]struct {
	code string
	vk   int
	text string
}{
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
}

func (s *session) handleInput(raw []byte) {
	if s.cdp == nil {
		return
	}
	var ev inputEvent
	if err := json.Unmarshal(raw, &ev); err != nil {
		return
	}
	m := s.metrics.Load()
	if m == nil {
		return
	}

	switch ev.Type {
	case "pointer.move":
		x, y, ok := s.toCSS(ev.X, ev.Y, *m)
		if !ok {
			return
		}
		s.cdp.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mouseMoved", "x": x, "y": y, "button": "none", "buttons": 0,
		}, time.Second)

	case "pointer.click":
		x, y, ok := s.toCSS(ev.X, ev.Y, *m)
		if !ok {
			return
		}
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
		s.cdp.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mousePressed", "x": x, "y": y, "button": button,
			"buttons": buttons, "clickCount": count,
		}, time.Second)
		s.cdp.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mouseReleased", "x": x, "y": y, "button": button,
			"buttons": 0, "clickCount": count,
		}, time.Second)

	case "pointer.wheel":
		x, y, ok := s.toCSS(ev.X, ev.Y, *m)
		if !ok {
			return
		}
		s.cdp.call("Input.dispatchMouseEvent", map[string]any{
			"type": "mouseWheel", "x": x, "y": y, "deltaX": ev.DX, "deltaY": ev.DY,
		}, time.Second)

	case "text.insert":
		// 组合输入未确认时不发，避免把拼音写进网页。
		if ev.Commit != nil && !*ev.Commit {
			return
		}
		if ev.Text == "" {
			return
		}
		s.cdp.call("Input.insertText", map[string]any{"text": ev.Text}, 2*time.Second)

	case "key":
		info, ok := keyTable[ev.Key]
		if !ok {
			return
		}
		if ev.Action == "up" {
			s.cdp.call("Input.dispatchKeyEvent", map[string]any{
				"type": "keyUp", "key": ev.Key, "code": info.code,
				"windowsVirtualKeyCode": info.vk, "nativeVirtualKeyCode": info.vk,
			}, time.Second)
			return
		}
		params := map[string]any{
			"type": "keyDown", "key": ev.Key, "code": info.code,
			"windowsVirtualKeyCode": info.vk, "nativeVirtualKeyCode": info.vk,
		}
		if info.text != "" {
			params["text"] = info.text
		}
		s.cdp.call("Input.dispatchKeyEvent", params, time.Second)
		if ev.Action == "press" {
			s.cdp.call("Input.dispatchKeyEvent", map[string]any{
				"type": "keyUp", "key": ev.Key, "code": info.code,
				"windowsVirtualKeyCode": info.vk, "nativeVirtualKeyCode": info.vk,
			}, time.Second)
		}
	}
}

// toCSS 把归一化窗口坐标换成页面 CSS 坐标。
// 视频里包含浏览器 chrome，所以先把顶部那一段减掉。
func (s *session) toCSS(nx, ny float64, m pageMetrics) (float64, float64, bool) {
	w := s.width.Load()
	ht := s.height.Load()
	if w == 0 || ht == 0 || m.CSSWidth == 0 || m.CSSHeight == 0 {
		return 0, 0, false
	}
	dpr := m.DPR
	if dpr <= 0 {
		dpr = float64(w) / m.CSSWidth
	}

	xPx := nx * float64(w)
	yPx := ny * float64(ht)
	top := float64(s.cropTop.Load())
	if top > 0 && yPx < top {
		return 0, 0, false
	}
	return xPx / dpr, (yPx - top) / dpr, true
}
