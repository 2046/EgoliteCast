package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sync"
	"time"
)

// previewHub 现在只负责首页的 Space 目录：
// 每 3 秒（有 SSE 订阅者时）枚举一次，目录变了才推一条 spaces 事件。
// 缩略图不再定时截图——卡片只在首次加载时取一张静态图，避免和投屏抢窗口。
type previewHub struct {
	mu      sync.Mutex
	subs    map[chan []byte]struct{}
	cards   []spaceCard
	catalog string
	last    time.Time
}

func newPreviewHub() *previewHub {
	return &previewHub{subs: map[chan []byte]struct{}{}}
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

// helloJSON 是连接建立时的初始目录。
func (h *previewHub) helloJSON(reg *registry) []byte {
	cards, err := buildSpaces(reg)
	h.mu.Lock()
	if err == nil {
		h.cards = cards
	}
	cards = h.cards
	h.mu.Unlock()
	data, err := json.Marshal(map[string]any{"type": "hello", "spaces": cards})
	if err != nil {
		return nil
	}
	return data
}

// run 每 3 秒枚举一次目录；没有订阅者时完全停下，等下一个观众连上来立即跑一轮。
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
		h.mu.Lock()
		h.last = time.Now()
		h.mu.Unlock()

		cards, err := buildSpaces(reg)
		if err != nil {
			continue
		}
		h.publishCatalog(cards)
	}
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
