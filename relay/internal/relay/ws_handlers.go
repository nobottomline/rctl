package relay

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"nhooyr.io/websocket"
)

var wsPingFrame = []byte(`{"type":"ping"}`)

// maxTunnelResponseBody bounds the accumulated base64 body of one chunked
// tunnel response. The device's own REST surface stays far below this
// (/v1/pull accepts 64 MB raw files, about 85 MB base64); the backstop exists
// so an unbounded response cannot grow relay memory without limit. A response
// that crosses the cap fails the request with an explicit error instead of
// delivering a silently truncated body. A var so the overflow path is
// testable without a 128 MB fixture.
var maxTunnelResponseBody int64 = 128 << 20

// maxPendingHTTPPerDevice bounds in-flight tunnel requests on one device
// connection, so a flood of issued-but-unfinished requests cannot accumulate
// unbounded buffers on a single connection. A var so the admission path is
// testable without 128 fixtures.
var maxPendingHTTPPerDevice = 128

// maxDeviceBufferedBytes bounds the total accumulated response bytes across
// all in-flight requests on one device connection, so the per-request
// backstop cannot be multiplied out by many concurrent oversized responses.
// A var so the budget path is testable without a 256 MB fixture.
var maxDeviceBufferedBytes int64 = 256 << 20

// httpBodyBuf accumulates one chunked tunnel response body and remembers
// whether the size backstop was crossed, so the request can fail closed.
type httpBodyBuf struct {
	builder  strings.Builder
	overflow bool
}

type deviceConn struct {
	id             string
	name           string
	daemonVersion  string
	packageVersion string
	browserVersion string
	protocolMajor  int
	protocolMinor  int
	features       []string
	ws             *websocket.Conn

	lastRecvNano atomic.Int64 // UnixNano of last frame arrived from device (lock-free)

	mu             sync.Mutex
	writeMu        sync.Mutex
	closed         bool
	viewer         *websocket.Conn
	pendingHTTP    map[string]chan httpTunnelResponse
	pendingHTTPBuf map[string]*httpBodyBuf // accumulates a chunked http response body (base64) by request id
	bodyHeld       map[string]int64        // assembled bytes delivered to a handler but not yet consumed
	bufBytes       int64                   // live bytes across pendingHTTPBuf and bodyHeld, charged against maxDeviceBufferedBytes
	pendingStream  map[string]chan streamTunnelEvent
	pendingTerm    map[string]chan termTunnelEvent
	pendingSignal  map[string]chan signalTunnelEvent
}

func (s *server) writeTimeout() time.Duration {
	if s.cfg.WriteTimeout > 0 {
		return s.cfg.WriteTimeout
	}
	return 10 * time.Second
}

func (s *server) tunnelTimeout() time.Duration {
	if s.cfg.TunnelTimeout > 0 {
		return s.cfg.TunnelTimeout
	}
	return 30 * time.Second
}

func (s *server) streamStartTimeout() time.Duration {
	if s.cfg.StreamStartTimeout > 0 {
		return s.cfg.StreamStartTimeout
	}
	return 15 * time.Second
}

// normalizeDeviceFeatures trims, bounds, and deduplicates device feature names
// while always returning a non-nil slice so JSON never emits null or duplicates.
func normalizeDeviceFeatures(raw []string) []string {
	clean := make([]string, 0, len(raw))
	seen := make(map[string]struct{}, len(raw))
	for _, feature := range raw {
		feature = strings.TrimSpace(feature)
		if feature == "" || len(feature) > 96 {
			continue
		}
		if _, dup := seen[feature]; dup {
			continue
		}
		seen[feature] = struct{}{}
		clean = append(clean, feature)
	}
	return clean
}

