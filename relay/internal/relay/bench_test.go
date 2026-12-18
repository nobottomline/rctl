package relay

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/nobottomline/rctl/relay/internal/deb"
	"github.com/ulikunitz/xz"
	_ "modernc.org/sqlite"
	"nhooyr.io/websocket"
)

var (
	benchSinkBool   bool
	benchSinkString string
	benchSinkInt64  int64
)

func openBenchSQLite(b *testing.B) (*server, *sql.DB) {
	b.Helper()
	dbPath := filepath.Join(b.TempDir(), "bench.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		b.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	b.Cleanup(func() { _ = db.Close() })
	s := &server{
		cfg: config{
			DatabasePath:       dbPath,
			PublicURL:          "https://relay.example.invalid:443/",
			AdminSecret:        "disposable-bench-admin-secret-0123456789",
			SessionSecret:      "disposable-bench-session-secret-0123456789",
			SessionLifetime:    24 * time.Hour,
			WriteTimeout:       5 * time.Second,
			TunnelTimeout:      10 * time.Second,
			TunnelMaxBody:      2 << 20,
			StreamStartTimeout: 5 * time.Second,
			ReadLimitBytes:     8 << 20,
			HistoryRetention:   30 * 24 * time.Hour,
			TrustProxyHeaders:  true,
			TrustedProxyDepth:  1,
			AdminLimit:         rateLimitConfig{Max: 1_000_000, Window: time.Minute},
			TunnelLimit:        rateLimitConfig{Max: 1_000_000, Window: time.Minute},
			ControllerLimit:    rateLimitConfig{Max: 1_000_000, Window: time.Minute},
			DeviceLimit:        rateLimitConfig{Max: 1_000_000, Window: time.Minute},
		},
		db:      db,
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		devices: make(map[string]*deviceConn),
		limiter: newRateLimiter(5 * time.Minute),
	}
	if err := s.migrate(context.Background()); err != nil {
		b.Fatal(err)
	}
	return s, db
}

func BenchmarkControlMessageSignal(b *testing.B) {
	dc := &deviceConn{
		pendingSignal: make(map[string]chan signalTunnelEvent),
	}
	ch := make(chan signalTunnelEvent, 64)
	dc.registerSignal("sig_bench", ch)
	payload := []byte(`{"type":"webrtc_signal","id":"sig_bench","kind":"candidate","payload":{"candidate":"candidate:842163049 1 udp 1677729535 192.0.2.10 54321 typ srflx raddr 192.168.1.5 rport 54321 generation 0 ufrag abcd network-cost 50","mid":"0"}}`)

	b.SetBytes(int64(len(payload)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if !dc.handleControlMessage(payload) {
			b.Fatal("unhandled")
		}
		ev := <-ch
		benchSinkString = ev.Kind
	}
}

func BenchmarkControlMessageHTTPChunked256KB(b *testing.B) {
	dc := &deviceConn{
		pendingHTTP:    make(map[string]chan httpTunnelResponse),
		pendingHTTPBuf: make(map[string]*httpBodyBuf),
		bodyHeld:       make(map[string]int64),
	}
	raw := bytes.Repeat([]byte("rctl-http-tunnel-payload-0123456"), 256*1024/32)
	b64 := base64.StdEncoding.EncodeToString(raw)
	const numChunks = 8
	chunkLen := len(b64) / numChunks
	chunks := make([][]byte, 0, numChunks)
	for i := 0; i < numChunks; i++ {
		start := i * chunkLen
		end := start + chunkLen
		if i == numChunks-1 {
			end = len(b64)
		}
		chunks = append(chunks, []byte(`{"type":"http_response_chunk","id":"http_bench","data":"`+b64[start:end]+`"}`))
	}
	endMsg := []byte(`{"type":"http_response_end","id":"http_bench","status":200,"content_type":"application/octet-stream"}`)
	respCh := make(chan httpTunnelResponse, 1)

	b.SetBytes(int64(len(raw)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		dc.registerHTTP("http_bench", respCh)
		for _, c := range chunks {
			dc.handleControlMessage(c)
		}
		dc.handleControlMessage(endMsg)
		resp := <-respCh
		if resp.Error != "" || len(resp.Body) != len(b64) {
			b.Fatalf("unexpected resp: err=%q len=%d", resp.Error, len(resp.Body))
		}
		dc.unregisterHTTP("http_bench")
		benchSinkInt64 = int64(len(resp.Body))
	}
}

func BenchmarkControlMessageStreamChunk64KB(b *testing.B) {
	dc := &deviceConn{
		pendingStream: make(map[string]chan streamTunnelEvent),
	}
	ch := make(chan streamTunnelEvent, 32)
	dc.registerStream("stream_bench", ch)
	raw := bytes.Repeat([]byte("S"), 64<<10)
	b64 := base64.StdEncoding.EncodeToString(raw)
	payload := []byte(`{"type":"stream_chunk","id":"stream_bench","body":"` + b64 + `"}`)

	b.SetBytes(int64(len(raw)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if !dc.handleControlMessage(payload) {
			b.Fatal("unhandled")
		}
		ev := <-ch
		benchSinkInt64 = int64(len(ev.Body))
	}
}

func BenchmarkHTTPTunnelProxySmall(b *testing.B) {
	benchmarkHTTPTunnelProxy(b, bytes.Repeat([]byte(`{"ok":true,"v":"1"}`), 50), false)
}

func BenchmarkHTTPTunnelProxyChunked256KB(b *testing.B) {
	benchmarkHTTPTunnelProxy(b, bytes.Repeat([]byte("0123456789abcdef"), 256*1024/16), true)
}

func benchmarkHTTPTunnelProxy(b *testing.B, body []byte, chunked bool) {
	b.Helper()
	s, db := openBenchSQLite(b)
	now := time.Now().Unix()
	if _, err := db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('bench-dev','Bench','approved',?,?)`, now, now); err != nil {
		b.Fatal(err)
	}
	b64 := base64.StdEncoding.EncodeToString(body)

	dc := &deviceConn{
		id:             "bench-dev",
		pendingHTTP:    make(map[string]chan httpTunnelResponse),
		pendingHTTPBuf: make(map[string]*httpBodyBuf),
		bodyHeld:       make(map[string]int64),
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ready := make(chan struct{})
	devSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		ws.SetReadLimit(8 << 20)
		defer ws.CloseNow()
		dc.ws = ws
		close(ready)
		for {
			_, _, err := ws.Read(ctx)
			if err != nil {
				return
			}
		}
	}))
	defer devSrv.Close()

	peerWS, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(devSrv.URL, "http"), nil)
	if err != nil {
		b.Fatal(err)
	}
	peerWS.SetReadLimit(8 << 20)
	defer peerWS.CloseNow()
	<-ready
	s.devices["bench-dev"] = dc

	// Synthetic device responder reading http_request from peerWS and feeding dc.handleControlMessage.
	go func() {
		for {
			_, raw, err := peerWS.Read(ctx)
			if err != nil {
				return
			}
			var req struct {
				ID string `json:"id"`
			}
			if json.Unmarshal(raw, &req) != nil || req.ID == "" {
				continue
			}
			if !chunked {
				dc.handleControlMessage([]byte(`{"type":"http_response","id":"` + req.ID + `","status":200,"content_type":"application/octet-stream","body":"` + b64 + `"}`))
			} else {
				const parts = 8
				step := len(b64) / parts
				for i := 0; i < parts; i++ {
					st := i * step
					en := st + step
					if i == parts-1 {
						en = len(b64)
					}
					dc.handleControlMessage([]byte(`{"type":"http_response_chunk","id":"` + req.ID + `","data":"` + b64[st:en] + `"}`))
				}
				dc.handleControlMessage([]byte(`{"type":"http_response_end","id":"` + req.ID + `","status":200,"content_type":"application/octet-stream"}`))
			}
		}
	}()

	b.SetBytes(int64(len(body)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		req := httptest.NewRequest(http.MethodGet, "/proxy/devices/bench-dev/v1/info", nil)
		req.SetPathValue("id", "bench-dev")
		req.SetPathValue("path", "v1/info")
		w := httptest.NewRecorder()
		s.handleTunnelHTTP(w, req)
		if w.Code != http.StatusOK || w.Body.Len() != len(body) {
			b.Fatalf("status=%d len=%d want=%d", w.Code, w.Body.Len(), len(body))
		}
		benchSinkInt64 = int64(w.Body.Len())
	}
}

func BenchmarkStreamProxyBinary1MB(b *testing.B) {
	s, db := openBenchSQLite(b)
	deviceToken := "dev_bench.secret0123456789abcdef0123456789"
	now := time.Now().Unix()
	if _, err := db.Exec(`INSERT INTO devices(id,name,status,device_secret_hash,created_at,updated_at) VALUES('bench-stream','Bench','approved',?,?,?)`,
		hashToken(deviceToken), now, now); err != nil {
		b.Fatal(err)
	}

	mux := http.NewServeMux()
	s.routes(mux)
	httpSrv := httptest.NewServer(mux)
	defer httpSrv.Close()
	s.cfg.PublicURL = httpSrv.URL
	s.cfg.AllowInsecure = true

	// Login admin session once for /stream requests.
	loginReq, _ := http.NewRequest(http.MethodPost, httpSrv.URL+"/api/admin/login", strings.NewReader(`{"secret":"`+s.cfg.AdminSecret+`"}`))
	loginReq.Header.Set("Content-Type", "application/json")
	loginResp, err := httpSrv.Client().Do(loginReq)
	if err != nil {
		b.Fatal(err)
	}
	var adminCookie *http.Cookie
	for _, c := range loginResp.Cookies() {
		if c.Name == "rctl_session" {
			adminCookie = c
		}
	}
	loginResp.Body.Close()
	if adminCookie == nil {
		b.Fatal("no admin cookie")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Connect fake device WS to /device.
	devWS, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(httpSrv.URL, "http")+"/device", &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + deviceToken}},
	})
	if err != nil {
		b.Fatal(err)
	}
	defer devWS.CloseNow()
	if err := wsjsonWrite(ctx, devWS, map[string]any{
		"type": "hello", "device_id": "bench-stream", "device_name": "Bench",
		"protocol": map[string]int{"major": protocolMajor, "minor": protocolMinor},
	}); err != nil {
		b.Fatal(err)
	}
	var ack map[string]any
	if err := wsjsonRead(ctx, devWS, &ack); err != nil {
		b.Fatal(err)
	}

	chunk := bytes.Repeat([]byte{0x5a}, 64<<10)
	const chunksPerStream = 16 // 1 MiB total

	// Device responder: on stream_open, dial stream_url and push 1 MiB binary chunks.
	go func() {
		for {
			_, raw, err := devWS.Read(ctx)
			if err != nil {
				return
			}
			var msg struct {
				Type      string `json:"type"`
				ID        string `json:"id"`
				StreamURL string `json:"stream_url"`
			}
			if json.Unmarshal(raw, &msg) != nil || msg.Type != "stream_open" {
				continue
			}
			go func(id, streamURL string) {
				sws, _, err := websocket.Dial(ctx, streamURL, &websocket.DialOptions{
					HTTPHeader: http.Header{"Authorization": []string{"Bearer " + deviceToken}},
				})
				if err != nil {
					return
				}
				defer sws.CloseNow()
				totalLen := int64(len(chunk) * chunksPerStream)
				_ = wsjsonWrite(ctx, sws, streamTunnelEvent{
					Type: "stream_start", ID: id, Status: 200,
					ContentType: "application/octet-stream", ContentLength: &totalLen,
				})
				for j := 0; j < chunksPerStream; j++ {
					if err := sws.Write(ctx, websocket.MessageBinary, chunk); err != nil {
						return
					}
				}
				_ = wsjsonWrite(ctx, sws, streamTunnelEvent{Type: "stream_end", ID: id})
			}(msg.ID, msg.StreamURL)
		}
	}()

	const totalBytes = 1 << 20
	b.SetBytes(totalBytes)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		req, _ := http.NewRequest(http.MethodGet, httpSrv.URL+"/stream/devices/bench-stream/v1/pull_stream", nil)
		req.AddCookie(adminCookie)
		resp, err := httpSrv.Client().Do(req)
		if err != nil {
			b.Fatal(err)
		}
		n, err := io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != 200 || n != totalBytes {
			b.Fatalf("stream status=%d bytes=%d err=%v", resp.StatusCode, n, err)
		}
		benchSinkInt64 = n
	}
}

func BenchmarkRateLimiterAllowParallel(b *testing.B) {
	l := newRateLimiter(5 * time.Minute)
	cfg := rateLimitConfig{Max: 1_000_000, Window: time.Minute}
	keys := make([]string, 128)
	for i := range keys {
		keys[i] = fmt.Sprintf("tunnel:198.51.100.%d", i+1)
	}
	now := time.Unix(1_700_000_000, 0)
	b.ReportAllocs()
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		var i uint64
		for pb.Next() {
			ok, _ := l.allow(keys[i&127], cfg, now)
			benchSinkBool = ok
			i++
		}
	})
}

func BenchmarkRateLimiterUniqueIPFlood(b *testing.B) {
	l := newRateLimiter(5 * time.Minute)
	cfg := rateLimitConfig{Max: 60, Window: time.Minute}
	now := time.Unix(1_700_000_000, 0)
	keys := make([]string, 4096)
	for i := range keys {
		keys[i] = fmt.Sprintf("login:10.%d.%d.%d", (i>>16)&255, (i>>8)&255, i&255)
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		ok, _ := l.allow(keys[i&4095], cfg, now)
		benchSinkBool = ok
	}
}

func BenchmarkClientIPForwarded(b *testing.B) {
	s := &server{cfg: config{TrustProxyHeaders: true, TrustedProxyDepth: 1}}
	r := &http.Request{
		RemoteAddr: "127.0.0.1:44321",
		Header: http.Header{
			"X-Forwarded-For": []string{"203.0.113.1, 203.0.113.2, 198.51.100.42"},
			"X-Real-Ip":       []string{"198.51.100.42"},
		},
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		benchSinkString = s.clientIP(r)
	}
}

func BenchmarkOriginCheck(b *testing.B) {
	s := &server{cfg: config{PublicURL: "https://Relay.Example.Invalid:443/"}}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		benchSinkBool = s.publicOriginMatches("https://relay.example.invalid")
	}
}

func BenchmarkHMACToken(b *testing.B) {
	const key = "disposable-bench-session-secret-0123456789abcdef"
	const tok = "sess_abcdef1234567890.0123456789abcdefghijklmnopqrstuvwxyz"
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		benchSinkString = hmacToken(key, tok)
	}
}

func BenchmarkValidSessionToken(b *testing.B) {
	s, db := openBenchSQLite(b)
	now := time.Now().Unix()
	secret := "bench-session-secret-token-value-123456"
	if _, err := db.Exec(`INSERT INTO sessions(id,secret_hash,expires_at,created_at,last_seen_at) VALUES('sess_bench',?,?,?,?)`,
		hmacToken(s.cfg.SessionSecret, secret), now+3600, now, now); err != nil {
		b.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/api/admin/devices", nil)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		ok := s.validSessionToken(req, "sess_bench", secret)
		if !ok {
			b.Fatal("expected valid session")
		}
		benchSinkBool = ok
	}
}

func BenchmarkAuthenticateDeviceSecret(b *testing.B) {
	s, db := openBenchSQLite(b)
	token := "dev_bench.secret0123456789abcdef0123456789"
	now := time.Now().Unix()
	if _, err := db.Exec(`INSERT INTO devices(id,name,status,device_secret_hash,created_at,updated_at) VALUES('dev_bench','Bench','approved',?,?,?)`,
		hashToken(token), now, now); err != nil {
		b.Fatal(err)
	}
	ctx := context.Background()
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		id, err := s.authenticateDeviceSecret(ctx, token)
		if err != nil || id != "dev_bench" {
			b.Fatalf("auth failed: id=%q err=%v", id, err)
		}
		benchSinkString = id
	}
}

func BenchmarkAuthenticateControllerRequest(b *testing.B) {
	s, db := openBenchSQLite(b)
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		b.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(&key.PublicKey)
	if err != nil {
		b.Fatal(err)
	}
	fp := sha256.Sum256(der)
	now := time.Now()
	if _, err := db.Exec(`INSERT INTO controllers(id,name,platform,public_key_der,public_key_sha256,scopes_json,status,created_at,last_seen_at)
VALUES('ctl_bench','Bench','ios',?,?, '["screen.view","device.control"]','active',?,?)`,
		der, base64.RawURLEncoding.EncodeToString(fp[:]), now.Unix(), now.Unix()); err != nil {
		b.Fatal(err)
	}
	tokenID := "cat_bench0123456789"
	token := tokenID + ".secret0123456789abcdef0123456789"
	if _, err := db.Exec(`INSERT INTO controller_tokens(id,controller_id,kind,secret_hash,expires_at,created_at,generation)
VALUES(?,'ctl_bench','access',?,?,?,'gen1')`,
		tokenID, hmacToken(s.cfg.SessionSecret, token), now.Add(time.Hour).Unix(), now.Unix()); err != nil {
		b.Fatal(err)
	}

	// Pre-sign requests outside the timed loop so we benchmark the relay server, not client ECDSA signing.
	const poolSize = 256
	reqs := make([]*http.Request, poolSize)
	bodyHash := sha256.Sum256(nil)
	bodyHashB64 := base64.RawURLEncoding.EncodeToString(bodyHash[:])
	ts := now.Unix()
	tsStr := strconv.FormatInt(ts, 10)
	makeReq := func(seq int) *http.Request {
		var nonceRaw [24]byte
		copy(nonceRaw[:], fmt.Sprintf("bench-nonce-%012d", seq))
		nonce := base64.RawURLEncoding.EncodeToString(nonceRaw[:])
		msg := controllerRequestProofMessage(tokenID, ts, nonce, http.MethodGet, "/api/controller/me", "", bodyHashB64)
		digest := sha256.Sum256(msg)
		sig, err := ecdsa.SignASN1(rand.Reader, key, digest[:])
		if err != nil {
			b.Fatal(err)
		}
		r := httptest.NewRequest(http.MethodGet, "/api/controller/me", nil)
		r.Header.Set("Authorization", "Bearer "+token)
		r.Header.Set("X-RCTL-Timestamp", tsStr)
		r.Header.Set("X-RCTL-Nonce", nonce)
		r.Header.Set("X-RCTL-Signature", base64.RawURLEncoding.EncodeToString(sig))
		return r
	}
	for i := range reqs {
		reqs[i] = makeReq(i)
	}

	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		idx := i % poolSize
		if idx == 0 && i > 0 {
			b.StopTimer()
			_, _ = db.Exec(`DELETE FROM controller_nonces`)
			b.StartTimer()
		}
		p, err := s.authenticateControllerRequest(reqs[idx], "access", now)
		if err != nil {
			b.Fatalf("auth failed at %d: %v", i, err)
		}
		benchSinkString = p.ControllerID
	}
}

func BenchmarkSanitizeControllerTelemetry(b *testing.B) {
	input := map[string]any{
		"battery_level":          float64(82),
		"battery_state":          "charging",
		"low_power":              false,
		"thermal":                "nominal",
		"network":                "wifi",
		"network_expensive":      false,
		"network_constrained":    false,
		"lan_ip":                 "192.168.1.42",
		"memory_available_bytes": float64(1_500_000_000),
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, err := sanitizeClientFields(input, controllerTelemetryFields)
		if err != nil {
			b.Fatal(err)
		}
		benchSinkString = out
	}
}

func BenchmarkNormalizeGuestPermissions(b *testing.B) {
	perms := []string{"device.info", "files.download", "files.list", "input.keyboard", "input.touch", "screen.view"}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, err := normalizeGuestPermissions(perms)
		if err != nil {
			b.Fatal(err)
		}
		benchSinkInt64 = int64(len(out))
	}
}

func BenchmarkSQLiteAuditInsert(b *testing.B) {
	s, _ := openBenchSQLite(b)
	actor := auditActor{Kind: "admin", ID: "sess_bench", UA: "Mozilla/5.0", Hints: `"Chromium";v="120"`}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		s.persistAudit("webrtc_signal_open", "198.51.100.1", "sess_bench", "GET", "/signal/devices/dev1", actor,
			"device_id", "dev1", "session_id", "sig_1", "media", "screen")
	}
}

func BenchmarkSQLiteDeviceApproved(b *testing.B) {
	s, db := openBenchSQLite(b)
	now := time.Now().Unix()
	tx, _ := db.Begin()
	for i := 0; i < 200; i++ {
		_, _ = tx.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES(?,?,'approved',?,?)`,
			fmt.Sprintf("dev_%03d", i), "iPad", now, now)
	}
	_ = tx.Commit()
	ctx := context.Background()
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		ok := s.deviceApproved(ctx, "dev_150")
		if !ok {
			b.Fatal("expected approved")
		}
		benchSinkBool = ok
	}
}

func BenchmarkSQLiteConcurrentReadWrite(b *testing.B) {
	s, db := openBenchSQLite(b)
	now := time.Now().Unix()
	secret := "bench-session-secret-token-value-123456"
	if _, err := db.Exec(`INSERT INTO sessions(id,secret_hash,expires_at,created_at,last_seen_at) VALUES('sess_rw',?,?,?,?)`,
		hmacToken(s.cfg.SessionSecret, secret), now+3600, now, now); err != nil {
		b.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev_rw','Bench','approved',?,?)`, now, now); err != nil {
		b.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/proxy/devices/dev_rw/v1/info", nil)
	actor := auditActor{Kind: "admin", ID: "sess_rw"}
	var ops atomic.Int64
	b.ReportAllocs()
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		for pb.Next() {
			n := ops.Add(1)
			if n%16 == 0 {
				s.persistAudit("bench_event", "198.51.100.1", "sess_rw", "POST", "/api/admin/test", actor, "seq", n)
			} else {
				ok := s.validSessionToken(req, "sess_rw", secret) && s.deviceApproved(req.Context(), "dev_rw")
				if !ok {
					b.Fatal("read failed under concurrency")
				}
				benchSinkBool = ok
			}
		}
	})
}

