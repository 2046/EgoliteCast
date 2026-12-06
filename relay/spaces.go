package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Space 目录：ego 的一个 Space = 一个浏览器窗口。
//
// 窗口里的 tab 是独立的 page target，直连 target 的 ws 才能问 document.visibilityState
// 和截图（Target.attachToTarget 的扁平会话里 Runtime 不可用）。

type spaceBounds struct {
	Left   float64 `json:"left"`
	Top    float64 `json:"top"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

type spaceCard struct {
	ID       string      `json:"id"`       // "space" + windowId
	WindowID int         `json:"windowId"` //
	Title    string      `json:"title"`
	URL      string      `json:"url"`
	TargetID string      `json:"targetId"`
	Visible  bool        `json:"visible"`
	WS       string      `json:"-"` // 活动 tab 的 webSocketDebuggerUrl
	Bounds   spaceBounds `json:"-"`
}

// watchRequest 是观众端点「开始投送」时写进 ~/EgoliteCast/watch.json 的请求。
type watchRequest struct {
	// RequestID 每次请求都不同：App 用它判断「这是一条新请求」，
	// 否则同一个 Space 连点两次会被当成重复文件忽略掉。
	RequestID int64       `json:"requestId"`
	SpaceID   string      `json:"spaceId"`
	WindowID  int         `json:"windowId"`
	TargetID  string      `json:"targetId"`
	Title     string      `json:"title"`
	URL       string      `json:"url"`
	WS        string      `json:"ws"`
	Bounds    spaceBounds `json:"bounds"`
}

// --- CDP 基础信息 ---

// normalizeCDPBase 把 ws://host/devtools/page/xxx 或 http://host/ 统一成 http://host。
func normalizeCDPBase(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	switch {
	case strings.HasPrefix(raw, "ws://"):
		raw = "http://" + strings.TrimPrefix(raw, "ws://")
	case strings.HasPrefix(raw, "wss://"):
		raw = "https://" + strings.TrimPrefix(raw, "wss://")
	}
	if !strings.HasPrefix(raw, "http://") && !strings.HasPrefix(raw, "https://") {
		return ""
	}
	if i := strings.Index(raw, "/devtools/"); i >= 0 {
		raw = raw[:i]
	}
	return strings.TrimSuffix(raw, "/")
}

// cdpBaseOverride 由 -cdp-base 传入：Space 枚举不依赖会话表，配置里没有会话时也能用。
var cdpBaseOverride string

func cdpHTTPBase(reg *registry) string {
	if cdpBaseOverride != "" {
		return cdpBaseOverride
	}
	for _, s := range reg.list() {
		if b := normalizeCDPBase(s.cdpURL); b != "" {
			return b
		}
	}
	// 兜底：ego lite 的默认调试端口。
	return "http://127.0.0.1:9333"
}

type pageTarget struct {
	ID    string `json:"id"`
	Type  string `json:"type"`
	Title string `json:"title"`
	URL   string `json:"url"`
	WS    string `json:"webSocketDebuggerUrl"`
}

func fetchPageTargets(base string) ([]pageTarget, error) {
	client := &http.Client{Timeout: 3 * time.Second}
	resp, err := client.Get(base + "/json/list")
	if err != nil {
		return nil, fmt.Errorf("读取 target 列表失败: %w", err)
	}
	defer resp.Body.Close()
	var list []pageTarget
	if err := json.NewDecoder(resp.Body).Decode(&list); err != nil {
		return nil, fmt.Errorf("target 列表解析失败: %w", err)
	}
	out := make([]pageTarget, 0, len(list))
	for _, t := range list {
		if t.Type == "page" && t.WS != "" {
			out = append(out, t)
		}
	}
	return out, nil
}

func fetchBrowserWS(base string) (string, error) {
	client := &http.Client{Timeout: 3 * time.Second}
	resp, err := client.Get(base + "/json/version")
	if err != nil {
		return "", fmt.Errorf("读取浏览器信息失败: %w", err)
	}
	defer resp.Body.Close()
	var v struct {
		WS string `json:"webSocketDebuggerUrl"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&v); err != nil {
		return "", fmt.Errorf("浏览器信息解析失败: %w", err)
	}
	if v.WS == "" {
		return "", fmt.Errorf("浏览器级 webSocketDebuggerUrl 为空")
	}
	return v.WS, nil
}