func (s *server) handleDeviceWS(w http.ResponseWriter, r *http.Request) {
	token := bearerToken(r)
	if token == "" {
		writeErr(w, http.StatusUnauthorized, "missing_bearer_token")
		return
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: s.cfg.AllowInsecure})
	if err != nil {
		return
	}
	ws.SetReadLimit(s.cfg.ReadLimitBytes)
	defer ws.Close(websocket.StatusInternalError, "server error")

	var hello struct {
		Type           string `json:"type"`
		DeviceID       string `json:"device_id"`
		DeviceName     string `json:"device_name"`
		DaemonVersion  string `json:"daemon_version"`
		PackageVersion string `json:"package_version"`
		BrowserVersion string `json:"browser_version"`
		Protocol       struct {
			Major int `json:"major"`
			Minor int `json:"minor"`
		} `json:"protocol"`
		Features []string `json:"features"`
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	if err := wsjsonRead(ctx, ws, &hello); err != nil || hello.Type != "hello" {
		ws.Close(websocket.StatusUnsupportedData, "expected hello")
		return
	}
	hello.DeviceName = normalizeDeviceName(hello.DeviceName)
	if len(hello.DaemonVersion) > 64 || len(hello.PackageVersion) > 128 || len(hello.BrowserVersion) > 64 || len(hello.Features) > 128 {
		ws.Close(websocket.StatusUnsupportedData, "invalid capabilities")
		return
	}
	legacyProtocol := hello.Protocol.Major == 0
	if legacyProtocol {
		// Rolling-upgrade bridge for daemon builds that predate negotiation. They
		// spoke protocol 1; this lets operators upgrade the relay first.
		hello.Protocol.Major = protocolMajor
	}
	hello.Features = normalizeDeviceFeatures(hello.Features)
	capabilitiesJSON, _ := json.Marshal(hello.Features)
	if !protocolCompatible(hello.Protocol.Major) {
		// Never consume a one-time enrollment token for a daemon this relay cannot
		// serve. For already-approved devices the secret identifies the DB row, so
		// the admin panel can surface the incompatibility without trusting DeviceID.
		deviceID, secretErr := s.authenticateDeviceSecret(r.Context(), token)
		if secretErr == nil {
			_, _ = s.db.ExecContext(r.Context(), `
UPDATE devices
SET daemon_version=?, browser_version=?, protocol_major=?, protocol_minor=?,
    capabilities_json=?, compatibility_error='protocol_major_mismatch', updated_at=?
WHERE id=?`, hello.DaemonVersion, hello.BrowserVersion, hello.Protocol.Major,
				hello.Protocol.Minor, string(capabilitiesJSON), time.Now().Unix(), deviceID)
		}
		s.audit(r, "device_protocol_rejected", "claimed_device_id", hello.DeviceID,
			"device_protocol_major", hello.Protocol.Major, "relay_protocol_major", protocolMajor,
			"authenticated", secretErr == nil)
		ws.Close(websocket.StatusPolicyViolation, "protocol major incompatible")
		return
	}

	deviceID, status, err := s.authenticateDevice(r, token, hello.DeviceID, hello.DeviceName)
	if err != nil {
		s.audit(r, "device_auth_failed", "claimed_device_id", hello.DeviceID, "reason", err.Error())
		s.log.Warn("device auth rejected", "error", err)
		ws.Close(websocket.StatusPolicyViolation, "auth rejected")
		return
	}
	if _, err := s.db.ExecContext(r.Context(), `
UPDATE devices
SET daemon_version=?, browser_version=?, protocol_major=?, protocol_minor=?,
    capabilities_json=?, compatibility_error=?, updated_at=?
WHERE id=?`, hello.DaemonVersion, hello.BrowserVersion, hello.Protocol.Major,
		hello.Protocol.Minor, string(capabilitiesJSON), "", time.Now().Unix(), deviceID); err != nil {
		s.log.Warn("device capabilities update failed", "error", err)
	}

	dc := &deviceConn{
		id:             deviceID,
		name:           hello.DeviceName,
		daemonVersion:  hello.DaemonVersion,
		packageVersion: hello.PackageVersion,
		browserVersion: hello.BrowserVersion,
		protocolMajor:  hello.Protocol.Major,
		protocolMinor:  hello.Protocol.Minor,
		features:       append([]string(nil), hello.Features...),
		ws:             ws,
		pendingHTTP:    make(map[string]chan httpTunnelResponse),
		pendingHTTPBuf: make(map[string]*httpBodyBuf),
		bodyHeld:       make(map[string]int64),
		pendingStream:  make(map[string]chan streamTunnelEvent),
		pendingTerm:    make(map[string]chan termTunnelEvent),
		pendingSignal:  make(map[string]chan signalTunnelEvent),
	}
	dc.lastRecvNano.Store(time.Now().UnixNano())
	s.registerDevice(dc)
	defer func() {
		s.unregisterDevice(deviceID, dc)
		dc.closeAll()
		_ = ws.Close(websocket.StatusNormalClosure, "")
	}()

	_ = wsjsonWrite(r.Context(), ws, map[string]any{
		"type": "hello_ack", "device_id": deviceID, "status": status,
		"relay_version":   Version,
		"protocol":        map[string]int{"major": protocolMajor, "minor": protocolMinor},
		"features":        relayFeatures,
		"legacy_protocol": legacyProtocol,
	})
	s.audit(r, "device_connected", "device_id", deviceID, "status", status)
	if s.log != nil {
		s.log.Info("device connected", "device_id", deviceID, "status", status)
	}
	hbCtx, hbCancel := context.WithCancel(r.Context())
	hbDone := make(chan struct{})
	go func() {
		defer close(hbDone)
		s.deviceHeartbeat(hbCtx, dc)
	}()
	s.deviceReadLoop(r.Context(), dc)
	hbCancel()
	_ = ws.CloseNow()
	<-hbDone
	s.audit(r, "device_disconnected", "device_id", deviceID)
}