func BenchmarkSQLiteSplitPoolConcurrentReadWrite(b *testing.B) {
	dbPath := filepath.Join(b.TempDir(), "bench-split.db")
	wdb, rdb, err := openRelayDB(dbPath)
	if err != nil {
		b.Fatal(err)
	}
	s := &server{
		cfg: config{
			DatabasePath:  dbPath,
			SessionSecret: "disposable-bench-session-secret-0123456789",
		},
		db:      wdb,
		readDB:  rdb,
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		devices: make(map[string]*deviceConn),
		limiter: newRateLimiter(5 * time.Minute),
	}
	b.Cleanup(s.close)
	if err := s.migrate(context.Background()); err != nil {
		b.Fatal(err)
	}
	now := time.Now().Unix()
	secret := "bench-session-secret-token-value-123456"
	if _, err := wdb.Exec(`INSERT INTO sessions(id,secret_hash,expires_at,created_at,last_seen_at) VALUES('sess_rw',?,?,?,?)`,
		hmacToken(s.cfg.SessionSecret, secret), now+3600, now, now); err != nil {
		b.Fatal(err)
	}
	if _, err := wdb.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev_rw','Bench','approved',?,?)`, now, now); err != nil {
		b.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/proxy/devices/dev_rw/v1/info", nil)
	actor := auditActor{Kind: "admin", ID: "sess_rw"}
	var ops atomic.Int64
	b.ReportAllocs()
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		for pb.Next() {
			n := ops.Add(1)
			if n%16 == 0 {
				s.persistAudit("bench_event", "198.51.100.1", "sess_rw", "POST", "/api/admin/test", actor, "seq", n)
			} else {
				ok := s.validSessionToken(req, "sess_rw", secret) && s.deviceApproved(req.Context(), "dev_rw")
				if !ok {
					b.Fatal("read failed under concurrency")
				}
				benchSinkBool = ok
			}
		}
	})
}