// evalString 直连一个 target 的 ws 跑 Runtime.evaluate，返回 JSON 字符串结果。
func evalString(wsURL, expr string) (string, error) {
	c, err := dialWS(wsURL)
	if err != nil {
		return "", err
	}
	defer c.close()
	raw, err := c.call("Runtime.evaluate", map[string]any{
		"expression": expr, "returnByValue": true,
	}, 3*time.Second)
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

type tabProbe struct {
	Visible bool   `json:"v"`
	Title   string `json:"t"`
	URL     string `json:"u"`
}

func probeTab(wsURL string) (tabProbe, error) {
	raw, err := evalString(wsURL, "JSON.stringify({v:document.visibilityState,t:document.title,u:location.href})")
	if err != nil {
		return tabProbe{}, err
	}
	var p tabProbe
	if err := json.Unmarshal([]byte(raw), &p); err != nil {
		return tabProbe{}, err
	}
	return p, nil
}

// --- 目录构建 ---

// isRelayPage 判断这个 target 是不是 relay 自己的观看端页面（首页或 /s/<id>），
// 那种窗口不该出现在 Space 列表里，否则卡片预览就是首页自己，套娃。
func isRelayPage(rawURL string) bool {
	if relayPort == 0 {
		return false
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	switch u.Scheme {
	case "http", "https":
	default:
		return false
	}
	port := u.Port()
	if port == "" {
		if u.Scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	return port == fmt.Sprint(relayPort)
}

// buildSpaces 枚举所有窗口，每个窗口挑一个活动 tab。
func buildSpaces(reg *registry) ([]spaceCard, error) {
	base := cdpHTTPBase(reg)
	if base == "" {
		return nil, fmt.Errorf("没有可用的 CDP 地址")
	}
	targets, err := fetchPageTargets(base)
	if err != nil {
		return nil, err
	}
	// 去掉指向 relay 自己观看端的 target
	kept := targets[:0]
	for _, t := range targets {
		if isRelayPage(t.URL) {
			continue
		}
		kept = append(kept, t)
	}
	targets = kept
	if len(targets) == 0 {
		return []spaceCard{}, nil
	}
	browserWS, err := fetchBrowserWS(base)
	if err != nil {
		return nil, err
	}
	bc, err := dialWS(browserWS)
	if err != nil {
		return nil, err
	}
	defer bc.close()

	// target → windowId / bounds
	type winTarget struct {
		t        pageTarget
		windowID int
		bounds   spaceBounds
	}
	var grouped []winTarget
	for _, t := range targets {
		raw, err := bc.call("Browser.getWindowForTarget", map[string]any{"targetId": t.ID}, 3*time.Second)
		if err != nil {
			continue
		}
		var info struct {
			WindowID int         `json:"windowId"`
			Bounds   spaceBounds `json:"bounds"`
		}
		if err := json.Unmarshal(raw, &info); err != nil || info.WindowID == 0 {
			continue
		}
		bounds := info.Bounds
		if raw2, err := bc.call("Browser.getWindowBounds", map[string]any{"windowId": info.WindowID}, 3*time.Second); err == nil {
			var wb struct {
				Bounds spaceBounds `json:"bounds"`
			}
			if json.Unmarshal(raw2, &wb) == nil && wb.Bounds.Width > 0 {
				bounds = wb.Bounds
			}
		}
		grouped = append(grouped, winTarget{t: t, windowID: info.WindowID, bounds: bounds})
	}

	// 每个窗口并发探一次 visibilityState / title
	type probeResult struct {
		idx int
		p   tabProbe
		ok  bool
	}
	results := make([]probeResult, len(grouped))
	var wg sync.WaitGroup
	for i, g := range grouped {
		wg.Add(1)
		go func(i int, ws string) {
			defer wg.Done()
			p, err := probeTab(ws)
			results[i] = probeResult{idx: i, p: p, ok: err == nil}
		}(i, g.t.WS)
	}
	wg.Wait()

	order := make([]int, 0)
	byWindow := map[int][]int{}
	for i, g := range grouped {
		if _, ok := byWindow[g.windowID]; !ok {
			order = append(order, g.windowID)
		}
		byWindow[g.windowID] = append(byWindow[g.windowID], i)
	}

	cards := make([]spaceCard, 0, len(order))
	for _, wid := range order {
		idx := byWindow[wid]
		pick := idx[0]
		for _, i := range idx {
			if results[i].ok && results[i].p.Visible {
				pick = i
				break
			}
		}
		g := grouped[pick]
		card := spaceCard{
			ID:       fmt.Sprintf("space%d", wid),
			WindowID: wid,
			Title:    g.t.Title,
			URL:      g.t.URL,
			TargetID: g.t.ID,
			WS:       g.t.WS,
			Bounds:   g.bounds,
		}
		if results[pick].ok {
			card.Visible = results[pick].p.Visible
			if results[pick].p.Title != "" {
				card.Title = results[pick].p.Title
			}
			if results[pick].p.URL != "" {
				card.URL = results[pick].p.URL
			}
		}
		cards = append(cards, card)
	}
	return cards, nil
}

// --- 目录缓存（2 秒）---

var spacesCache struct {
	mu    sync.Mutex
	at    time.Time
	cards []spaceCard
}

func spacesFor(reg *registry, fresh bool) ([]spaceCard, error) {
	spacesCache.mu.Lock()
	defer spacesCache.mu.Unlock()
	if !fresh && len(spacesCache.cards) > 0 && time.Since(spacesCache.at) < 2*time.Second {
		return spacesCache.cards, nil
	}
	cards, err := buildSpaces(reg)
	if err != nil {
		return nil, err
	}
	spacesCache.cards = cards
	spacesCache.at = time.Now()
	return cards, nil
}

// errNoSpace 用来让调用方区分「没有这个 Space」和其它失败。
var errNoSpace = errors.New("no such space")

func findSpace(reg *registry, id string) (spaceCard, error) {
	cards, err := spacesFor(reg, false)
	if err != nil {
		return spaceCard{}, err
	}
	for _, c := range cards {
		if c.ID == id {
			return c, nil
		}
	}
	return spaceCard{}, errNoSpace
}

// --- 预览截图（5 秒缓存，同一 Space 串行）---

type previewEntry struct {
	mu   sync.Mutex
	at   time.Time
	data []byte
}

var spacePreviews sync.Map // spaceID -> *previewEntry

// spacePreview 直连活动 tab 截图。只截视口，不传 captureBeyondViewport。
// 卡片缩略图实际显示约 364 CSS px 宽（@2x 也就 ~728px），整屏 2x 原图（2376px）
// 传过去是浪费：按视口裁一块并缩到 previewMaxWidth 宽。
const previewMaxWidth = 768

type previewViewport struct {
	X, Y, W, H, DPR float64
}

func previewViewportOf(c *cdpClient) (previewViewport, error) {
	raw, err := c.call("Runtime.evaluate", map[string]any{
		"expression":    "JSON.stringify({x:scrollX,y:scrollY,w:innerWidth,h:innerHeight,dpr:devicePixelRatio})",
		"returnByValue": true,
	}, 3*time.Second)
	if err != nil {
		return previewViewport{}, err
	}
	var res struct {
		Result struct {
			Value string `json:"value"`
		} `json:"result"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return previewViewport{}, err
	}
	var v previewViewport
	if err := json.Unmarshal([]byte(res.Result.Value), &v); err != nil {
		return previewViewport{}, err
	}
	return v, nil
}

// previewParams 生成缩略图截图参数：按当前视口裁切并缩到 previewMaxWidth 宽。
// 取不到视口信息时退回整屏截图，不影响可用性。
func previewParams(c *cdpClient) map[string]any {
	params := map[string]any{"format": "jpeg", "quality": 70}
	vp, err := previewViewportOf(c)
	if err != nil || vp.W <= 0 || vp.H <= 0 || vp.DPR <= 0 {
		return params
	}
	scale := previewMaxWidth / (vp.W * vp.DPR)
	if scale > 1 {
		scale = 1
	}
	params["clip"] = map[string]any{
		"x": vp.X, "y": vp.Y, "width": vp.W, "height": vp.H, "scale": scale,
	}
	return params
}

// capturePreview 直连一个 Space 的活动 tab 截一张缩略图。
func capturePreview(card spaceCard) ([]byte, error) {
	c, err := dialWS(card.WS)
	if err != nil {
		return nil, err
	}
	defer c.close()
	raw, err := c.call("Page.captureScreenshot", previewParams(c), 4*time.Second)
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
	return jpeg, nil
}

func spacePreview(reg *registry, id string) ([]byte, error) {
	v, _ := spacePreviews.LoadOrStore(id, &previewEntry{})
	entry := v.(*previewEntry)
	entry.mu.Lock()
	defer entry.mu.Unlock()

	if len(entry.data) > 0 && time.Since(entry.at) < 5*time.Second {
		return entry.data, nil
	}
	card, err := findSpace(reg, id)
	if err != nil {
		return nil, err
	}
	jpeg, err := capturePreview(card)
	if err != nil {
		return nil, err
	}
	entry.data = jpeg
	entry.at = time.Now()
	return jpeg, nil
}

// --- 起采集：写 watch.json 并等会话出现 ---

func stateDir(socketPath string) string { return filepath.Dir(socketPath) }

func watchPaths(socketPath string) (req string, errFile string) {
	dir := stateDir(socketPath)
	return filepath.Join(dir, "watch.json"), filepath.Join(dir, "watch-error.json")
}

// writeJSONAtomic 先写 .tmp 再 rename，避免 App 读到半截文件。
func writeJSONAtomic(path string, v any) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// writeWatchRequest 把「开始投送」请求写到 watch.json。
func writeWatchRequest(socketPath string, req watchRequest) error {
	path, _ := watchPaths(socketPath)
	return writeJSONAtomic(path, req)
}

// unwatchRequest 是「停止投送」请求。requestId 每次不同，App 靠它判断是不是新请求。
type unwatchRequest struct {
	RequestID int64  `json:"requestId"`
	SpaceID   string `json:"spaceId"`
}

func unwatchPath(socketPath string) string {
	return filepath.Join(stateDir(socketPath), "unwatch.json")
}

// writeUnwatchRequest 让 App 停掉某个 Space 的采集。
func writeUnwatchRequest(socketPath, spaceID string) error {
	req := unwatchRequest{RequestID: time.Now().UnixNano(), SpaceID: spaceID}
	return writeJSONAtomic(unwatchPath(socketPath), req)
}

type watchFailure struct {
	SpaceID string `json:"spaceId"`
	Error   string `json:"error"`
}

func readWatchFailure(socketPath, spaceID string) string {
	_, errFile := watchPaths(socketPath)
	data, err := os.ReadFile(errFile)
	if err != nil {
		return ""
	}
	var f watchFailure
	if json.Unmarshal(data, &f) != nil {
		return ""
	}
	if f.SpaceID != spaceID {
		return ""
	}
	return f.Error
}

// 观看时的规范窗口尺寸：14 寸 MacBook 的默认逻辑分辨率。
// 源窗口更大就缩到这个尺寸，采集输出也按它封顶；关掉观看后还原。
const (
	watchWidth  = 1512
	watchHeight = 982
)

type savedWindow struct {
	WS       string
	WindowID int
	Bounds   spaceBounds
}

var (
	origMu      sync.Mutex
	origWindows = map[string]savedWindow{}
)

// startWatch 激活目标窗口 → 确认它在屏 → 写请求 → 等 App 把会话注册上来。
func startWatch(reg *registry, socketPath, id string) (string, int, error) {
	card, err := findSpace(reg, id)
	if err != nil {
		return "", http.StatusNotFound, err
	}

	// 1) 让目标窗口/标签拿到前台；顺手把过大的窗口收到 14 寸大小。
	if browserWS, err := fetchBrowserWS(cdpHTTPBase(reg)); err == nil {
		if bc, err := dialWS(browserWS); err == nil {
			_, _ = bc.call("Target.activateTarget", map[string]any{"targetId": card.TargetID}, 3*time.Second)
			fitWindowForWatch(bc, browserWS, &card)
			bc.close()
		}
	}
	// 2) 顺手问一次标题/URL（激活成功时这里的值最准）。
	//    能不能真的采，由 App 侧决定：它会 activate ego lite，再用在屏窗口校验，
	//    失败时写 watch-error.json 带一句话过来。这里不拿 visibilityState 当硬门槛：
	//    hidden 既可能是「在别的 Space」，也可能只是「ego 在后台」。
	if p, err := probeTab(card.WS); err == nil {
		if p.Title != "" {
			card.Title = p.Title
		}
		if p.URL != "" {
			card.URL = p.URL
		}
	}

	// 3) 写请求，让 App 起采集
	req := watchRequest{
		RequestID: time.Now().UnixNano(),
		SpaceID:   card.ID,
		WindowID:  card.WindowID,
		TargetID:  card.TargetID,
		Title:     card.Title,
		URL:       card.URL,
		WS:        card.WS,
		Bounds:    card.Bounds,
	}
	// 清掉上一次的失败记录，避免误判
	if _, errFile := watchPaths(socketPath); errFile != "" {
		_ = os.Remove(errFile)
	}
	if err := writeWatchRequest(socketPath, req); err != nil {
		return "", http.StatusInternalServerError, fmt.Errorf("写 watch.json 失败: %w", err)
	}

	// 4) 等 App 把会话注册上来（配置热加载 1 秒一次，这里给 6 秒）
	deadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(deadline) {
		if reg.get(id) != nil {
			return id, http.StatusOK, nil
		}
		if msg := readWatchFailure(socketPath, id); msg != "" {
			return "", http.StatusConflict, fmt.Errorf("%s", msg)
		}
		time.Sleep(100 * time.Millisecond)
	}
	return "", http.StatusGatewayTimeout, fmt.Errorf("等待采集启动超时")
}

// fitWindowForWatch 把目标窗口收到 14 寸大小；只缩不放，原尺寸留给 unwatch 还原。
func fitWindowForWatch(bc *cdpClient, browserWS string, card *spaceCard) {
	var got struct {
		WindowID int         `json:"windowId"`
		Bounds   spaceBounds `json:"bounds"`
	}
	raw, err := bc.call("Browser.getWindowForTarget", map[string]any{"targetId": card.TargetID}, 3*time.Second)
	if err != nil || json.Unmarshal(raw, &got) != nil || got.Bounds.Width <= 0 {
		return
	}
	card.Bounds = got.Bounds
	if got.Bounds.Width <= watchWidth && got.Bounds.Height <= watchHeight {
		return
	}
	origMu.Lock()
	if _, ok := origWindows[card.ID]; !ok {
		origWindows[card.ID] = savedWindow{WS: browserWS, WindowID: got.WindowID, Bounds: got.Bounds}
	}
	origMu.Unlock()
	nb := got.Bounds
	nb.Width = watchWidth
	nb.Height = watchHeight
	if _, err := bc.call("Browser.setWindowBounds", map[string]any{
		"windowId": got.WindowID, "bounds": nb,
	}, 3*time.Second); err != nil {
		log.Printf("[%s] 收窗口到 %dx%d 失败: %v", card.ID, watchWidth, watchHeight, err)
		return
	}
	card.Bounds = nb
	log.Printf("[%s] 窗口收到 %dx%d（原 %dx%d）", card.ID, watchWidth, watchHeight,
		int(got.Bounds.Width), int(got.Bounds.Height))
}

// restoreWindow 关掉观看后把窗口尺寸还回去。
func restoreWindow(spaceID string) {
	origMu.Lock()
	saved, ok := origWindows[spaceID]
	delete(origWindows, spaceID)
	origMu.Unlock()
	if !ok {
		return
	}
	bc, err := dialWS(saved.WS)
	if err != nil {
		return
	}
	defer bc.close()
	if _, err := bc.call("Browser.setWindowBounds", map[string]any{
		"windowId": saved.WindowID, "bounds": saved.Bounds,
	}, 3*time.Second); err != nil {
		log.Printf("[%s] 还原窗口尺寸失败: %v", spaceID, err)
		return
	}
	log.Printf("[%s] 窗口尺寸已还原", spaceID)
}