func (s *server) handleClientWS(w http.ResponseWriter, r *http.Request) {
	deviceID := r.PathValue("id")
	dc := s.getDevice(deviceID)
	if dc == nil {
		writeErr(w, http.StatusNotFound, "device_offline")
		return
	}
	if !s.deviceApproved(r.Context(), deviceID) {
		writeErr(w, http.StatusForbidden, "device_not_approved")
		return
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: s.cfg.AllowInsecure})
	if err != nil {
		return
	}
	ws.SetReadLimit(s.cfg.ReadLimitBytes)

	dc.mu.Lock()
	if dc.closed || dc.viewer != nil {
		dc.mu.Unlock()
		ws.Close(websocket.StatusPolicyViolation, "device already has a viewer")
		return
	}
	dc.viewer = ws
	dc.mu.Unlock()

	defer func() {
		dc.mu.Lock()
		if dc.viewer == ws {
			dc.viewer = nil
		}
		dc.mu.Unlock()
		ws.Close(websocket.StatusNormalClosure, "")
	}()

	if s.log != nil {
		s.log.Info("client connected", "device_id", deviceID)
	}
	for {
		msgType, payload, err := ws.Read(r.Context())
		if err != nil {
			return
		}
		writeCtx, cancel := context.WithTimeout(r.Context(), s.writeTimeout())
		err = dc.write(writeCtx, msgType, payload)
		cancel()
		if err != nil {
			return
		}
	}
}

func (s *server) authenticateDevice(r *http.Request, token, claimedID, name string) (string, string, error) {
	ctx := r.Context()
	now := time.Now().Unix()

	// Fast path: if this device secret was already verified as approved, skip the
	// 64 MB Argon2id hash while still checking SQLite status='approved'.
	if len(token) > 0 && len(token) <= 256 {
		cacheKey := s.deviceSecrets.key(token)
		if cachedHash, ok := s.deviceSecrets.get(cacheKey); ok {
			var deviceID string
			stmt, stmtErr := s.cachedStmt(s.readerDB(), stmtDeviceBySecret, `SELECT id FROM devices WHERE device_secret_hash=? AND status='approved'`)
			if stmtErr == nil {
				err := stmt.QueryRowContext(ctx, cachedHash).Scan(&deviceID)
				if err == nil {
					_, _ = s.db.ExecContext(ctx, `UPDATE devices SET name=?, updated_at=?, last_seen_at=? WHERE id=?`, name, now, now, deviceID)
					s.audit(r, "device_secret_authenticated", "device_id", deviceID)
					return deviceID, "approved", nil
				}
				if errors.Is(err, sql.ErrNoRows) {
					s.deviceSecrets.deleteKey(cacheKey)
				} else {
					return "", "", err
				}
			}
		}
	}

	tokenHash := hashToken(token)
	var status string
	var deviceID string
	err := s.readerDB().QueryRowContext(ctx, `SELECT id, status FROM devices WHERE device_secret_hash=? AND status='approved'`, tokenHash).Scan(&deviceID, &status)
	if err == nil {
		if len(token) > 0 && len(token) <= 256 {
			s.deviceSecrets.put(s.deviceSecrets.key(token), deviceID, tokenHash)
		}
		_, _ = s.db.ExecContext(ctx, `UPDATE devices SET name=?, updated_at=?, last_seen_at=? WHERE id=?`, name, now, now, deviceID)
		s.audit(r, "device_secret_authenticated", "device_id", deviceID)
		return deviceID, status, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", "", err
	}

	// Otherwise the token must be a one-time enrollment token. Claiming an
	// enrollment may only CREATE a new pending device, never adopt an existing
	// id: a leaked enrollment token must not be able to hijack the identity of
	// an already-approved device. The check, insert, and single-use consumption
	// run in one transaction so the token cannot be claimed twice concurrently.
	claimedID, ok := normalizeDeviceID(claimedID)
	if !ok {
		return "", "", errors.New("invalid device id")
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return "", "", err
	}
	defer tx.Rollback()

	var enrollmentID string
	var expiresAt int64
	var usedAt, revokedAt sql.NullInt64
	err = tx.QueryRowContext(ctx, `SELECT id, expires_at, used_at, revoked_at FROM enrollments WHERE token_hash=?`, tokenHash).Scan(&enrollmentID, &expiresAt, &usedAt, &revokedAt)
	if err != nil {
		return "", "", errors.New("invalid token")
	}
	if revokedAt.Valid {
		return "", "", errors.New("enrollment revoked")
	}
	if usedAt.Valid {
		return "", "", errors.New("enrollment already used")
	}
	if expiresAt < now {
		return "", "", errors.New("enrollment expired")
	}

	var existing int
	if err := tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM devices WHERE id=?`, claimedID).Scan(&existing); err != nil {
		return "", "", err
	}
	if existing != 0 {
		return "", "", errors.New("device id already registered")
	}

	if _, err := tx.ExecContext(ctx, `
INSERT INTO devices(id, name, status, enroll_token_hash, created_at, updated_at, last_seen_at)
VALUES(?, ?, 'pending', ?, ?, ?, ?)`, claimedID, name, tokenHash, now, now, now); err != nil {
		return "", "", err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE enrollments SET used_at=? WHERE id=?`, now, enrollmentID); err != nil {
		return "", "", err
	}
	if err := tx.Commit(); err != nil {
		return "", "", err
	}

	s.audit(r, "device_enrollment_claimed", "device_id", claimedID, "enrollment_id", enrollmentID)
	return claimedID, "pending", nil
}

