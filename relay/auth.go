package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"log"
	"net"
	"net/http"
	"os/exec"
	"sync"
	"time"
)

// auth 按 ADR-0001 的两种身份来源做访问控制。
//   none       不做校验，只用于本机开发
//   whois      用来源 IP 反查 tailnet 身份，与 session.owner 比对
//   capability 一次性 token 换设备 cookie，之后按 cookie 放行
type auth struct {
	mode  string
	whois *whoisCache
}

func newAuth(mode string) *auth {
	if mode == "" {
		mode = "none"
	}
	a := &auth{mode: mode}
	if mode == "whois" {
		a.whois = &whoisCache{entries: map[string]whoisEntry{}}
	}
	if mode != "none" && mode != "whois" && mode != "capability" {
		log.Printf("未知 authn 模式 %q，按 none 处理", mode)
		a.mode = "none"
	}
	return a
}

func (a *auth) canView(r *http.Request, s *session) bool {
	switch a.mode {
	case "whois":
		id := a.whois.lookup(remoteHost(r))
		return id != "" && s.owner != "" && id == s.owner
	case "capability":
		return s.hasDevice(r)
	default:
		return true
	}
}

// --- whois ---

type whoisEntry struct {
	id string
	at time.Time
}

type whoisCache struct {
	mu      sync.Mutex
	entries map[string]whoisEntry
}

const whoisTTL = 60 * time.Second

func (c *whoisCache) lookup(ip string) string {
	if ip == "" {
		return ""
	}
	c.mu.Lock()
	if e, ok := c.entries[ip]; ok && time.Since(e.at) < whoisTTL {
		c.mu.Unlock()
		return e.id
	}
	c.mu.Unlock()

	id := tailscaleWhois(ip)
	c.mu.Lock()
	c.entries[ip] = whoisEntry{id: id, at: time.Now()}
	c.mu.Unlock()
	return id
}

func tailscaleWhois(ip string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	out, err := exec.CommandContext(ctx, "tailscale", "whois", "--json", ip).Output()
	if err != nil {
		log.Printf("tailscale whois %s 失败: %v", ip, err)
		return ""
	}
	var info struct {
		Node struct {
			Name string `json:"Name"`
		} `json:"Node"`
		UserProfile struct {
			LoginName string `json:"LoginName"`
		} `json:"UserProfile"`
	}
	if err := json.Unmarshal(out, &info); err != nil {
		log.Printf("tailscale whois 输出解析失败: %v", err)
		return ""
	}
	if info.UserProfile.LoginName != "" {
		return info.UserProfile.LoginName
	}
	return info.Node.Name
}

func remoteHost(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// --- capability ---

func randomSecret() string {
	b := make([]byte, 24)
	if _, err := rand.Read(b); err != nil {
		return ""
	}
	return hex.EncodeToString(b)
}
