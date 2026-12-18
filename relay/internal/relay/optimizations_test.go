package relay

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"nhooyr.io/websocket"
)

func TestHMACTokenParityWithStdlib(t *testing.T) {
	keyLengths := []int{0, 1, 31, 32, 63, 64, 65, 128, 300}
	tokLengths := []int{0, 1, 43, 64, 255, 256, 257, 600}

	for _, kl := range keyLengths {
		key := strings.Repeat("k", kl)
		for _, tl := range tokLengths {
			tok := strings.Repeat("t", tl)
			mac := hmac.New(sha256.New, []byte(key))
			mac.Write([]byte(tok))
			want := hex.EncodeToString(mac.Sum(nil))

			if got := hmacToken(key, tok); got != want {
				t.Fatalf("hmacToken(len=%d,len=%d) = %q, want %q", kl, tl, got, want)
			}
			mid := tl / 2
			if got := hmacTokenParts(key, tok[:mid], tok[mid:]); got != want {
				t.Fatalf("hmacTokenParts(len=%d,len=%d) = %q, want %q", kl, tl, got, want)
			}
			if !hmacTokenMatch(want, key, tok[:mid], tok[mid:]) {
				t.Fatalf("hmacTokenMatch returned false for matching token (kl=%d, tl=%d)", kl, tl)
			}
			bad := "0" + want[1:]
			if bad == want {
				bad = "1" + want[1:]
			}
			if hmacTokenMatch(bad, key, tok) {
				t.Fatalf("hmacTokenMatch accepted mismatched digest")
			}
			if hmacTokenMatch("short", key, tok) {
				t.Fatalf("hmacTokenMatch accepted short digest")
			}
		}
	}

	// Verify race-freedom under concurrent pool access.
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			key := fmt.Sprintf("key-%d-%s", id, strings.Repeat("x", id*11))
			tok := fmt.Sprintf("tok-%d", id)
			mac := hmac.New(sha256.New, []byte(key))
			mac.Write([]byte(tok))
			want := hex.EncodeToString(mac.Sum(nil))
			for i := 0; i < 200; i++ {
				if hmacToken(key, tok) != want || !hmacTokenMatch(want, key, tok) {
					t.Errorf("concurrent hmac mismatch")
					return
				}
			}
		}(g)
	}
	wg.Wait()
}

func TestIsPlainASCIIJSONStringExhaustive(t *testing.T) {
	ref := func(s []byte) bool {
		for _, c := range s {
			if c < 0x20 || c >= 0x80 || c == '\\' {
				return false
			}
		}
		return true
	}
	for length := 1; length <= 24; length++ {
		buf := bytes.Repeat([]byte{'A'}, length)
		if !isPlainASCIIJSONString(buf) {
			t.Fatalf("all-ASCII len=%d rejected", length)
		}
		for pos := 0; pos < length; pos++ {
			for b := 0; b < 256; b++ {
				if b == '"' {
					continue // caller stops at '"'
				}
				buf[pos] = byte(b)
				got := isPlainASCIIJSONString(buf)
				want := ref(buf)
				if got != want {
					t.Fatalf("len=%d pos=%d byte=0x%02x: got %v, want %v", length, pos, b, got, want)
				}
			}
			buf[pos] = 'A'
		}
	}
}

