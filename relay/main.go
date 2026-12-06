package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
)

// 与 capture 端的帧头一致，见 protocol/README.md。
// 采集的第一帧是 hello，带 session 标识；之后的帧才是视频。
type frameHeader struct {
	V       int    `json:"v"`
	Kind    string `json:"kind,omitempty"`
	Session string `json:"session,omitempty"`
	Account string `json:"account,omitempty"`

	Seq   int64  `json:"seq"`
	PtsUs int64  `json:"ptsUs"`
	Key   bool   `json:"key"`
	Codec string `json:"codec"`
	W     int    `json:"w"`
	H     int    `json:"h"`
}

type viewer struct {
	pc      *webrtc.PeerConnection
	track   *webrtc.TrackLocalStaticSample
	dc      *webrtc.DataChannel
	needKey atomic.Bool
	// 首帧是否已经发出去：用来量「点卡片 → 出画面」的耗时。
	firstFrame atomic.Bool
}

type registry struct {
	mu       sync.Mutex
	sessions map[string]*session
	order    []string
}

func newRegistry() *registry {
	return &registry{sessions: map[string]*session{}}
}

func (r *registry) get(id string) *session {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.sessions[id]
}

func (r *registry) ensure(id, account, cdpURL string) *session {
	r.mu.Lock()
	defer r.mu.Unlock()
	if s, ok := r.sessions[id]; ok {
		if account != "" {
			s.account = account
		}
		// 采集先连上时会用空 cdp 建会话；配置热加载后要把地址补上。
		if cdpURL != "" && s.cdpURL != cdpURL {
			s.cdpURL = cdpURL
			s.startCDP()
		}
		return s
	}
	s := newSession(id, account, cdpURL)
	r.sessions[id] = s
	r.order = append(r.order, id)
	return s
}

func (r *registry) list() []*session {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]*session, 0, len(r.order))
	for _, id := range r.order {
		if s := r.sessions[id]; s != nil {
			out = append(out, s)
		}
	}
	return out
}

// --- 配置 ---

type sessionConfig struct {
	ID      string `json:"id"`
	Account string `json:"account"`
	Owner   string `json:"owner"`
	Token   string `json:"token"`
	CDP     string `json:"cdp"`
}

func loadConfig(path string, reg *registry, a *auth) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var entries []sessionConfig
	if err := json.Unmarshal(data, &entries); err != nil {
		return fmt.Errorf("配置解析失败: %w", err)
	}
	for _, e := range entries {
		if e.ID == "" {
			continue
		}
		s := reg.ensure(e.ID, e.Account, e.CDP)
		if e.Owner != "" {
			s.owner = e.Owner
		}
		if e.Token != "" {
			s.token = e.Token
		}
		if a.mode == "capability" && s.token == "" {
			s.token = randomSecret()[:24]
			log.Printf("[%s] 未配置 token，本次生成：/s/%s?t=%s", s.id, s.id, s.token)
		}
		s.startCDP()
	}
	return nil
}

func watchConfig(path string, reg *registry, a *auth) {
	var lastMod time.Time
	for {
		if info, err := os.Stat(path); err == nil && info.ModTime().After(lastMod) {
			lastMod = info.ModTime()
			if err := loadConfig(path, reg, a); err != nil {
				log.Printf("加载会话配置失败: %v", err)
			} else {
				log.Printf("已加载会话配置 %s", filepath.Clean(path))
			}
		}
		// 250ms 一次：采集端注册新会话后，观众点开浮层不用再多等这一秒。
		time.Sleep(250 * time.Millisecond)
	}
}

// --- ICE（STUN/TURN）---

// iceServers 由 -ice 指定的 JSON 数组加载；/offer 建 PeerConnection 和观众端拉 /ice 都用这一份。
var iceServers []webrtc.ICEServer