func (s *server) authenticateDeviceSecret(ctx context.Context, token string) (string, error) {
	if len(token) == 0 || len(token) > 256 {
		return "", errors.New("invalid token")
	}
	stmt, err := s.cachedStmt(s.readerDB(), stmtDeviceBySecret, `SELECT id FROM devices WHERE device_secret_hash=? AND status='approved'`)
	if err != nil {
		return "", err
	}
	cacheKey := s.deviceSecrets.key(token)
	if cachedHash, ok := s.deviceSecrets.get(cacheKey); ok {
		var deviceID string
		err := stmt.QueryRowContext(ctx, cachedHash).Scan(&deviceID)
		if err == nil {
			return deviceID, nil
		}
		if errors.Is(err, sql.ErrNoRows) {
			s.deviceSecrets.deleteKey(cacheKey)
			return "", errors.New("invalid token")
		}
		return "", err
	}

	tokenHash := hashToken(token)
	var deviceID string
	err = stmt.QueryRowContext(ctx, tokenHash).Scan(&deviceID)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return "", errors.New("invalid token")
		}
		return "", err
	}
	s.deviceSecrets.put(cacheKey, deviceID, tokenHash)
	return deviceID, nil
}

// deviceHeartbeat pings the device connection on the configured interval. Pings
// keep the relay->device path non-idle so a NAT/firewall does not silently drop
// an idle WebSocket (the cause of devices going stale-online), and detect a dead
// peer: a ping with no pong within the write timeout closes the connection so the
// read loop exits, the device is marked offline, and the device reconnects.
func (s *server) deviceHeartbeat(ctx context.Context, dc *deviceConn) {
	if s.cfg.HeartbeatEvery <= 0 {
		return
	}
	// An idle iOS device refreshes its own activity timer from INBOUND traffic
	// (an arriving packet wakes its network stack) but throttles its OUTBOUND
	// keepalive timers — so it would otherwise declare its own healthy link dead
	// and reconnect. Send a frequent app-level ping the device can observe; cap
	// the interval well below the device's stale window so its throttled timing
	// can't false-trigger a drop.
	interval := s.cfg.HeartbeatEvery
	if interval > 15*time.Second {
		interval = 15 * time.Second
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			reqCtx, cancel := context.WithTimeout(ctx, s.writeTimeout())
			// App-level ping keeps the NAT path warm and prompts the device's pong.
			// We deliberately do NOT use a protocol ping/pong for liveness: a device
			// that's busy (mid large-response, or streaming) can be slow to pong
			// without being dead, and closing it there drops the relay link
			// mid-transfer -- exactly what broke camera/large responses.
			writeErr := dc.write(reqCtx, websocket.MessageText, wsPingFrame)
			cancel()
			if writeErr != nil {
				// Can't even send -> the link really is broken.
				if s.log != nil {
					s.log.Info("heartbeat closing device", "device_id", dc.id, "reason", "write_failed", "error", writeErr.Error())
				}
				_ = dc.ws.Close(websocket.StatusPolicyViolation, "heartbeat write failed")
				return
			}
			// Liveness = RECEIVED activity: the device pongs every tick and streams
			// signaling/response frames, so genuine silence (nothing at all for a few
			// intervals) is the only true-dead signal. A busy device stays connected.
			silent := time.Duration(time.Now().UnixNano() - dc.lastRecvNano.Load())
			if silent > 3*interval {
				if s.log != nil {
					s.log.Info("heartbeat closing device", "device_id", dc.id, "reason", "silent", "silent_ms", silent.Milliseconds())
				}
				_ = dc.ws.Close(websocket.StatusPolicyViolation, "device silent")
				return
			}
		}
	}
}

func (s *server) deviceReadLoop(ctx context.Context, dc *deviceConn) {
	for {
		msgType, payload, err := dc.ws.Read(ctx)
		if err != nil {
			if s.log != nil {
				s.log.Info("device read loop ended", "device_id", dc.id, "error", err.Error())
			}
			return
		}
		dc.lastRecvNano.Store(time.Now().UnixNano()) // any frame proves the device is alive
		if msgType == websocket.MessageText && dc.handleControlMessage(payload) {
			continue
		}
		dc.mu.Lock()
		viewer := dc.viewer
		dc.mu.Unlock()
		if viewer != nil {
			writeCtx, cancel := context.WithTimeout(ctx, s.writeTimeout())
			_ = viewer.Write(writeCtx, msgType, payload)
			cancel()
		}
	}
}