func TestScanControlFrameParityAndFallbacks(t *testing.T) {
	dc := &deviceConn{
		pendingHTTP:   make(map[string]chan httpTunnelResponse),
		pendingSignal: make(map[string]chan signalTunnelEvent),
		pendingTerm:   make(map[string]chan termTunnelEvent),
	}

	// Invalid JSON and trailing junk must return false (differential vs encoding/json).
	for _, bad := range []string{
		`not json`,
		`{"type":"pong"} trailing`,
		`{"type":"http_response","id":"http_1"`,
		`[]`,
		`{"type":"http_response","id":"http_1","status":00}`,
		`{"type":"http_response","id":"http_1","status":-01}`,
		`{"type":"http_response","id":"http_1",}`,
		`{"type":"webrtc_signal","id":"s1","kind":"offer","payload":{{"a":1}:2}}`,
		`{"type":"webrtc_signal","id":"s1","kind":"offer","payload":{[1]:2}}`,
		`{"type":"webrtc_signal","id":"s1","kind":"offer","payload":{"sdp":"v=0",}}`,
		`{"type":"webrtc_signal","id":"s1","kind":"offer","payload":[1,]}`,
	} {
		if dc.handleControlMessage([]byte(bad)) {
			t.Fatalf("accepted invalid frame %q", bad)
		}
	}

	// Differential test: validControllerSignalMessage fast path vs stdlib json.Unmarshal.
	signalCases := []struct {
		kind    string
		payload string
	}{
		{"answer", `{"sdp":"v=0\r\n"}`},
		{"answer", `{"sdp":"v=0","extra":[1,2,{"nested":{}}]}`},
		{"answer", `{"sdp":""}`},
		{"answer", `{"sdp":null}`},
		{"answer", `{"sdp":123}`},
		{"answer", `{"SDP":"v=0"}`},
		{"answer", `{"sdp":"v=0","sdp":""}`},
		{"answer", `{"sdp":"v=0",}`},
		{"answer", `{{"a":1}:2,"sdp":"v=0"}`},
		{"answer", `{"sdp":"v=0\u000d\u000a"}`},
		{"candidate", `{"candidate":"candidate:1","mid":"0"}`},
		{"candidate", `{"candidate":"candidate:1","mid":""}`},
		{"candidate", `{"candidate":"","mid":"0"}`},
		{"candidate", `{"candidate":"candidate:1"}`},
		{"candidate", `{"candidate":"candidate:1","mid":null}`},
		{"candidate", `{"candidate":"candidate:1","mid":"0","extra":[true,false,null,-1.5e2]}`},
		{"candidate", `{"candidate":"candidate:1","mid":"0"} junk`},
	}
	refValid := func(kind string, raw []byte) bool {
		switch kind {
		case "answer":
			var p struct {
				SDP *string `json:"sdp"`
			}
			return json.Unmarshal(raw, &p) == nil && p.SDP != nil && len(*p.SDP) > 0 && len(*p.SDP) <= signalSDPMaxBytes
		case "candidate":
			var p struct {
				Candidate *string `json:"candidate"`
				MID       *string `json:"mid"`
			}
			return json.Unmarshal(raw, &p) == nil && p.Candidate != nil && p.MID != nil && len(*p.Candidate) > 0 && len(*p.Candidate) <= signalCandidateMaxBytes && len(*p.MID) <= signalMIDMaxBytes
		default:
			return false
		}
	}
	for _, tc := range signalCases {
		got := validControllerSignalMessage(signalClientMessage{Kind: tc.kind, Payload: json.RawMessage(tc.payload)})
		want := refValid(tc.kind, []byte(tc.payload))
		if got != want {
			t.Fatalf("signal differential mismatch kind=%q payload=%s: got=%v want=%v", tc.kind, tc.payload, got, want)
		}
	}

	// Ping/pong handled cleanly.
	if !dc.handleControlMessage([]byte(`{"type":"pong"}`)) || !dc.handleControlMessage([]byte(`{"type":"ping"}`)) {
		t.Fatal("ping/pong not handled")
	}

	// Escaped keys / unicode escapes / uppercase keys must still succeed via fallback.
	respCh := make(chan httpTunnelResponse, 1)
	dc.registerHTTP("http_esc", respCh)
	if !dc.handleControlMessage([]byte(`{"Type":"http_response","id":"http_esc","status":201,"content_type":"text/plain; charset=\"utf-8\"","body":"aGVsbG8="}`)) {
		t.Fatal("escaped/uppercase frame was not handled")
	}
	resp := <-respCh
	if resp.Status != 201 || resp.ContentType != `text/plain; charset="utf-8"` || resp.Body != "aGVsbG8=" {
		t.Fatalf("unexpected fallback http response: %+v", resp)
	}
	dc.unregisterHTTP("http_esc")

	// WebRTC offer with \r\n escapes inside SDP payload must validate and route cleanly.
	sigCh := make(chan signalTunnelEvent, 4)
	dc.registerSignal("sig_sdp", sigCh)
	sdpFrame := []byte(`{"type":"webrtc_signal","id":"sig_sdp","kind":"offer","payload":{"sdp":"v=0\r\no=- 123 2 IN IP4 127.0.0.1\r\ns=-\r\n"}}`)
	if !dc.handleControlMessage(sdpFrame) {
		t.Fatal("SDP offer frame was not handled")
	}
	ev := <-sigCh
	if ev.Kind != "offer" || !strings.Contains(string(ev.Payload), `v=0\r\n`) {
		t.Fatalf("unexpected signal event: %+v", ev)
	}

	// Term data & close routing.
	termCh := make(chan termTunnelEvent, 4)
	dc.registerTerm("term_1", termCh)
	if !dc.handleControlMessage([]byte(`{"type":"term_data","id":"term_1","body":"aGk="}`)) {
		t.Fatal("term_data not handled")
	}
	if !dc.handleControlMessage([]byte(`{"type":"term_close","id":"term_1"}`)) {
		t.Fatal("term_close not handled")
	}
	if ev1 := <-termCh; ev1.Type != "term_data" || ev1.Body != "aGk=" {
		t.Fatalf("unexpected term_data: %+v", ev1)
	}
	if ev2 := <-termCh; ev2.Type != "term_close" {
		t.Fatalf("unexpected term_close: %+v", ev2)
	}
}

