package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"image/jpeg"
	"net/http"
	"sync"
	"time"
)

// previewHub 是首页缩略图的单一来源：
//   - 每 3 秒给所有 Space 截一次缩略图（只在有 SSE 订阅者时跑）
//   - 截图哈希和上一张相同就不推送，前端不会重新加载图片
//   - 只有内容真的变了才推 preview 事件；Space 目录变了推 spaces 事件
type previewHub struct {
	mu      sync.Mutex
	snaps   map[string]previewSnap
	subs    map[chan []byte]struct{}
	cards   []spaceCard
	catalog string
	last    time.Time
}

type previewSnap struct {
	jpeg []byte
	hash string
	sig  [sigCols * sigRows]uint8
	at   time.Time
}

const sigCols, sigRows = 16, 10

// previewSignature 把截图压成 16×10 的灰度块，用来判断画面是不是真的变了。
func previewSignature(jpegBytes []byte) ([sigCols * sigRows]uint8, bool) {
	var sig [sigCols * sigRows]uint8
	img, err := jpeg.Decode(bytes.NewReader(jpegBytes))
	if err != nil {
		return sig, false
	}
	b := img.Bounds()
	for gy := 0; gy < sigRows; gy++ {
		for gx := 0; gx < sigCols; gx++ {
			x0 := b.Min.X + b.Dx()*gx/sigCols
			x1 := b.Min.X + b.Dx()*(gx+1)/sigCols
			y0 := b.Min.Y + b.Dy()*gy/sigRows
			y1 := b.Min.Y + b.Dy()*(gy+1)/sigRows
			var sum, n uint64
			for y := y0; y < y1; y++ {
				for x := x0; x < x1; x++ {
					r, g, bl, _ := img.At(x, y).RGBA()
					sum += uint64(r>>8)*3 + uint64(g>>8)*6 + uint64(bl>>8)
					n++
				}
			}
			if n > 0 {
				sig[gy*sigCols+gx] = uint8(sum / (n * 10))
			}
		}
	}
	return sig, true
}

// signatureChanged 至少两个块亮度差超过 12 才算内容变了：
// 光标闪烁只会动一个块的几个像素，不该让缩略图重新加载。
func signatureChanged(a, b [sigCols * sigRows]uint8) bool {
	strong := 0
	for i := range a {
		d := int(a[i]) - int(b[i])
		if d < 0 {
			d = -d
		}
		if d > 12 {
			strong++
			if strong >= 2 {
				return true
			}
		}
	}
	return false
}

func newPreviewHub() *previewHub {
	return &previewHub{
		snaps: map[string]previewSnap{},
		subs:  map[chan []byte]struct{}{},
	}
}

func (h *previewHub) snapshot(id string) ([]byte, string, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	s, ok := h.snaps[id]
	if !ok {
		return nil, "", false
	}
	return s.jpeg, s.hash, true
}

// store 保存一张截图；和上一张相比画面没变时返回 changed=false。
func (h *previewHub) store(id string, jpeg []byte) (bool, string) {
	sum := sha256.Sum256(jpeg)
	hash := hex.EncodeToString(sum[:8])
	sig, sigOK := previewSignature(jpeg)
	h.mu.Lock()
	defer h.mu.Unlock()
	if old, ok := h.snaps[id]; ok {
		if sigOK && old.sig != ([sigCols * sigRows]uint8{}) && !signatureChanged(old.sig, sig) {
			return false, hash
		}
		if !sigOK && old.hash == hash {
			return false, hash
		}
	}
	h.snaps[id] = previewSnap{jpeg: jpeg, hash: hash, sig: sig, at: time.Now()}
	return true, hash
}

func (h *previewHub) subscribe() chan []byte {
	ch := make(chan []byte, 16)
	h.mu.Lock()
	h.subs[ch] = struct{}{}
	h.mu.Unlock()
	return ch
}

func (h *previewHub) unsubscribe(ch chan []byte) {
	h.mu.Lock()
	delete(h.subs, ch)
	h.mu.Unlock()
}

func (h *previewHub) hasSubs() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.subs) > 0
}