type iceServerJSON struct {
	URLs       json.RawMessage `json:"urls"`
	Username   string          `json:"username"`
	Credential any             `json:"credential"`
}

// urls 允许写一个字符串或字符串数组，两种都认。
func loadICEServers(path string) []webrtc.ICEServer {
	if path == "" {
		return nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		log.Printf("读取 ICE 配置失败: %v", err)
		return nil
	}
	var rows []iceServerJSON
	if err := json.Unmarshal(data, &rows); err != nil {
		log.Printf("ICE 配置解析失败: %v", err)
		return nil
	}
	out := make([]webrtc.ICEServer, 0, len(rows))
	for _, r := range rows {
		var urls []string
		if err := json.Unmarshal(r.URLs, &urls); err != nil {
			var one string
			if err := json.Unmarshal(r.URLs, &one); err != nil || one == "" {
				continue
			}
			urls = []string{one}
		}
		if len(urls) == 0 {
			continue
		}
		s := webrtc.ICEServer{URLs: urls, Username: r.Username}
		if c, ok := r.Credential.(string); ok && c != "" {
			s.Credential = c
		}
		out = append(out, s)
	}
	return out
}

// handleICE 把同一份列表给观众端：浏览器打洞也要用这些 STUN/TURN。
func handleICE(path string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		data, err := os.ReadFile(path)
		if err != nil || strings.TrimSpace(string(data)) == "" {
			data = []byte("[]")
		}
		w.Header().Set("content-type", "application/json")
		w.Header().Set("cache-control", "no-store")
		w.Write(data)
	}
}

// --- HTTP ---

func handleSessions(reg *registry, a *auth) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		out := []map[string]any{}
		for _, s := range reg.list() {
			if !a.canView(r, s) {
				continue
			}
			snap := s.snapshot()
			snap["devices"] = s.deviceCount()
			out = append(out, snap)
		}
		w.Header().Set("content-type", "application/json")
		json.NewEncoder(w).Encode(out)
	}
}

// handlePreview 返回首页卡片用的静态预览（JPEG）。截图失败一律 503，让前端走占位。
func handlePreview(reg *registry, a *auth) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id := strings.TrimPrefix(r.URL.Path, "/preview/")
		var jpeg []byte
		var err error
		if s := reg.get(id); s != nil {
			// 已注册的会话：老路径不变
			if !a.canView(r, s) {
				http.Error(w, "没有权限", http.StatusForbidden)
				return
			}
			jpeg, err = s.preview()
		} else {
			// 还没起采集的 Space：直连活动 tab 截图
			jpeg, err = spacePreview(reg, id)
			if errors.Is(err, errNoSpace) {
				http.NotFound(w, r)
				return
			}
		}
		if err != nil {
			w.Header().Set("Cache-Control", "max-age=3")
			http.Error(w, err.Error(), http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		w.Header().Set("Content-Length", fmt.Sprint(len(jpeg)))
		w.Header().Set("Cache-Control", "max-age=3")
		w.Write(jpeg)
	}
}

// handleSpaces 列出「可投送的任务」：一个浏览器窗口 = 一个 Space = 一张卡。
func handleSpaces(reg *registry) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		cards, err := spacesFor(reg, false)
		if err != nil {
			http.Error(w, err.Error(), http.StatusServiceUnavailable)
			return
		}
		// 带上当前是否已经在采（观众端据此显示状态）
		out := make([]map[string]any, 0, len(cards))
		for _, c := range cards {
			row := map[string]any{
				"id":       c.ID,
				"windowId": c.WindowID,
				"title":    c.Title,
				"url":      c.URL,
				"targetId": c.TargetID,
				"visible":  c.Visible,
			}
			if s := reg.get(c.ID); s != nil {
				row["watching"] = s.capture.Load()
			} else {
				row["watching"] = false
			}
			out = append(out, row)
		}
		w.Header().Set("content-type", "application/json")
		w.Header().Set("cache-control", "no-store")
		json.NewEncoder(w).Encode(out)
	}
}

