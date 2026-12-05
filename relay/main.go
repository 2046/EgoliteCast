package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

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
	needKey atomic.Bool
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
	CDP     string `json:"cdp"`
}

func loadConfig(path string, reg *registry) error {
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
		if e.CDP != "" && s.cdp == nil {
			go s.connectCDP()
		}
	}
	return nil
}

func watchConfig(path string, reg *registry) {
	var lastMod time.Time
	for {
		if info, err := os.Stat(path); err == nil && info.ModTime().After(lastMod) {
			lastMod = info.ModTime()
			if err := loadConfig(path, reg); err != nil {
				log.Printf("加载会话配置失败: %v", err)
			} else {
				log.Printf("已加载会话配置 %s", filepath.Clean(path))
			}
		}
		time.Sleep(3 * time.Second)
	}
}

// --- HTTP ---

func handleSessions(reg *registry) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		out := []map[string]any{}
		for _, s := range reg.list() {
			out = append(out, s.snapshot())
		}
		w.Header().Set("content-type", "application/json")
		json.NewEncoder(w).Encode(out)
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

func handleOffer(reg *registry) http.HandlerFunc {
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

		var req struct {
			SDP string `json:"sdp"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}

		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		track, err := webrtc.NewTrackLocalStaticSample(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264}, "video", "appcast")
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if _, err := pc.AddTrack(track); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		v := &viewer{pc: pc, track: track}
		v.needKey.Store(true)
		s.mu.Lock()
		s.viewers[v] = struct{}{}
		s.mu.Unlock()

		drop := func() {
			s.mu.Lock()
			delete(s.viewers, v)
			s.mu.Unlock()
			pc.Close()
		}

		pc.OnDataChannel(func(dc *webrtc.DataChannel) {
			if dc.Label() != "input" {
				log.Printf("[%s] 忽略 data channel: %s", s.id, dc.Label())
				return
			}
			dc.OnMessage(func(msg webrtc.DataChannelMessage) {
				s.handleInput(msg.Data)
			})
		})

		pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
			log.Printf("[%s] 观众端: %s", s.id, state)
			switch state {
			case webrtc.PeerConnectionStateFailed,
				webrtc.PeerConnectionStateClosed,
				webrtc.PeerConnectionStateDisconnected:
				drop()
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

func readFrame(br *bufio.Reader) (frameHeader, []byte, error) {
	var lenBuf, headBuf [4]byte
	if _, err := io.ReadFull(br, lenBuf[:]); err != nil {
		return frameHeader{}, nil, err
	}
	total := binary.BigEndian.Uint32(lenBuf[:])
	if total < 4 || total > 64<<20 {
		return frameHeader{}, nil, fmt.Errorf("帧长度异常: %d", total)
	}
	if _, err := io.ReadFull(br, headBuf[:]); err != nil {
		return frameHeader{}, nil, err
	}
	headLen := binary.BigEndian.Uint32(headBuf[:])
	if headLen == 0 || headLen > total {
		return frameHeader{}, nil, fmt.Errorf("头长度异常: %d", headLen)
	}
	head := make([]byte, headLen)
	if _, err := io.ReadFull(br, head); err != nil {
		return frameHeader{}, nil, err
	}
	payload := make([]byte, total-headLen)
	if _, err := io.ReadFull(br, payload); err != nil {
		return frameHeader{}, nil, err
	}
	var hdr frameHeader
	if err := json.Unmarshal(head, &hdr); err != nil {
		return frameHeader{}, nil, fmt.Errorf("帧头解析失败: %w", err)
	}
	return hdr, payload, nil
}

func handleCapture(conn net.Conn, reg *registry) {
	defer conn.Close()
	br := bufio.NewReaderSize(conn, 1<<20)

	hdr, _, err := readFrame(br)
	if err != nil || hdr.Kind != "hello" || hdr.Session == "" {
		log.Printf("采集连接缺少 hello，已断开")
		return
	}

	s := reg.get(hdr.Session)
	if s == nil {
		s = reg.ensure(hdr.Session, hdr.Account, "")
	}
	s.capture.Store(true)
	defer s.capture.Store(false)
	log.Printf("[%s] 采集已连接", s.id)

	for {
		hdr, payload, err := readFrame(br)
		if err != nil {
			log.Printf("[%s] 采集断开: %v", s.id, err)
			return
		}
		s.broadcast(hdr, payload)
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

func main() {
	socketPath := flag.String("socket", "/tmp/appcast-capture.sock", "采集进程连接的 Unix socket")
	listen := flag.String("listen", "127.0.0.1:8787", "HTTP 监听地址")
	webDir := flag.String("web", "../viewer", "观众端页面目录")
	configPath := flag.String("sessions", "", "会话配置文件（JSON 数组），热加载")
	sessionID := flag.String("session", "s1", "单会话模式下的会话 id")
	cdpURL := flag.String("cdp", "", "单会话模式下的 CDP 地址")
	flag.Parse()

	reg := newRegistry()

	if *configPath != "" {
		if err := loadConfig(*configPath, reg); err != nil {
			log.Printf("加载会话配置失败: %v", err)
		}
		go watchConfig(*configPath, reg)
	} else {
		s := reg.ensure(*sessionID, "", *cdpURL)
		if *cdpURL != "" {
			go s.connectCDP()
		}
	}

	go func() {
		if err := serveCapture(*socketPath, reg); err != nil {
			log.Fatalf("采集监听失败: %v", err)
		}
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("/sessions", handleSessions(reg))
	mux.HandleFunc("/health", handleHealth(reg))
	mux.HandleFunc("/offer", handleOffer(reg))
	mux.HandleFunc("/s/", func(w http.ResponseWriter, r *http.Request) {
		http.ServeFile(w, r, filepath.Join(*webDir, "session.html"))
	})
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		http.ServeFile(w, r, filepath.Join(*webDir, "index.html"))
	})

	log.Printf("AppCast relay 监听 %s，页面 %s", *listen, filepath.Clean(*webDir))
	if err := http.ListenAndServe(*listen, mux); err != nil {
		log.Fatal(err)
	}
}