func TestDecodeBase64PooledParity(t *testing.T) {
	sizes := []int{0, 1, 2, 3, 4, 17, 3071, 3072, 3073, 10000, 131072, 600000}
	for _, sz := range sizes {
		raw := make([]byte, sz)
		for i := range raw {
			raw[i] = byte((i*31 + 7) & 0xff)
		}
		enc := base64.StdEncoding.EncodeToString(raw)
		got, sc, err := decodeBase64Pooled(enc)
		if err != nil {
			t.Fatalf("size=%d: decode failed: %v", sz, err)
		}
		if !bytes.Equal(got, raw) {
			t.Fatalf("size=%d: decoded mismatch", sz)
		}
		releaseB64Buf(sc)
	}

	// Line-wrapped base64 (contains \r\n) must decode identically to StdEncoding.
	wrapped := "aGVs\r\nbG8g\nd29y\r\nbGQ="
	got, sc, err := decodeBase64Pooled(wrapped)
	if err != nil || string(got) != "hello world" {
		t.Fatalf("wrapped decode = %q err=%v", got, err)
	}
	releaseB64Buf(sc)

	// Invalid base64 must return error.
	if _, sc, err := decodeBase64Pooled("!!!not-base64!!!"); err == nil {
		releaseB64Buf(sc)
		t.Fatal("expected error for invalid base64")
	}
}

func TestConcurrentSendStreamEventAndCloseAllNoPanic(t *testing.T) {
	for iter := 0; iter < 50; iter++ {
		dc := &deviceConn{
			pendingStream: make(map[string]chan streamTunnelEvent),
			pendingTerm:   make(map[string]chan termTunnelEvent),
			pendingSignal: make(map[string]chan signalTunnelEvent),
		}
		ch := make(chan streamTunnelEvent, 2)
		dc.registerStream("s1", ch)

		var wg sync.WaitGroup
		wg.Add(4)
		go func() {
			defer wg.Done()
			for i := 0; i < 100; i++ {
				bp := streamChunkBufPool.Get().(*[]byte)
				ev := streamTunnelEvent{Type: "stream_chunk", ID: "s1", BodyBytes: (*bp)[:16], poolBuf: bp}
				if !dc.sendStreamEvent("s1", ch, ev, false) {
					return
				}
			}
		}()
		go func() {
			defer wg.Done()
			for i := 0; i < 50; i++ {
				dc.handleControlMessage([]byte(`{"type":"stream_chunk","id":"s1","body":"QUJD"}`))
			}
			dc.handleControlMessage([]byte(`{"type":"stream_end","id":"s1"}`))
		}()
		go func() {
			defer wg.Done()
			for ev := range ch {
				ev.release()
			}
		}()
		go func() {
			defer wg.Done()
			time.Sleep(time.Microsecond * time.Duration(iter%10))
			dc.closeAll()
		}()
		wg.Wait()
	}
}

