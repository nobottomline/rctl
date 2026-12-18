package relay

import (
	"bytes"
	"html"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

var (
	htmlHeadTag       = []byte("<head>")
	htmlScriptTag     = []byte("<script ")
	htmlGuestMetaMark = []byte(`name="rctl-guest-client" content="1"`)
)

type cachedControlPage struct {
	path         string
	size         int64
	modTime      time.Time
	raw          []byte
	headEnd      int
	scriptIdx    int
	hasGuestMeta bool
}

func (s *server) loadControlPageIndex() (cachedControlPage, error) {
	indexPath := filepath.Join(s.cfg.WebDir, "index.html")
	info, err := os.Stat(indexPath)
	if err != nil {
		return cachedControlPage{}, err
	}
	s.controlPageMu.RLock()
	cached := s.controlPageCache
	s.controlPageMu.RUnlock()
	if cached.path == indexPath && cached.size == info.Size() && cached.modTime.Equal(info.ModTime()) && cached.raw != nil {
		return cached, nil
	}

	raw, err := os.ReadFile(indexPath)
	if err != nil {
		return cachedControlPage{}, err
	}
	headEnd := -1
	if idx := bytes.Index(raw, htmlHeadTag); idx >= 0 {
		headEnd = idx + len(htmlHeadTag)
	}
	entry := cachedControlPage{
		path:         indexPath,
		size:         info.Size(),
		modTime:      info.ModTime(),
		raw:          raw,
		headEnd:      headEnd,
		scriptIdx:    bytes.Index(raw, htmlScriptTag),
		hasGuestMeta: bytes.Contains(raw, htmlGuestMetaMark),
	}
	s.controlPageMu.Lock()
	s.controlPageCache = entry
	s.controlPageMu.Unlock()
	return entry, nil
}

func (s *server) handleControlPage(w http.ResponseWriter, r *http.Request) {
	deviceID := r.PathValue("id")
	if !s.deviceApproved(r.Context(), deviceID) {
		writeErr(w, http.StatusForbidden, "device_not_approved")
		return
	}
	if s.getDevice(deviceID) == nil {
		writeErr(w, http.StatusNotFound, "device_offline")
		return
	}
	page, err := s.loadControlPageIndex()
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "web_client_missing")
		return
	}
	proxyBase := "/proxy/devices/" + deviceID
	streamBase := "/stream/devices/" + deviceID
	termBase := "/term/devices/" + deviceID
	// Tell the page WebRTC is available so it pulls video from an RTP track and
	// sends input over the control DataChannel instead of the /stream tunnel.
	webrtc := "0"
	if s.cfg.EnableWebRTC {
		webrtc = "1"
	}
	inject := `<script>
window.RCTL_PROXY_BASE="` + html.EscapeString(proxyBase) + `";
window.RCTL_STREAM_BASE="` + html.EscapeString(streamBase) + `";
window.RCTL_TERM_WS_BASE="` + html.EscapeString(termBase) + `";
window.RCTL_RELAY_DEVICE_ID="` + html.EscapeString(deviceID) + `";
window.RCTL_WEBRTC=` + webrtc + `;
window.RCTL_RELAY_VERSION="` + html.EscapeString(Version) + `";
window.RCTL_RELAY_PROTOCOL_MAJOR=` + strconv.Itoa(protocolMajor) + `;
window.RCTL_RELAY_PROTOCOL_MINOR=` + strconv.Itoa(protocolMinor) + `;
window.RCTL_RELAY_TUNNEL_MAX_BODY=` + strconv.FormatInt(s.cfg.TunnelMaxBody, 10) + `;
</script>
`
	// connect-src also allows STUN/TURN schemes so RTCPeerConnection can reach the
	// ICE servers (some browsers enforce CSP on ICE URLs).
	// img-src allows https so the System Inspector can show repo package icons
	// (images only -- no frame-src, so untrusted repo HTML is never embedded here;
	// depictions open in a separate browser tab instead).
	// script-src 'wasm-unsafe-eval' lets the page compile the bundled Opus decoder
	// WASM (the iOS Safari < 26 audio fallback); it permits WASM compilation only,
	// NOT arbitrary eval, so it's far narrower than 'unsafe-eval'.
	w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; font-src 'self' data:; connect-src 'self' ws: wss: stun: turn: turns:; img-src 'self' data: blob: https:; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	if page.headEnd >= 0 {
		_, _ = w.Write(page.raw[:page.headEnd])
		_, _ = io.WriteString(w, inject)
		_, _ = w.Write(page.raw[page.headEnd:])
		return
	}
	_, _ = w.Write(page.raw)
}
