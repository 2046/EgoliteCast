package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

type cdpTarget struct {
	ID    string `json:"id"`
	Type  string `json:"type"`
	URL   string `json:"url"`
	Title string `json:"title"`
	WS    string `json:"webSocketDebuggerUrl"`
}

type pageMetrics struct {
	CSSWidth  float64
	CSSHeight float64
	DPR       float64
}

// cdpClient 是最小可用的 DevTools 客户端：调用、超时、读循环。
type cdpClient struct {
	conn      *websocket.Conn
	writeMu   sync.Mutex
	pendingMu sync.Mutex
	pending   map[int64]chan json.RawMessage
	nextID    atomic.Int64
	closed    atomic.Bool
}

func dialCDP(base string) (*cdpClient, cdpTarget, error) {
	// 直接给了 ws:// 就不去读 /json/list：Space 场景下采集连的就是某个 tab 的 ws。
	if strings.HasPrefix(base, "ws://") || strings.HasPrefix(base, "wss://") {
		c, err := dialWS(base)
		if err != nil {
			return nil, cdpTarget{}, fmt.Errorf("连接 CDP 失败: %w", err)
		}
		return c, cdpTarget{WS: base}, nil
	}

	client := &http.Client{Timeout: 3 * time.Second}
	resp, err := client.Get(base + "/json/list")
	if err != nil {
		return nil, cdpTarget{}, fmt.Errorf("读取 target 列表失败: %w", err)
	}
	defer resp.Body.Close()

	var targets []cdpTarget
	if err := json.NewDecoder(resp.Body).Decode(&targets); err != nil {
		return nil, cdpTarget{}, fmt.Errorf("target 列表解析失败: %w", err)
	}

	var picked *cdpTarget
	for i := range targets {
		if targets[i].Type == "page" && targets[i].WS != "" {
			picked = &targets[i]
			break
		}
	}
	if picked == nil {
		return nil, cdpTarget{}, fmt.Errorf("没有可用的 page target")
	}

	conn, _, err := websocket.DefaultDialer.Dial(picked.WS, nil)
	if err != nil {
		return nil, cdpTarget{}, fmt.Errorf("连接 CDP 失败: %w", err)
	}

	c := &cdpClient{
		conn:    conn,
		pending: make(map[int64]chan json.RawMessage),
	}
	go c.readLoop()
	return c, *picked, nil
}

// dialWS 直接连一个 CDP WebSocket（页面级或浏览器级都行）。
func dialWS(wsURL string) (*cdpClient, error) {
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		return nil, err
	}
	c := &cdpClient{conn: conn, pending: make(map[int64]chan json.RawMessage)}
	go c.readLoop()
	return c, nil
}

func (c *cdpClient) close() {
	c.closed.Store(true)
	_ = c.conn.Close()
}

func (c *cdpClient) readLoop() {
	for {
		_, data, err := c.conn.ReadMessage()
		if err != nil {
			c.closed.Store(true)
			return
		}
		var msg struct {
			ID     int64           `json:"id"`
			Result json.RawMessage `json:"result"`
			Error  *struct {
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := json.Unmarshal(data, &msg); err != nil || msg.ID == 0 {
			continue
		}

		c.pendingMu.Lock()
		ch := c.pending[msg.ID]
		delete(c.pending, msg.ID)
		c.pendingMu.Unlock()
		if ch == nil {
			continue
		}
		if msg.Error != nil {
			ch <- nil
		} else {
			ch <- msg.Result
		}
	}
}

func (c *cdpClient) call(method string, params any, timeout time.Duration) (json.RawMessage, error) {
	if c.closed.Load() {
		return nil, fmt.Errorf("CDP 已断开")
	}
	id := c.nextID.Add(1)
	ch := make(chan json.RawMessage, 1)

	c.pendingMu.Lock()
	c.pending[id] = ch
	c.pendingMu.Unlock()

	msg := map[string]any{"id": id, "method": method}
	if params != nil {
		msg["params"] = params
	}

	c.writeMu.Lock()
	err := c.conn.WriteJSON(msg)
	c.writeMu.Unlock()
	if err != nil {
		return nil, err
	}

	select {
	case result := <-ch:
		if result == nil {
			return nil, fmt.Errorf("%s 返回错误", method)
		}
		return result, nil
	case <-time.After(timeout):
		c.pendingMu.Lock()
		delete(c.pending, id)
		c.pendingMu.Unlock()
		return nil, fmt.Errorf("%s 超时", method)
	}
}

func (c *cdpClient) metrics() (pageMetrics, error) {
	raw, err := c.call("Page.getLayoutMetrics", map[string]any{}, 2*time.Second)
	if err != nil {
		return pageMetrics{}, err
	}
	var layout struct {
		CSSLayoutViewport struct {
			ClientWidth  float64 `json:"clientWidth"`
			ClientHeight float64 `json:"clientHeight"`
		} `json:"cssLayoutViewport"`
	}
	if err := json.Unmarshal(raw, &layout); err != nil {
		return pageMetrics{}, err
	}

	var m pageMetrics
	m.CSSWidth = layout.CSSLayoutViewport.ClientWidth
	m.CSSHeight = layout.CSSLayoutViewport.ClientHeight

	raw, err = c.call("Runtime.evaluate", map[string]any{
		"expression":    "window.devicePixelRatio || 1",
		"returnByValue": true,
	}, 2*time.Second)
	if err == nil {
		var eval struct {
			Result struct {
				Value float64 `json:"value"`
			} `json:"result"`
		}
		if json.Unmarshal(raw, &eval) == nil && eval.Result.Value > 0 {
			m.DPR = eval.Result.Value
		}
	}
	return m, nil
}