func TestDeviceCloseAllWakesAllWaiters(t *testing.T) {
	dc := &deviceConn{
		pendingHTTP:    make(map[string]chan httpTunnelResponse),
		pendingHTTPBuf: make(map[string]*httpBodyBuf),
		bodyHeld:       make(map[string]int64),
		pendingStream:  make(map[string]chan streamTunnelEvent),
		pendingTerm:    make(map[string]chan termTunnelEvent),
		pendingSignal:  make(map[string]chan signalTunnelEvent),
	}
	httpCh := make(chan httpTunnelResponse, 1)
	streamCh := make(chan streamTunnelEvent, 1)
	termCh := make(chan termTunnelEvent, 1)
	sigCh := make(chan signalTunnelEvent, 1)

	if !dc.registerHTTP("h1", httpCh) || !dc.registerStream("s1", streamCh) || !dc.registerTerm("t1", termCh) || !dc.registerSignal("g1", sigCh) {
		t.Fatal("initial registrations failed")
	}
	dc.handleControlMessage([]byte(`{"type":"http_response_chunk","id":"h1","data":"YWJj"}`))
	dc.closeAll()

	select {
	case resp := <-httpCh:
		if resp.Error != "device_disconnected" {
			t.Fatalf("http error = %q, want device_disconnected", resp.Error)
		}
	default:
		t.Fatal("http waiter was not woken on disconnect")
	}
	if _, ok := <-streamCh; ok {
		t.Fatal("stream channel not closed")
	}
	if _, ok := <-termCh; ok {
		t.Fatal("term channel not closed")
	}
	if _, ok := <-sigCh; ok {
		t.Fatal("signal channel not closed")
	}
	if dc.bufBytes != 0 {
		t.Fatalf("bufBytes leaked after closeAll: %d", dc.bufBytes)
	}
	if dc.registerHTTP("h2", make(chan httpTunnelResponse, 1)) ||
		dc.registerStream("s2", make(chan streamTunnelEvent, 1)) ||
		dc.registerTerm("t2", make(chan termTunnelEvent, 1)) ||
		dc.registerSignal("g2", make(chan signalTunnelEvent, 1)) {
		t.Fatal("registrations succeeded on closed deviceConn")
	}
}

func TestDeviceSecretCacheRevocationImmediate(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "relay.db")
	wdb, rdb, err := openRelayDB(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	s := &server{
		db:      wdb,
		readDB:  rdb,
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		devices: make(map[string]*deviceConn),
		limiter: newRateLimiter(5 * time.Minute),
	}
	t.Cleanup(s.close)
	if err := s.migrate(context.Background()); err != nil {
		t.Fatal(err)
	}

	secret := "dev_cachetest.secret0123456789abcdef0123456789"
	now := time.Now().Unix()
	if _, err := s.db.Exec(`INSERT INTO devices(id,name,status,device_secret_hash,created_at,updated_at) VALUES('dev1','iPad','approved',?,?,?)`,
		hashToken(secret), now, now); err != nil {
		t.Fatal(err)
	}

	for i := 0; i < 2; i++ {
		id, err := s.authenticateDeviceSecret(context.Background(), secret)
		if err != nil || id != "dev1" {
			t.Fatalf("call %d failed: id=%q err=%v", i, id, err)
		}
	}
	// Revoke directly in SQLite (simulating out-of-band or admin revoke).
	if _, err := s.db.Exec(`UPDATE devices SET status='revoked' WHERE id='dev1'`); err != nil {
		t.Fatal(err)
	}
	if id, err := s.authenticateDeviceSecret(context.Background(), secret); err == nil {
		t.Fatalf("revoked device still authenticated via cache: id=%q", id)
	}
	if _, stillCached := s.deviceSecrets.get(s.deviceSecrets.key(secret)); stillCached {
		t.Fatal("stale secret remained cached after revocation")
	}
}