func (s *server) handleDeviceStreamWS(w http.ResponseWriter, r *http.Request) {
	token := bearerToken(r)
	if token == "" {
		writeErr(w, http.StatusUnauthorized, "missing_bearer_token")
		return
	}
	deviceID, err := s.authenticateDeviceSecret(r.Context(), token)
	if err != nil {
		writeErr(w, http.StatusUnauthorized, "auth_rejected")
		return
	}
	dc := s.getDevice(deviceID)
	if dc == nil {
		writeErr(w, http.StatusNotFound, "device_offline")
		return
	}
	streamID := r.PathValue("streamID")
	ch := dc.streamChannel(streamID)
	if ch == nil {
		writeErr(w, http.StatusNotFound, "stream_not_found")
		return
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: s.cfg.AllowInsecure})
	if err != nil {
		return
	}
	ws.SetReadLimit(s.cfg.ReadLimitBytes)
	defer ws.Close(websocket.StatusNormalClosure, "")

	for {
		msgType, reader, err := ws.Reader(r.Context())
		if err != nil {
			dc.sendStreamEvent(streamID, ch, streamTunnelEvent{Type: "stream_end", ID: streamID}, true)
			return
		}
		switch msgType {
		case websocket.MessageText:
			p := acquireJSONEncoder()
			_, readErr := io.Copy(&p.buf, reader)
			if readErr != nil {
				releaseJSONEncoder(p)
				dc.sendStreamEvent(streamID, ch, streamTunnelEvent{Type: "stream_end", ID: streamID}, true)
				return
			}
			var event streamTunnelEvent
			unmarshalErr := json.Unmarshal(p.buf.Bytes(), &event)
			releaseJSONEncoder(p)
			if unmarshalErr != nil {
				continue
			}
			if event.ID == "" {
				event.ID = streamID
			}
			if event.ID != streamID {
				continue
			}
			terminal := event.Type == "stream_end"
			if !dc.sendStreamEvent(streamID, ch, event, terminal) || terminal {
				return
			}
		case websocket.MessageBinary:
			// Stream directly into pooled 64 KiB chunks with zero per-chunk
			// heap allocation; handleTunnelStream returns each buffer on write.
			for {
				bp := streamChunkBufPool.Get().(*[]byte)
				buf := *bp
				n, readErr := io.ReadFull(reader, buf)
				if n > 0 {
					ev := streamTunnelEvent{
						Type:      "stream_chunk",
						ID:        streamID,
						BodyBytes: buf[:n],
						poolBuf:   bp,
					}
					if !dc.sendStreamEvent(streamID, ch, ev, false) {
						return
					}
				} else {
					streamChunkBufPool.Put(bp)
				}
				if readErr == io.EOF || readErr == io.ErrUnexpectedEOF {
					break
				}
				if readErr != nil {
					dc.sendStreamEvent(streamID, ch, streamTunnelEvent{Type: "stream_end", ID: streamID}, true)
					return
				}
			}
		}
	}
}

func (dc *deviceConn) handleControlMessage(payload []byte) bool {
	f, fallback, valid := scanControlFrame(payload)
	if !valid {
		if fallback {
			return dc.handleControlMessageSlow(payload)
		}
		return false
	}

	switch string(f.msgType) {
	case "pong", "ping":
		return true
	case "http_response_chunk":
		if len(f.id) == 0 {
			return false
		}
		dc.appendHTTPChunk(f.id, f.data)
		return true
	case "http_response":
		if len(f.id) == 0 {
			return false
		}
		response := httpTunnelResponse{
			Type:        "http_response",
			ID:          string(f.id),
			Status:      f.status,
			ContentType: string(f.contentType),
			Body:        string(f.body),
			Error:       string(f.errMsg),
		}
		dc.settleHTTPResponse(response, false)
		return true
	case "http_response_end":
		if len(f.id) == 0 {
			return false
		}
		response := httpTunnelResponse{
			Type:        "http_response_end",
			ID:          string(f.id),
			Status:      f.status,
			ContentType: string(f.contentType),
			Body:        string(f.body),
			Error:       string(f.errMsg),
		}
		dc.settleHTTPResponse(response, true)
		return true
	case "stream_chunk":
		if len(f.id) == 0 {
			return false
		}
		id := string(f.id)
		dc.sendStreamEvent(id, nil, streamTunnelEvent{
			Type: "stream_chunk",
			ID:   id,
			Body: string(f.body),
		}, false)
		return true
	case "stream_end":
		if len(f.id) == 0 {
			return false
		}
		id := string(f.id)
		dc.sendStreamEvent(id, nil, streamTunnelEvent{
			Type: "stream_end",
			ID:   id,
		}, true)
		return true
	case "stream_start":
		if len(f.id) == 0 {
			return false
		}
		return dc.handleControlMessageSlow(payload)
	case "term_data":
		if len(f.id) == 0 {
			return false
		}
		id := string(f.id)
		dc.sendTermEvent(id, termTunnelEvent{
			Type: "term_data",
			ID:   id,
			Body: string(f.body),
		}, false)
		return true
	case "term_close":
		if len(f.id) == 0 {
			return false
		}
		id := string(f.id)
		dc.sendTermEvent(id, termTunnelEvent{
			Type: "term_close",
			ID:   id,
		}, true)
		return true
	case "term_error":
		if len(f.id) == 0 {
			return false
		}
		id := string(f.id)
		dc.sendTermEvent(id, termTunnelEvent{
			Type:  "term_error",
			ID:    id,
			Error: string(f.errMsg),
		}, true)
		return true
	case "webrtc_signal":
		if len(f.id) == 0 {
			return false
		}
		var kind string
		switch string(f.kind) {
		case "offer":
			kind = "offer"
		case "candidate":
			kind = "candidate"
		case "close":
			kind = "close"
		case "closed":
			kind = "closed"
		case "authorization_challenge":
			kind = "authorization_challenge"
		default:
			return true
		}
		check := signalTunnelEvent{Type: "webrtc_signal", Kind: kind, Payload: f.payload}
		if !validDeviceSignalMessage(check) {
			return true
		}
		var payloadCopy json.RawMessage
		if len(f.payload) > 0 {
			payloadCopy = make(json.RawMessage, len(f.payload))
			copy(payloadCopy, f.payload)
		}
		id := string(f.id)
		dc.sendSignalEvent(id, signalTunnelEvent{
			Type:    "webrtc_signal",
			ID:      id,
			Kind:    kind,
			Payload: payloadCopy,
		}, kind == "close")
		return true
	default:
		return false
	}
}