// broadcast 推一条 JSON 事件。订阅者读不过来就丢掉这条，轮询不能因此阻塞。
func (h *previewHub) broadcast(v any) {
	data, err := json.Marshal(v)
	if err != nil {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	for ch := range h.subs {
		select {
		case ch <- data:
		default:
		}
	}
}

// helloJSON 是连接建立时的初始快照：目录 + 每张缩略图的当前版本。
func (h *previewHub) helloJSON(reg *registry) []byte {
	cards, err := buildSpaces(reg)
	h.mu.Lock()
	if err == nil {
		h.cards = cards
	}
	cards = h.cards
	versions := make(map[string]string, len(h.snaps))
	for id, s := range h.snaps {
		versions[id] = s.hash
	}
	h.mu.Unlock()
	data, err := json.Marshal(map[string]any{
		"type": "hello", "spaces": cards, "previews": versions,
	})
	if err != nil {
		return nil
	}
	return data
}

// run 每 3 秒轮询一次；没有订阅者时完全停下，等下一个观众连上来立即跑一轮。
func (h *previewHub) run(reg *registry) {
	for {
		time.Sleep(time.Second)
		h.mu.Lock()
		last := h.last
		h.mu.Unlock()
		if time.Since(last) < 3*time.Second {
			continue
		}
		if !h.hasSubs() {
			h.mu.Lock()
			h.last = time.Time{}
			h.mu.Unlock()
			continue
		}
		h.poll(reg)
	}
}

func (h *previewHub) poll(reg *registry) {
	h.mu.Lock()
	h.last = time.Now()
	h.mu.Unlock()

	cards, err := buildSpaces(reg)
	if err != nil {
		return
	}
	h.publishCatalog(cards)

	var wg sync.WaitGroup
	for _, card := range cards {
		// 正在投屏的 Space 不截预览：观看端看的是视频流，卡片预览被浮层盖住；
		// 而 CDP 截图和 ScreenCaptureKit 抢同一个窗口，会让视频每 3 秒闪一下。
		if s := reg.get(card.ID); s != nil && s.capture.Load() {
			continue
		}
		wg.Add(1)
		go func(card spaceCard) {
			defer wg.Done()
			jpeg, err := capturePreview(card)
			if err != nil || len(jpeg) == 0 {
				return
			}
			if changed, hash := h.store(card.ID, jpeg); changed {
				h.broadcast(map[string]any{"type": "preview", "id": card.ID, "hash": hash})
			}
		}(card)
	}
	wg.Wait()
}

func (h *previewHub) publishCatalog(cards []spaceCard) {
	data, err := json.Marshal(cards)
	if err != nil {
		return
	}
	h.mu.Lock()
	changed := string(data) != h.catalog
	h.catalog = string(data)
	h.cards = cards
	alive := make(map[string]struct{}, len(cards))
	for _, c := range cards {
		alive[c.ID] = struct{}{}
	}
	for id := range h.snaps {
		if _, ok := alive[id]; !ok {
			delete(h.snaps, id)
		}
	}
	h.mu.Unlock()

	if changed {
		h.broadcast(map[string]any{"type": "spaces", "spaces": cards})
	}
}

// handleEvents 是首页订阅的 SSE 端点。
func handleEvents(reg *registry, hub *previewHub) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		fl, ok := w.(http.Flusher)
		if !ok {
			http.Error(w, "streaming unsupported", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-Accel-Buffering", "no")
		ch := hub.subscribe()
		defer hub.unsubscribe(ch)

		if hello := hub.helloJSON(reg); hello != nil {
			fmt.Fprintf(w, "data: %s\n\n", hello)
			fl.Flush()
		}

		ping := time.NewTicker(15 * time.Second)
		defer ping.Stop()
		for {
			select {
			case msg := <-ch:
				fmt.Fprintf(w, "data: %s\n\n", msg)
				fl.Flush()
			case <-ping.C:
				fmt.Fprint(w, ": ping\n\n")
				fl.Flush()
			case <-r.Context().Done():
				return
			}
		}
	}
}
