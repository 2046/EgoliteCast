// AppCast relay: 接收采集帧，通过 WebRTC 发给浏览器。
//
//	v0 范围：单方向视频、无输入、无鉴权。输入和身份在下一步接。
package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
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
	"github.com/pion/webrtc/v4/pkg/media"
)

// 与 capture 端的帧头一致，见 protocol/README.md。
type frameHeader struct {
	V     int    `json:"v"`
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

type hub struct {
	mu      sync.Mutex
	viewers map[*viewer]struct{}

	capture atomic.Bool
	frames  atomic.Int64
	lastAt  atomic.Int64
	width   atomic.Int32
	height  atomic.Int32
}

func (h *hub) broadcast(hdr frameHeader, payload []byte) {
	h.frames.Add(1)
	h.lastAt.Store(time.Now().UnixNano())
	if hdr.W > 0 {
		h.width.Store(int32(hdr.W))
		h.height.Store(int32(hdr.H))
	}

	h.mu.Lock()
	vs := make([]*viewer, 0, len(h.viewers))
	for v := range h.viewers {
		vs = append(vs, v)
	}
	h.mu.Unlock()

	for _, v := range vs {
		if hdr.Key {
			v.needKey.Store(false)
		}
		// 新观众从关键帧开始，否则会一直解不出画面。
		if v.needKey.Load() {
			continue
		}
		if err := v.track.WriteSample(media.Sample{Data: payload, Duration: 33 * time.Millisecond}); err != nil {
			log.Printf("写观众端失败: %v", err)
		}
	}
}

func (h *hub) handleOffer(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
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
	h.mu.Lock()
	h.viewers[v] = struct{}{}
	h.mu.Unlock()

	drop := func() {
		h.mu.Lock()
		delete(h.viewers, v)
		h.mu.Unlock()
		pc.Close()
	}
	pc.OnConnectionStateChange(func(s webrtc.PeerConnectionState) {
		log.Printf("观众端: %s", s)
		switch s {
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
		log.Printf("ICE 收集超时，按当前候选返回")
	}

	w.Header().Set("content-type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"sdp": pc.LocalDescription().SDP})
}

func (h *hub) handleHealth(w http.ResponseWriter, r *http.Request) {
	h.mu.Lock()
	viewers := len(h.viewers)
	h.mu.Unlock()

	last := h.lastAt.Load()
	agoMs := int64(-1)
	if last > 0 {
		agoMs = time.Since(time.Unix(0, last)).Milliseconds()
	}

	w.Header().Set("content-type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{
		"capture":        h.capture.Load(),
		"frames":         h.frames.Load(),
		"viewers":        viewers,
		"width":          h.width.Load(),
		"height":         h.height.Load(),
		"lastFrameAgoMs": agoMs,
	})
}

// serveCapture 监听 Unix socket，逐帧读入。
func (h *hub) serveCapture(path string) error {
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
		log.Printf("采集已连接")
		go h.readFrames(conn)
	}
}

func (h *hub) readFrames(conn net.Conn) {
	defer conn.Close()
	h.capture.Store(true)
	defer h.capture.Store(false)

	br := bufio.NewReaderSize(conn, 1<<20)
	var lenBuf, headBuf [4]byte

	for {
		if _, err := io.ReadFull(br, lenBuf[:]); err != nil {
			log.Printf("采集断开: %v", err)
			return
		}
		total := binary.BigEndian.Uint32(lenBuf[:])
		if total < 4 || total > 64<<20 {
			log.Printf("帧长度异常: %d", total)
			return
		}
		if _, err := io.ReadFull(br, headBuf[:]); err != nil {
			return
		}
		headLen := binary.BigEndian.Uint32(headBuf[:])
		if headLen == 0 || headLen > total {
			log.Printf("头长度异常: %d", headLen)
			return
		}
		head := make([]byte, headLen)
		if _, err := io.ReadFull(br, head); err != nil {
			return
		}
		payload := make([]byte, total-headLen)
		if _, err := io.ReadFull(br, payload); err != nil {
			return
		}
		var hdr frameHeader
		if err := json.Unmarshal(head, &hdr); err != nil {
			log.Printf("帧头解析失败: %v", err)
			return
		}
		h.broadcast(hdr, payload)
	}
}

func main() {
	socketPath := flag.String("socket", "/tmp/appcast-capture.sock", "采集进程连接的 Unix socket")
	listen := flag.String("listen", "127.0.0.1:8787", "HTTP 监听地址")
	webDir := flag.String("web", "../viewer", "观众端页面目录")
	flag.Parse()

	h := &hub{viewers: map[*viewer]struct{}{}}

	go func() {
		if err := h.serveCapture(*socketPath); err != nil {
			log.Fatalf("采集监听失败: %v", err)
		}
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("/offer", h.handleOffer)
	mux.HandleFunc("/health", h.handleHealth)
	mux.Handle("/", http.FileServer(http.Dir(*webDir)))

	log.Printf("AppCast relay 监听 %s，页面 %s", *listen, filepath.Clean(*webDir))
	if err := http.ListenAndServe(*listen, mux); err != nil {
		log.Fatal(err)
	}
}