func (dc *deviceConn) handleControlMessageSlow(payload []byte) bool {
	var envelope struct {
		Type string `json:"type"`
		ID   string `json:"id"`
	}
	if json.Unmarshal(payload, &envelope) != nil {
		return false
	}
	if envelope.Type == "pong" || envelope.Type == "ping" {
		return true
	}
	if envelope.ID == "" {
		return false
	}
	switch envelope.Type {
	case "http_response":
		var response httpTunnelResponse
		if json.Unmarshal(payload, &response) != nil {
			return true
		}
		dc.settleHTTPResponse(response, false)
	case "http_response_chunk":
		var c struct {
			Data string `json:"data"`
		}
		if json.Unmarshal(payload, &c) != nil {
			return true
		}
		dc.appendHTTPChunkString(envelope.ID, c.Data)
	case "http_response_end":
		var response httpTunnelResponse
		if json.Unmarshal(payload, &response) != nil {
			return true
		}
		dc.settleHTTPResponse(response, true)
	case "stream_start", "stream_chunk", "stream_end":
		var event streamTunnelEvent
		if json.Unmarshal(payload, &event) != nil {
			return true
		}
		dc.sendStreamEvent(envelope.ID, nil, event, envelope.Type == "stream_end")
	case "term_data", "term_close", "term_error":
		var event termTunnelEvent
		if json.Unmarshal(payload, &event) != nil {
			return true
		}
		dc.sendTermEvent(envelope.ID, event, envelope.Type == "term_close" || envelope.Type == "term_error")
	case "webrtc_signal":
		var event signalTunnelEvent
		if json.Unmarshal(payload, &event) != nil || !validDeviceSignalMessage(event) {
			return true
		}
		dc.sendSignalEvent(envelope.ID, event, event.Kind == "close")
	default:
		return false
	}
	return true
}

func (dc *deviceConn) appendHTTPChunk(id, data []byte) {
	dc.mu.Lock()
	if dc.pendingHTTP[string(id)] == nil {
		dc.mu.Unlock()
		return
	}
	if dc.pendingHTTPBuf == nil {
		dc.pendingHTTPBuf = make(map[string]*httpBodyBuf)
	}
	b := dc.pendingHTTPBuf[string(id)]
	if b == nil {
		b = &httpBodyBuf{}
		dc.pendingHTTPBuf[string(id)] = b
	}
	if b.overflow || int64(b.builder.Len())+int64(len(data)) > maxTunnelResponseBody || dc.bufBytes+int64(len(data)) > maxDeviceBufferedBytes {
		b.overflow = true
		dc.bufBytes -= int64(b.builder.Len())
		b.builder.Reset()
	} else {
		if b.builder.Len() == 0 && len(data) >= 32<<10 {
			hint := min(int64(len(data))*8, 512<<10, maxTunnelResponseBody, maxDeviceBufferedBytes-dc.bufBytes)
			if hint > int64(len(data)) {
				b.builder.Grow(int(hint))
			}
		}
		_, _ = b.builder.Write(data)
		dc.bufBytes += int64(len(data))
	}
	dc.mu.Unlock()
}

func (dc *deviceConn) appendHTTPChunkString(id, data string) {
	dc.mu.Lock()
	if dc.pendingHTTP[id] == nil {
		dc.mu.Unlock()
		return
	}
	if dc.pendingHTTPBuf == nil {
		dc.pendingHTTPBuf = make(map[string]*httpBodyBuf)
	}
	b := dc.pendingHTTPBuf[id]
	if b == nil {
		b = &httpBodyBuf{}
		dc.pendingHTTPBuf[id] = b
	}
	if b.overflow || int64(b.builder.Len())+int64(len(data)) > maxTunnelResponseBody || dc.bufBytes+int64(len(data)) > maxDeviceBufferedBytes {
		b.overflow = true
		dc.bufBytes -= int64(b.builder.Len())
		b.builder.Reset()
	} else {
		_, _ = b.builder.WriteString(data)
		dc.bufBytes += int64(len(data))
	}
	dc.mu.Unlock()
}