func TestControllerNonceExpiryCollisionRetry(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "nonce.db")
	wdb, rdb, err := openRelayDB(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	s := &server{
		cfg:     config{SessionSecret: "test-session-secret-0123456789"},
		db:      wdb,
		readDB:  rdb,
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		devices: make(map[string]*deviceConn),
		limiter: newRateLimiter(5 * time.Minute),
	}
	t.Cleanup(s.close)
	if err := s.migrate(context.Background()); err != nil {
		t.Fatal(err)
	}

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKIXPublicKey(&key.PublicKey)
	fp := sha256.Sum256(der)
	now := time.Now()
	_, err = s.db.Exec(`INSERT INTO controllers(id,name,platform,public_key_der,public_key_sha256,scopes_json,status,created_at,last_seen_at)
VALUES('ctl_1','Phone','ios',?,?, '["screen.view"]','active',?,?)`, der, base64.RawURLEncoding.EncodeToString(fp[:]), now.Unix(), now.Unix())
	if err != nil {
		t.Fatal(err)
	}
	tokenID := "cat_test0123456789"
	token := tokenID + ".secret0123456789abcdef0123456789"
	_, err = s.db.Exec(`INSERT INTO controller_tokens(id,controller_id,kind,secret_hash,expires_at,created_at,generation)
VALUES(?,'ctl_1','access',?,?,?,'g1')`, tokenID, hmacToken(s.cfg.SessionSecret, token), now.Add(time.Hour).Unix(), now.Unix())
	if err != nil {
		t.Fatal(err)
	}

	nonce := base64.RawURLEncoding.EncodeToString([]byte("0123456789abcdef01234567"))
	// Seed an expired nonce row and advance lastNoncePrune so the periodic sweep
	// is skipped, forcing the targeted delete-and-retry path.
	_, err = s.db.Exec(`INSERT INTO controller_nonces(controller_id,nonce,expires_at) VALUES('ctl_1',?,?)`, nonce, now.Unix()-5)
	if err != nil {
		t.Fatal(err)
	}
	s.lastNoncePrune.Store(now.Unix())

	makeSigned := func() *http.Request {
		msg := controllerRequestProofMessage(tokenID, now.Unix(), nonce, http.MethodGet, "/api/controller/me", "", emptyBodySHA256B64)
		digest := sha256.Sum256(msg)
		sig, _ := ecdsa.SignASN1(rand.Reader, key, digest[:])
		r := httptest.NewRequest(http.MethodGet, "/api/controller/me", nil)
		r.Header.Set("Authorization", "Bearer "+token)
		r.Header.Set("X-RCTL-Timestamp", strconv.FormatInt(now.Unix(), 10))
		r.Header.Set("X-RCTL-Nonce", nonce)
		r.Header.Set("X-RCTL-Signature", base64.RawURLEncoding.EncodeToString(sig))
		return r
	}

	if _, err := s.authenticateControllerRequest(makeSigned(), "access", now); err != nil {
		t.Fatalf("expired nonce collision was not evicted: %v", err)
	}
	if _, err := s.authenticateControllerRequest(makeSigned(), "access", now); err == nil {
		t.Fatal("live nonce replay was erroneously accepted")
	}
}

func TestOpenRelayDBSplitPoolConcurrency(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "split.db")
	wdb, rdb, err := openRelayDB(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if rdb == nil {
		t.Fatal("expected non-nil read pool for file-backed DB")
	}
	s := &server{
		cfg:     config{SessionSecret: "split-pool-secret"},
		db:      wdb,
		readDB:  rdb,
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		devices: make(map[string]*deviceConn),
		limiter: newRateLimiter(5 * time.Minute),
	}
	t.Cleanup(s.close)
	if err := s.migrate(context.Background()); err != nil {
		t.Fatal(err)
	}
	now := time.Now().Unix()
	secret := "sess-secret-split-pool"
	_, err = s.db.Exec(`INSERT INTO sessions(id,secret_hash,expires_at,created_at,last_seen_at) VALUES('sess_1',?,?,?,?)`,
		hmacToken(s.cfg.SessionSecret, secret), now+3600, now, now)
	if err != nil {
		t.Fatal(err)
	}
	_, err = s.db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev_1','iPad','approved',?,?)`, now, now)
	if err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	errCh := make(chan error, 16)
	for r := 0; r < 8; r++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			req := httptest.NewRequest(http.MethodGet, "/api/admin/devices", nil)
			for i := 0; i < 150; i++ {
				if !s.validSessionToken(req, "sess_1", secret) {
					errCh <- fmt.Errorf("validSessionToken failed at iter %d", i)
					return
				}
				if !s.deviceApproved(context.Background(), "dev_1") {
					errCh <- fmt.Errorf("deviceApproved failed at iter %d", i)
					return
				}
			}
		}()
	}
	for w := 0; w < 2; w++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			actor := auditActor{Kind: "admin", ID: "sess_1"}
			for i := 0; i < 75; i++ {
				s.persistAudit("split_pool_write", "127.0.0.1", "sess_1", "POST", "/test", actor, "w", id, "i", i)
			}
		}(w)
	}
	wg.Wait()
	close(errCh)
	for e := range errCh {
		t.Fatal(e)
	}
}