// handleUnwatch 关掉观看浮层时调用：让 App 停掉这一路采集。
func handleUnwatch(socketPath string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id := strings.TrimPrefix(r.URL.Path, "/unwatch/")
		if id == "" {
			http.NotFound(w, r)
			return
		}
		if err := writeUnwatchRequest(socketPath, id); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusAccepted)
		w.Write([]byte("{\"ok\":true}"))
	}
}

// handleWatch 点卡片之后调用：激活窗口、写请求文件、等 App 把会话注册上来。
func handleWatch(reg *registry, a *auth, socketPath string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "只接受 POST", http.StatusMethodNotAllowed)
			return
		}
		id := strings.TrimPrefix(r.URL.Path, "/watch/")
		if id == "" {
			http.NotFound(w, r)
			return
		}
		spaceID, code, err := startWatch(reg, socketPath, id)
		w.Header().Set("content-type", "application/json")
		if err != nil {
			w.WriteHeader(code)
			json.NewEncoder(w).Encode(map[string]any{"error": err.Error()})
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"id": spaceID})
	}
}

func handleHealth(reg *registry) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		sessions := reg.list()
		live := 0
		for _, s := range sessions {
			if s.capture.Load() {
				live++
			}
		}
		w.Header().Set("content-type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{
			"sessions": len(sessions),
			"live":     live,
		})
	}
}

// handleLog 接收观众端（可能在别的机器上）的诊断日志，写进 relay 同一份日志。
// 限制体积和速率，避免被刷爆。
func handleLog() http.HandlerFunc {
	var mu sync.Mutex
	var window time.Time
	var count int
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		body, _ := io.ReadAll(io.LimitReader(r.Body, 2048))
		mu.Lock()
		now := time.Now()
		if now.Sub(window) > time.Second {
			window = now
			count = 0
		}
		count++
		allowed := count <= 80
		mu.Unlock()
		if allowed && len(body) > 0 {
			log.Printf("[%s][viewer] %s", r.URL.Query().Get("session"), strings.TrimSpace(string(body)))
		}
		w.WriteHeader(http.StatusNoContent)
	}
}