func BenchmarkSQLiteRetention(b *testing.B) {
	now := time.Now()
	old := now.Add(-45 * 24 * time.Hour).Unix()
	fresh := now.Add(-time.Hour).Unix()

	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		b.StopTimer()
		s, db := openBenchSQLite(b)
		tx, err := db.Begin()
		if err != nil {
			b.Fatal(err)
		}
		if _, err := tx.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev_ret','Bench','approved',?,?)`, old, old); err != nil {
			b.Fatal(err)
		}
		for j := 0; j < 500; j++ {
			revAt := any(old)
			status := "revoked"
			if j%2 == 0 {
				revAt = fresh
			}
			if j%5 == 0 {
				status = "active"
				revAt = nil
			}
			_, _ = tx.Exec(`INSERT INTO controllers(id,name,platform,public_key_der,public_key_sha256,scopes_json,status,created_at,revoked_at) VALUES(?,?, 'ios', ?, ?, '["screen.view"]', ?, ?, ?)`,
				fmt.Sprintf("ctl_%d", j), "Phone", []byte{1}, fmt.Sprintf("fp_%d", j), status, old, revAt)
			exp := old
			if j%2 == 0 {
				exp = fresh + 7200
			}
			_, _ = tx.Exec(`INSERT INTO enrollments(id,token_hash,expires_at,created_at) VALUES(?,?,?,?)`,
				fmt.Sprintf("enr_%d", j), fmt.Sprintf("th_%d", j), exp, old)
		}
		for j := 0; j < 200; j++ {
			exp := old
			if j%2 == 0 {
				exp = fresh + 7200
			}
			_, _ = tx.Exec(`INSERT INTO guest_grants(id,device_id,label,permissions_json,expires_at,created_at,invitation_hash,claim_deadline) VALUES(?,'dev_ret','Guest','["screen.view"]',?,?,?,?)`,
				fmt.Sprintf("gg_%d", j), exp, old, fmt.Sprintf("ih_%d", j), exp)
		}
		if err := tx.Commit(); err != nil {
			b.Fatal(err)
		}
		b.StartTimer()

		c, e := s.applyHistoryRetention(context.Background(), now)
		if c == 0 || e == 0 {
			b.Fatalf("expected deletions, got c=%d e=%d", c, e)
		}
		benchSinkInt64 = c + e
	}
}