func TestTermAndSignalExitCleanlyOnDeviceDisconnect(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "disconnect.db")
	wdb, rdb, err := openRelayDB(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	s := &server{
		cfg: config{
			AllowInsecure: true,
			EnableWebRTC:  true,
			WriteTimeout:  2 * time.Second,
			ReadLimitBytes: 1 << 20,
		},
		db:      wdb,
		readDB:  rdb,
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		devices: make(map[string]*deviceConn),
		limiter: newRateLimiter(5 * time.Minute),
	}
	t.Cleanup(s.close)
	if err := s.migrate(context.Background()); err != nil {
		t.Fatal(err)
	}
	now := time.Now().Unix()
	if _, err := s.db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev1','iPad','approved',?,?)`, now, now); err != nil {
		t.Fatal(err)
	}

	// Create a real WS pair for the mock device side so dc.writeJSON works.
	devCtx, devCancel := context.WithCancel(context.Background())
	defer devCancel()
	dcReady := make(chan *deviceConn, 1)
	devSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer ws.CloseNow()
		dc := &deviceConn{
			id:            "dev1",
			ws:            ws,
			pendingHTTP:   make(map[string]chan httpTunnelResponse),
			pendingStream: make(map[string]chan streamTunnelEvent),
			pendingTerm:   make(map[string]chan termTunnelEvent),
			pendingSignal: make(map[string]chan signalTunnelEvent),
		}
		dcReady <- dc
		for {
			if _, _, err := ws.Read(devCtx); err != nil {
				return
			}
		}
	}))
	defer devSrv.Close()
	devPeer, _, err := websocket.Dial(devCtx, "ws"+strings.TrimPrefix(devSrv.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer devPeer.CloseNow()
	go func() {
		for {
			if _, _, err := devPeer.Read(devCtx); err != nil {
				return
			}
		}
	}()
	dc := <-dcReady
	s.devices["dev1"] = dc

	termExited := make(chan struct{})
	sigExited := make(chan struct{})
	mux := http.NewServeMux()
	mux.HandleFunc("GET /term/devices/{id}", func(w http.ResponseWriter, r *http.Request) {
		defer close(termExited)
		s.handleTunnelTermWS(w, r)
	})
	mux.HandleFunc("GET /signal/devices/{id}", func(w http.ResponseWriter, r *http.Request) {
		defer close(sigExited)
		s.handleSignalWS(w, r)
	})
	ts := httptest.NewServer(mux)
	defer ts.Close()

	termClient, _, err := websocket.Dial(devCtx, "ws"+strings.TrimPrefix(ts.URL, "http")+"/term/devices/dev1", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer termClient.CloseNow()
	sigClient, _, err := websocket.Dial(devCtx, "ws"+strings.TrimPrefix(ts.URL, "http")+"/signal/devices/dev1", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer sigClient.CloseNow()
	// Wait for signal "ready" frame so both handlers are actively in their loops.
	var readyMsg signalClientMessage
	if err := wsjsonRead(devCtx, sigClient, &readyMsg); err != nil || readyMsg.Kind != "ready" {
		t.Fatalf("did not receive ready: %+v err=%v", readyMsg, err)
	}

	// Keep both client sockets reading (like real browser tabs) so they complete
	// the WebSocket close handshake and we verify they observe the disconnect.
	termClientClosed := make(chan struct{})
	go func() {
		defer close(termClientClosed)
		for {
			if _, _, err := termClient.Read(devCtx); err != nil {
				return
			}
		}
	}()
	sigClientClosed := make(chan struct{})
	go func() {
		defer close(sigClientClosed)
		for {
			if _, _, err := sigClient.Read(devCtx); err != nil {
				return
			}
		}
	}()

	// Disconnect device -> both handlers and both client sockets must close promptly.
	dc.closeAll()
	for name, ch := range map[string]chan struct{}{
		"term handler":   termExited,
		"signal handler": sigExited,
		"term client":    termClientClosed,
		"signal client":  sigClientClosed,
	} {
		select {
		case <-ch:
		case <-time.After(3 * time.Second):
			t.Fatalf("%s did not exit after device disconnect", name)
		}
	}
}

func TestControlPageAndGuestPageCachingAndInvalidation(t *testing.T) {
	webDir := t.TempDir()
	indexPath := filepath.Join(webDir, "index.html")
	htmlV1 := `<!doctype html><html><head><meta name="rctl-guest-client" content="1"></head><body><script type="module" src="/app.js"></script></body></html>`
	if err := os.WriteFile(indexPath, []byte(htmlV1), 0o644); err != nil {
		t.Fatal(err)
	}

	s := &server{
		cfg: config{WebDir: webDir, EnableWebRTC: true, TunnelMaxBody: 4 << 20},
	}
	p1, err := s.loadControlPageIndex()
	if err != nil || !p1.hasGuestMeta || p1.headEnd <= 0 || p1.scriptIdx <= 0 {
		t.Fatalf("load v1 failed: %+v err=%v", p1, err)
	}
	p1Again, err := s.loadControlPageIndex()
	if err != nil || &p1.raw[0] != &p1Again.raw[0] {
		t.Fatal("expected cached backing slice on unchanged file")
	}

	// Update file with different content & size -> cache must invalidate.
	htmlV2 := `<!doctype html><html><script type="module"></script><head><meta name="rctl-guest-client" content="1"><title>v2</title></head><body></body></html>`
	if err := os.WriteFile(indexPath, []byte(htmlV2), 0o644); err != nil {
		t.Fatal(err)
	}
	p2, err := s.loadControlPageIndex()
	if err != nil || !bytes.Equal(p2.raw, []byte(htmlV2)) || p2.scriptIdx >= p2.headEnd {
		t.Fatalf("cache did not reload updated file: scriptIdx=%d headEnd=%d", p2.scriptIdx, p2.headEnd)
	}
}

func TestSanitizeClientFieldsParity(t *testing.T) {
	input := map[string]any{
		"model_name":   "iPhone <15> & \"Pro\"",
		"screen":       "393×852 @3x",
		"capabilities": []any{"z-cap", "a-cap", "a-cap"},
		"cpu_count":    float64(6),
		"unknown_key":  "dropped",
	}
	got, err := sanitizeClientFields(input, controllerClientFields)
	if err != nil {
		t.Fatal(err)
	}
	wantMap := map[string]any{
		"capabilities": []string{"a-cap", "z-cap"},
		"cpu_count":    int64(6),
		"model_name":   `iPhone <15> & "Pro"`,
		"screen":       "393×852 @3x",
	}
	wantBytes, _ := json.Marshal(wantMap)
	if got != string(wantBytes) {
		t.Fatalf("sanitizeClientFields =\n  %s\nwant:\n  %s", got, wantBytes)
	}

	// Private IPv4-in-IPv6 unmaps cleanly; public IPv4-in-IPv6 and zoned IPv6 fail.
	telOK, err := sanitizeClientFields(map[string]any{"lan_ip": "::ffff:192.168.1.10"}, controllerTelemetryFields)
	if err != nil || telOK != `{"lan_ip":"192.168.1.10"}` {
		t.Fatalf("ipv4-in-ipv6 private = %q err=%v", telOK, err)
	}
	if _, err := sanitizeClientFields(map[string]any{"lan_ip": "::ffff:8.8.8.8"}, controllerTelemetryFields); err == nil {
		t.Fatal("public ipv4-in-ipv6 was accepted")
	}
	if _, err := sanitizeClientFields(map[string]any{"lan_ip": "fc00::1%eth0"}, controllerTelemetryFields); err == nil {
		t.Fatal("zoned ipv6 was accepted")
	}
}