func handleOffer(reg *registry, a *auth) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		s := reg.get(r.URL.Query().Get("session"))
		if s == nil {
			http.Error(w, "unknown session", http.StatusNotFound)
			return
		}
		if !a.canView(r, s) {
			http.Error(w, "没有权限", http.StatusForbidden)
			return
		}

		var req struct {
			SDP string `json:"sdp"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}

		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{ICEServers: iceServers})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		track, err := webrtc.NewTrackLocalStaticSample(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264}, "video", "egolite")
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		sender, err := pc.AddTrack(track)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		// 浏览器的 PLI / FIR：解码端发现丢了参考帧会来要关键帧。
		// 转成采集端的 force-key，远端链路不好时不用干等下一个自然关键帧。
		go func() {
			var last time.Time
			for {
				packets, _, err := sender.ReadRTCP()
				if err != nil {
					return
				}
				for _, p := range packets {
					switch pkt := p.(type) {
					case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
						if time.Since(last) >= 500*time.Millisecond {
							last = time.Now()
							log.Printf("[%s] 观众请求关键帧", s.id)
							s.requestKeyframe()
						}
					case *rtcp.ReceiverReport:
						// 取这一批报告里最差的丢包比例，交给会话做码率自适应。
						var worst float64
						for _, r := range pkt.Reports {
							if f := float64(r.FractionLost) / 256.0; f > worst {
								worst = f
							}
						}
						s.adaptBitrate(worst)
					}
				}
			}
		}()

		v := &viewer{pc: pc, track: track}
		v.needKey.Store(true)
		s.requestKeyframe()
		s.mu.Lock()
		s.viewers[v] = struct{}{}
		n := len(s.viewers)
		s.mu.Unlock()
		log.Printf("[%s] 观众 +1（共 %d）", s.id, n)

		// 采集可能已经被停掉（关过页面、刷新超过宽限期）：有观众就把它重新拉起来。
		if !s.capture.Load() && strings.HasPrefix(s.id, "space") {
			go func() {
				if _, _, err := startWatch(reg, relaySocketPath, s.id); err != nil {
					log.Printf("[%s] 观众到来，重新起采集失败: %v", s.id, err)
				}
			}()
		}

		var dropOnce sync.Once
		drop := func() {
			dropOnce.Do(func() {
				s.mu.Lock()
				delete(s.viewers, v)
				remaining := len(s.viewers)
				s.mu.Unlock()
				pc.Close()
				// 观众全走了：稍等几秒再停采集。刷新页面时旧连接先断、新连接马上到，
				// 立刻停会让新页面一直没有画面。
				if remaining == 0 && strings.HasPrefix(s.id, "space") {
					go func() {
						time.Sleep(5 * time.Second)
						s.mu.Lock()
						n := len(s.viewers)
						s.mu.Unlock()
						if n > 0 {
							return
						}
						if err := writeUnwatchRequest(relaySocketPath, s.id); err != nil {
							log.Printf("[%s] 写 unwatch 失败: %v", s.id, err)
						}
					}()
				}
			})
		}

		pc.OnDataChannel(func(dc *webrtc.DataChannel) {
			if dc.Label() != "input" {
				log.Printf("[%s] 忽略 data channel: %s", s.id, dc.Label())
				return
			}
			v.dc = dc
			s.broadcastStats()
			dc.OnMessage(func(msg webrtc.DataChannelMessage) {
				s.handleInput(msg.Data, v)
			})
		})

		pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
			log.Printf("[%s] 观众端: %s", s.id, state)
			switch state {
			case webrtc.PeerConnectionStateConnected:
				// 协商时的那个关键帧可能赶在 DTLS 就绪前写出去，远端收不到。
				// 连上之后补一帧，别让观众等自然关键帧。
				time.AfterFunc(300*time.Millisecond, s.requestKeyframe)
			case webrtc.PeerConnectionStateFailed, webrtc.PeerConnectionStateClosed:
				drop()
			case webrtc.PeerConnectionStateDisconnected:
				// ICE 抖动（丢包、网络切换）很常见，通常会自己恢复。
				// 给 10 秒恢复窗口，别一断就把整路采集停掉。
				time.AfterFunc(10*time.Second, func() {
					st := pc.ConnectionState()
					if st == webrtc.PeerConnectionStateDisconnected || st == webrtc.PeerConnectionStateFailed {
						drop()
					}
				})
			}
		})

		if err := pc.SetRemoteDescription(webrtc.SessionDescription{
			Type: webrtc.SDPTypeOffer, SDP: req.SDP,
		}); err != nil {
			drop()
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}

		answer, err := pc.CreateAnswer(nil)
		if err != nil {
			drop()
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		gathered := webrtc.GatheringCompletePromise(pc)
		if err := pc.SetLocalDescription(answer); err != nil {
			drop()
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		select {
		case <-gathered:
		case <-time.After(3 * time.Second):
			log.Printf("[%s] ICE 收集超时，按当前候选返回", s.id)
		}

		w.Header().Set("content-type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"sdp": pc.LocalDescription().SDP})
	}
}

// --- 采集 ---

func readFrame(br *bufio.Reader) (frameHeader, []byte, []byte, error) {
	var lenBuf, headBuf [4]byte
	if _, err := io.ReadFull(br, lenBuf[:]); err != nil {
		return frameHeader{}, nil, nil, err
	}
	total := binary.BigEndian.Uint32(lenBuf[:])
	if total < 4 || total > 64<<20 {
		return frameHeader{}, nil, nil, fmt.Errorf("帧长度异常: %d", total)
	}
	if _, err := io.ReadFull(br, headBuf[:]); err != nil {
		return frameHeader{}, nil, nil, err
	}
	headLen := binary.BigEndian.Uint32(headBuf[:])
	if headLen == 0 || headLen > total {
		return frameHeader{}, nil, nil, fmt.Errorf("头长度异常: %d", headLen)
	}
	head := make([]byte, headLen)
	if _, err := io.ReadFull(br, head); err != nil {
		return frameHeader{}, nil, nil, err
	}
	payload := make([]byte, total-headLen)
	if _, err := io.ReadFull(br, payload); err != nil {
		return frameHeader{}, nil, nil, err
	}
	var hdr frameHeader
	if err := json.Unmarshal(head, &hdr); err != nil {
		return frameHeader{}, nil, nil, fmt.Errorf("帧头解析失败: %w", err)
	}
	return hdr, head, payload, nil
}

func handleCapture(conn net.Conn, reg *registry) {
	defer conn.Close()
	br := bufio.NewReaderSize(conn, 1<<20)

	hdr, _, _, err := readFrame(br)
	if err != nil || hdr.Kind != "hello" || hdr.Session == "" {
		log.Printf("采集连接缺少 hello，已断开")
		return
	}

	s := reg.get(hdr.Session)
	if s == nil {
		s = reg.ensure(hdr.Session, hdr.Account, "")
	}
	s.capture.Store(true)
	// 新采集从这一档的标称码率重新开始；具体值等 stats 到了再落定。
	s.curBitrate.Store(0)
	s.captureMu.Lock()
	s.captureConn = conn
	s.captureMu.Unlock()
	defer func() {
		s.capture.Store(false)
		s.captureMu.Lock()
		if s.captureConn == conn {
			s.captureConn = nil
		}
		s.captureMu.Unlock()
	}()
	log.Printf("[%s] 采集已连接", s.id)

	for {
		hdr, raw, payload, err := readFrame(br)
		if err != nil {
			log.Printf("[%s] 采集断开: %v", s.id, err)
			return
		}
		switch hdr.Kind {
		case "stats":
			s.applyStats(raw)
			continue
		case "":
			s.broadcast(hdr, payload)
		default:
			log.Printf("[%s] 忽略控制帧: %s", s.id, hdr.Kind)
		}
	}
}

func serveCapture(path string, reg *registry) error {
	_ = os.Remove(path)
	ln, err := net.Listen("unix", path)
	if err != nil {
		return err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		log.Printf("设置 socket 权限失败: %v", err)
	}
	log.Printf("等待采集连接: %s", path)

	for {
		conn, err := ln.Accept()
		if err != nil {
			return err
		}
		go handleCapture(conn, reg)
	}
}

// 父进程没了就退出。launchd 重启 App 时，旧 relay 会变成孤儿并占着端口。
func watchParent() {
	parent := os.Getppid()
	for range time.Tick(2 * time.Second) {
		if os.Getppid() != parent {
			log.Printf("父进程已退出，relay 退出")
			os.Exit(0)
		}
	}
}

// relayPort / relaySocketPath 供 /spaces（跳过自己）和断线兜底（写 unwatch）使用。
var (
	relayPort       int
	relaySocketPath string
)

func main() {
	socketPath := flag.String("socket", "/tmp/egolite-capture.sock", "采集进程连接的 Unix socket")
	listen := flag.String("listen", "127.0.0.1:8787", "HTTP 监听地址")
	webDir := flag.String("web", "../viewer", "观众端页面目录")
	configPath := flag.String("sessions", "", "会话配置文件（JSON 数组），热加载")
	authnMode := flag.String("authn", "none", "身份模式：none | whois | capability")
	sessionID := flag.String("session", "s1", "单会话模式下的会话 id")
	cdpURL := flag.String("cdp", "", "单会话模式下的 CDP 地址")
	cdpBase := flag.String("cdp-base", "", "ego lite 的 CDP 地址，用于枚举 Space（/spaces）")
	icePath := flag.String("ice", "", "ICE 服务器列表（JSON 数组，STUN/TURN）")
	flag.Parse()

	// App 重启或被 kill 后，别把 relay 留成占着端口的孤儿。
	go watchParent()

	cdpBaseOverride = normalizeCDPBase(*cdpBase)
	relaySocketPath = *socketPath
	if _, portStr, err := net.SplitHostPort(*listen); err == nil {
		if p, err := strconv.Atoi(portStr); err == nil {
			relayPort = p
		}
	}

	reg := newRegistry()
	authn := newAuth(*authnMode)
	log.Printf("身份模式：%s", authn.mode)

	iceServers = loadICEServers(*icePath)
	if *icePath != "" {
		log.Printf("ICE 服务器 %d 个（%s）", len(iceServers), filepath.Clean(*icePath))
	}

	// 首页缩略图：每 3 秒截一次，只有内容变了才通过 SSE 推。
	hub := newPreviewHub()
	go hub.run(reg)

	if *configPath != "" {
		if err := loadConfig(*configPath, reg, authn); err != nil {
			log.Printf("加载会话配置失败: %v", err)
		}
		go watchConfig(*configPath, reg, authn)
	} else {
		s := reg.ensure(*sessionID, "", *cdpURL)
		s.startCDP()
	}

	go func() {
		if err := serveCapture(*socketPath, reg); err != nil {
			log.Fatalf("采集监听失败: %v", err)
		}
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("/sessions", handleSessions(reg, authn))
	mux.HandleFunc("/events", handleEvents(reg, hub))
	mux.HandleFunc("/preview/", handlePreview(reg, authn))
	mux.HandleFunc("/spaces", handleSpaces(reg))
	mux.HandleFunc("/watch/", handleWatch(reg, authn, *socketPath))
	mux.HandleFunc("/unwatch/", handleUnwatch(*socketPath))
	mux.HandleFunc("/health", handleHealth(reg))
	mux.HandleFunc("/log", handleLog())
	mux.HandleFunc("/ice", handleICE(*icePath))
	mux.HandleFunc("/offer", handleOffer(reg, authn))
	// Vite 打包出来的静态资源（js/css/字体）：只服务 dist 根下的文件。
	// http.Dir 会做路径清洗，/assets/../../etc/passwd 这类会落到 404，不会穿越出 webDir。
	mux.Handle("/assets/", http.FileServer(http.Dir(*webDir)))
	mux.HandleFunc("/s/", func(w http.ResponseWriter, r *http.Request) {
		id := strings.TrimPrefix(r.URL.Path, "/s/")
		s := reg.get(id)
		if s == nil {
			http.NotFound(w, r)
			return
		}
		if token := r.URL.Query().Get("t"); token != "" {
			if s.consumeToken(w, token) {
				http.Redirect(w, r, "/s/"+id, http.StatusFound)
				return
			}
			http.Error(w, "token 无效", http.StatusForbidden)
			return
		}
		if !authn.canView(r, s) {
			http.Error(w, "没有权限", http.StatusForbidden)
			return
		}
		http.ServeFile(w, r, filepath.Join(*webDir, "session.html"))
	})
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" {
			http.ServeFile(w, r, filepath.Join(*webDir, "index.html"))
			return
		}
		// 页面目录根下的静态文件（favicon、apple-touch-icon 等）。
		// http.ServeFile 自己会清洗路径，带 .. 的请求会直接 400。
		http.ServeFile(w, r, filepath.Join(*webDir, r.URL.Path))
	})

	log.Printf("EgoliteCast relay 监听 %s，页面 %s", *listen, filepath.Clean(*webDir))
	if err := http.ListenAndServe(*listen, mux); err != nil {
		log.Fatal(err)
	}
}