func (dc *deviceConn) settleHTTPResponse(response httpTunnelResponse, useAccumulatedBody bool) {
	id := response.ID
	dc.mu.Lock()
	if b := dc.pendingHTTPBuf[id]; b != nil {
		delete(dc.pendingHTTPBuf, id)
		if b.overflow {
			response.Error = "device_response_too_large"
			response.Body = ""
		} else if useAccumulatedBody {
			response.Body = b.builder.String()
		}
		dc.bufBytes -= int64(b.builder.Len())
	}
	ch := dc.pendingHTTP[id]
	if ch != nil {
		delete(dc.pendingHTTP, id)
		if response.Error != "" {
			response.Body = ""
		}
		if len(response.Body) > 0 && dc.bufBytes+int64(len(response.Body)) > maxDeviceBufferedBytes {
			response.Error = "device_response_too_large"
			response.Body = ""
		}
		if dc.bodyHeld == nil {
			dc.bodyHeld = make(map[string]int64)
		}
		dc.bodyHeld[id] = int64(len(response.Body))
		dc.bufBytes += int64(len(response.Body))
	}
	dc.mu.Unlock()
	if ch != nil {
		select {
		case ch <- response:
		default:
		}
	}
}

// closeAll marks the device connection closed and wakes every waiting HTTP,
// stream, terminal, signaling, and viewer handler so disconnect never leaves
// handlers stuck waiting for timeouts.
func (dc *deviceConn) closeAll() {
	dc.mu.Lock()
	if dc.closed {
		dc.mu.Unlock()
		return
	}
	dc.closed = true
	for id, ch := range dc.pendingHTTP {
		delete(dc.pendingHTTP, id)
		select {
		case ch <- httpTunnelResponse{Type: "http_response", ID: id, Error: "device_disconnected"}:
		default:
		}
	}
	for id, b := range dc.pendingHTTPBuf {
		dc.bufBytes -= int64(b.builder.Len())
		b.builder.Reset()
		delete(dc.pendingHTTPBuf, id)
	}
	for id, ch := range dc.pendingStream {
		delete(dc.pendingStream, id)
		close(ch)
	}
	for id, ch := range dc.pendingTerm {
		delete(dc.pendingTerm, id)
		close(ch)
	}
	for id, ch := range dc.pendingSignal {
		delete(dc.pendingSignal, id)
		close(ch)
	}
	viewer := dc.viewer
	dc.viewer = nil
	dc.mu.Unlock()

	if viewer != nil {
		_ = viewer.Close(websocket.StatusGoingAway, "device disconnected")
	}
}

// registerHTTP bounds in-flight tunnel requests per connection: admission
// counts both waiting requests and delivered-but-unconsumed bodies, so a
// slot is only freed when the handler finishes (unregisterHTTP), not when
// its response merely arrives.
func (dc *deviceConn) registerHTTP(id string, ch chan httpTunnelResponse) bool {
	dc.mu.Lock()
	defer dc.mu.Unlock()
	if dc.closed || len(dc.pendingHTTP)+len(dc.bodyHeld) >= maxPendingHTTPPerDevice {
		return false
	}
	if dc.pendingHTTP == nil {
		dc.pendingHTTP = make(map[string]chan httpTunnelResponse)
	}
	dc.pendingHTTP[id] = ch
	return true
}

func (dc *deviceConn) unregisterHTTP(id string) {
	dc.mu.Lock()
	delete(dc.pendingHTTP, id)
	if b := dc.pendingHTTPBuf[id]; b != nil {
		delete(dc.pendingHTTPBuf, id)
		dc.bufBytes -= int64(b.builder.Len())
	}
	if n, ok := dc.bodyHeld[id]; ok {
		delete(dc.bodyHeld, id)
		dc.bufBytes -= n
	}
	dc.mu.Unlock()
}

func (dc *deviceConn) registerStream(id string, ch chan streamTunnelEvent) bool {
	dc.mu.Lock()
	defer dc.mu.Unlock()
	if dc.closed {
		return false
	}
	if dc.pendingStream == nil {
		dc.pendingStream = make(map[string]chan streamTunnelEvent)
	}
	dc.pendingStream[id] = ch
	return true
}

func (dc *deviceConn) registerTerm(id string, ch chan termTunnelEvent) bool {
	dc.mu.Lock()
	defer dc.mu.Unlock()
	if dc.closed {
		return false
	}
	if dc.pendingTerm == nil {
		dc.pendingTerm = make(map[string]chan termTunnelEvent)
	}
	dc.pendingTerm[id] = ch
	return true
}