func benchDebFixture(b *testing.B, format string, payloadSize int) []byte {
	b.Helper()
	payload := make([]byte, payloadSize)
	var x uint64 = 0x9e3779b97f4a7c15
	for i := 0; i < payloadSize; {
		end := min(i+512, payloadSize)
		for ; i < end; i++ {
			x ^= x << 13
			x ^= x >> 7
			x ^= x << 17
			payload[i] = byte(x)
		}
		end = min(i+512, payloadSize)
		const snippet = "function renderFrame(ctx,buf,len){if(len<=0)return;ctx.draw(buf,0,len);}/*rctl*/"
		for j := 0; i < end; i, j = i+1, (j+1)%len(snippet) {
			payload[i] = snippet[j]
		}
	}

	var ctrlTar bytes.Buffer
	ctw := tar.NewWriter(&ctrlTar)
	ctrlText := "Package: com.greatlove.rctl\nVersion: 0.4.4\nArchitecture: iphoneos-arm\n"
	_ = ctw.WriteHeader(&tar.Header{Name: "control", Mode: 0o644, Typeflag: tar.TypeReg, Size: int64(len(ctrlText))})
	_, _ = io.WriteString(ctw, ctrlText)
	_ = ctw.Close()
	var ctrlGz bytes.Buffer
	czw := gzip.NewWriter(&ctrlGz)
	_, _ = czw.Write(ctrlTar.Bytes())
	_ = czw.Close()

	var dataTar bytes.Buffer
	dtw := tar.NewWriter(&dataTar)
	_ = dtw.WriteHeader(&tar.Header{Name: "usr/local/bin/rctld", Mode: 0o755, Typeflag: tar.TypeReg, Size: int64(len(payload))})
	_, _ = dtw.Write(payload)
	_ = dtw.Close()

	var dataComp bytes.Buffer
	switch format {
	case "data.tar.gz":
		zw := gzip.NewWriter(&dataComp)
		_, _ = zw.Write(dataTar.Bytes())
		_ = zw.Close()
	case "data.tar.xz":
		xw, err := xz.NewWriter(&dataComp)
		if err != nil {
			b.Fatal(err)
		}
		_, _ = xw.Write(dataTar.Bytes())
		_ = xw.Close()
	}

	var out bytes.Buffer
	out.WriteString("!<arch>\n")
	writeMember := func(name string, data []byte) {
		hdr := fmt.Sprintf("%-16s%-12d%-6d%-6d%-8s%-10d`\n", name+"/", 0, 0, 0, "100644", len(data))
		out.WriteString(hdr)
		out.Write(data)
		if len(data)%2 != 0 {
			out.WriteByte('\n')
		}
	}
	writeMember("debian-binary", []byte("2.0\n"))
	writeMember("control.tar.gz", ctrlGz.Bytes())
	writeMember(format, dataComp.Bytes())
	return out.Bytes()
}

func BenchmarkHandleCreateDevicePackageGzip2MB(b *testing.B) {
	benchmarkHandleCreateDevicePackage(b, "data.tar.gz")
}

func BenchmarkHandleCreateDevicePackageXZ2MB(b *testing.B) {
	benchmarkHandleCreateDevicePackage(b, "data.tar.xz")
}

func benchmarkHandleCreateDevicePackage(b *testing.B, format string) {
	b.Helper()
	s, _ := openBenchSQLite(b)
	base := benchDebFixture(b, format, 2<<20)
	info, err := deb.Inspect(base)
	if err != nil {
		b.Fatal(err)
	}
	s.publicPackage = base
	s.publicPackageInfo = info

	// Ensure packageMu stays uncontended across serial handler invocations.
	var mu sync.Mutex
	b.SetBytes(int64(len(base)))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		mu.Lock()
		req := httptest.NewRequest(http.MethodPost, "/api/admin/device-package", strings.NewReader(`{"label":"Bench iPad","device_name":"Bench iPad"}`))
		w := httptest.NewRecorder()
		s.handleCreateDevicePackage(w, req)
		mu.Unlock()
		if w.Code != http.StatusCreated {
			b.Fatalf("status=%d body=%s", w.Code, w.Body.String())
		}
		benchSinkInt64 = int64(w.Body.Len())
	}
}