func (dc *deviceConn) unregisterTerm(id string) {
	dc.mu.Lock()
	delete(dc.pendingTerm, id)
	dc.mu.Unlock()
}

func (dc *deviceConn) sendTermEvent(id string, event termTunnelEvent, terminal bool) {
	dc.mu.Lock()
	ch := dc.pendingTerm[id]
	if ch == nil || dc.closed {
		dc.mu.Unlock()
		return
	}
	select {
	case ch <- event:
		if terminal {
			delete(dc.pendingTerm, id)
		}
	default:
		delete(dc.pendingTerm, id)
		close(ch)
	}
	dc.mu.Unlock()
}

func (dc *deviceConn) unregisterStream(id string) {
	dc.mu.Lock()
	delete(dc.pendingStream, id)
	dc.mu.Unlock()
}

func (dc *deviceConn) streamChannel(id string) chan streamTunnelEvent {
	dc.mu.Lock()
	defer dc.mu.Unlock()
	return dc.pendingStream[id]
}

// sendStreamEvent delivers an event atomically under dc.mu so concurrent
// senders (control WS, dedicated stream WS, and closeAll) can never race a
// channel send against channel close.
func (dc *deviceConn) sendStreamEvent(id string, expected chan streamTunnelEvent, event streamTunnelEvent, terminal bool) bool {
	dc.mu.Lock()
	ch := dc.pendingStream[id]
	if ch == nil || dc.closed || (expected != nil && ch != expected) {
		dc.mu.Unlock()
		event.release()
		return false
	}
	select {
	case ch <- event:
		if terminal {
			delete(dc.pendingStream, id)
		}
		dc.mu.Unlock()
		return true
	default:
		delete(dc.pendingStream, id)
		close(ch)
		dc.mu.Unlock()
		event.release()
		return false
	}
}

func (dc *deviceConn) write(ctx context.Context, msgType websocket.MessageType, payload []byte) error {
	dc.writeMu.Lock()
	defer dc.writeMu.Unlock()
	return dc.ws.Write(ctx, msgType, payload)
}

func (dc *deviceConn) writeJSON(ctx context.Context, v any) error {
	p := acquireJSONEncoder()
	err := p.enc.Encode(v)
	if err != nil {
		releaseJSONEncoder(p)
		return err
	}
	payload := p.buf.Bytes()
	if len(payload) > 0 && payload[len(payload)-1] == '\n' {
		payload = payload[:len(payload)-1]
	}
	err = dc.write(ctx, websocket.MessageText, payload)
	releaseJSONEncoder(p)
	return err
}

func (s *server) registerDevice(dc *deviceConn) {
	s.mu.Lock()
	old := s.devices[dc.id]
	s.devices[dc.id] = dc
	s.mu.Unlock()
	if old != nil && old.ws != nil {
		_ = old.ws.Close(websocket.StatusPolicyViolation, "replaced by new connection")
	}
}

func (s *server) unregisterDevice(id string, dc *deviceConn) {
	s.mu.Lock()
	if s.devices[id] == dc {
		delete(s.devices, id)
	}
	s.mu.Unlock()
}

func (s *server) getDevice(id string) *deviceConn {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.devices[id]
}

func (s *server) isDeviceOnline(id string) bool {
	return s.getDevice(id) != nil
}

func (s *server) closeDevice(id string, code websocket.StatusCode, reason string) {
	if dc := s.getDevice(id); dc != nil && dc.ws != nil {
		_ = dc.ws.Close(code, reason)
	}
}

func (s *server) sendDeviceControl(id string, msg map[string]any) {
	if dc := s.getDevice(id); dc != nil && dc.ws != nil {
		ctx, cancel := context.WithTimeout(context.Background(), s.writeTimeout())
		_ = dc.writeJSON(ctx, msg)
		cancel()
	}
}

func (s *server) deviceApproved(ctx context.Context, id string) bool {
	stmt, err := s.cachedStmt(s.readerDB(), stmtDeviceApproved, `SELECT 1 FROM devices WHERE id=? AND status='approved'`)
	if err != nil {
		return false
	}
	var one int
	return stmt.QueryRowContext(ctx, id).Scan(&one) == nil
}

func (s *server) deviceWebSocketURL() string {
	base := strings.TrimRight(s.cfg.PublicURL, "/")
	switch {
	case strings.HasPrefix(base, "https://"):
		return "wss://" + strings.TrimPrefix(base, "https://") + "/device"
	case strings.HasPrefix(base, "http://"):
		return "ws://" + strings.TrimPrefix(base, "http://") + "/device"
	default:
		return base + "/device"
	}
}

func (s *server) deviceStreamWebSocketURL(streamID string) string {
	base := strings.TrimRight(s.cfg.PublicURL, "/")
	path := "/device-streams/" + streamID
	switch {
	case strings.HasPrefix(base, "https://"):
		return "wss://" + strings.TrimPrefix(base, "https://") + path
	case strings.HasPrefix(base, "http://"):
		return "ws://" + strings.TrimPrefix(base, "http://") + path
	default:
		return base + path
	}
}
