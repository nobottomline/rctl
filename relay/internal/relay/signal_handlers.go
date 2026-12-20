package relay

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"sort"
	"sync"
	"time"

	"nhooyr.io/websocket"
)

// signalTunnelEvent is the opaque WebRTC signaling envelope multiplexed over the
// device's main control websocket. The relay never parses SDP or ICE — Payload
// is forwarded verbatim between an admin /signal websocket and the device,
// keyed by the per-connection session id.
type signalTunnelEvent struct {
	Type    string          `json:"type"`
	ID      string          `json:"id"`
	Kind    string          `json:"kind"`
	Payload json.RawMessage `json:"payload,omitempty"`
}

// signalClientMessage is the browser-facing message on the /signal websocket.
type signalClientMessage struct {
	Kind    string          `json:"kind"`
	Payload json.RawMessage `json:"payload,omitempty"`
}

type signalOpenPayload struct {
	AccessMode            string          `json:"access_mode,omitempty"`
	AllowDirect           *bool           `json:"allow_direct,omitempty"`
	Permissions           []string        `json:"permissions,omitempty"`
	AuthorizationRevision int64           `json:"authorization_revision,omitempty"`
	Role                  string          `json:"role"`
	ICE                   json.RawMessage `json:"ice"`
	Scopes                []string        `json:"scopes,omitempty"`
	// ControllerID is the authenticated controller's relay id: opaque, stable
	// and not a credential. It reaches only devices advertising
	// controllerIdentityFeature, which share controller-owned resources
	// between that controller's screen and camera sessions.
	ControllerID string `json:"controller_id,omitempty"`
}

// controllerIdentityFeature is advertised by a device that accepts
// controller_id in the open envelope and by a relay that sends it.
const controllerIdentityFeature = "controller.identity_v1"

// signalConnection is one revocable signaling session: a guest's or a native
// controller's. Grant mutation and registration share the grant's mutex;
// waits for done happen after releasing it, so a closing session can finish
// its own database checks.
type signalConnection struct {
	cancel    context.CancelFunc
	done      chan struct{}
	confirmed bool // written before done closes
	once      sync.Once
}

// finish publishes whether the device confirmed the session gone. The first
// call decides; later ones change nothing.
func (c *signalConnection) finish(confirmed bool) {
	c.once.Do(func() {
		c.confirmed = confirmed
		close(c.done)
	})
}

// waitSignalConnections reports whether the device acknowledged every
// session's retirement within the administrative bound.
func waitSignalConnections(connections []*signalConnection) bool {
	deadline := time.NewTimer(4 * time.Second)
	defer deadline.Stop()
	confirmed := true
	for _, c := range connections {
		select {
		case <-c.done:
			confirmed = confirmed && c.confirmed
		case <-deadline.C:
			return false
		}
	}
	return confirmed
}

// awaitDeviceClosed reads a session's device events until its `closed`
// acknowledgement or the deadline. A device `close` means its cleanup is
// still pending; the relay's route ends with it, so the later `closed`
// cannot arrive here.
func awaitDeviceClosed(events <-chan signalTunnelEvent, deadline time.Time) bool {
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	for {
		var event signalTunnelEvent
		var ok bool
		// An acknowledgement already queued wins over an elapsed deadline.
		select {
		case event, ok = <-events:
		default:
			select {
			case event, ok = <-events:
			case <-timer.C:
				return false
			}
		}
		if !ok || event.Kind == "close" {
			return false
		}
		if event.Kind == "closed" {
			return true
		}
	}
}

const (
	signalSDPMaxBytes       = 262_144
	signalCandidateMaxBytes = 4_096
	signalMIDMaxBytes       = 256
)

func validControllerSignalMessage(message signalClientMessage) bool {
	switch message.Kind {
	case "answer":
		if valid, handled := fastValidSignalPayload("answer", message.Payload); handled {
			return valid
		}
		var payload struct {
			SDP *string `json:"sdp"`
		}
		return json.Unmarshal(message.Payload, &payload) == nil &&
			payload.SDP != nil && len(*payload.SDP) > 0 && len(*payload.SDP) <= signalSDPMaxBytes
	case "candidate":
		if valid, handled := fastValidSignalPayload("candidate", message.Payload); handled {
			return valid
		}
		var payload struct {
			Candidate *string `json:"candidate"`
			MID       *string `json:"mid"`
		}
		return json.Unmarshal(message.Payload, &payload) == nil &&
			payload.Candidate != nil && payload.MID != nil &&
			len(*payload.Candidate) > 0 && len(*payload.Candidate) <= signalCandidateMaxBytes &&
			len(*payload.MID) <= signalMIDMaxBytes
	default:
		return false
	}
}

func validDeviceSignalMessage(message signalTunnelEvent) bool {
	if message.Kind == "authorization_challenge" {
		_, ok := parseAuthorizationChallenge(message.Payload)
		return ok
	}
	if message.Kind == "closed" {
		return len(message.Payload) == 0 || string(message.Payload) == "null"
	}
	if message.Kind == "close" {
		return len(message.Payload) == 0 || string(message.Payload) == "null"
	}
	clientMessage := signalClientMessage{Kind: message.Kind, Payload: message.Payload}
	if message.Kind == "offer" {
		clientMessage.Kind = "answer"
	}
	return (message.Kind == "offer" || message.Kind == "candidate") &&
		validControllerSignalMessage(clientMessage)
}

// handleSignalWS bridges a browser WebRTC signaling websocket to an approved,
// online device. The signaling session is the websocket connection itself; the
// relay only routes opaque sdp/ice payloads in both directions.
func (s *server) handleSignalWS(w http.ResponseWriter, r *http.Request) {
	if !s.cfg.EnableWebRTC {
		writeErr(w, http.StatusNotFound, "webrtc_disabled")
		return
	}
	role := r.URL.Query().Get("media")
	if role == "" {
		role = "screen"
	}
	if role != "screen" && role != "camera" && role != "operations" {
		writeErr(w, http.StatusBadRequest, "invalid_media_role")
		return
	}
	scopes, controllerID, ok := controllerSignalScopes(r, role)
	if !ok {
		writeErr(w, http.StatusForbidden, "insufficient_scope")
		return
	}
	guest, isGuest := guestFromContext(r.Context())
	deviceID := r.PathValue("id")
	if isGuest {
		if (role == "screen" && !guestHas(guest, "screen.view")) || (role == "camera" && !guestHas(guest, "camera.live")) {
			writeErr(w, 403, "insufficient_permission")
			return
		}
		deviceID = guest.DeviceID
		if reason := s.guestDeviceReady(deviceID, guest.AllowDirect); reason != "" {
			writeErr(w, 409, reason)
			return
		}
	}
	if role == "operations" && !isGuest {
		writeErr(w, 403, "insufficient_permission")
		return
	}
	dc := s.getDevice(deviceID)
	if dc == nil {
		writeErr(w, http.StatusNotFound, "device_offline")
		return
	}
	// Validate the selected transport, not only an earlier availability lookup:
	// a device connection may be replaced during an upgrade or downgrade.
	if isGuest && (!hasFeature(dc.features, guestCapability) || ((role != "screen" || guestRequiresOperations(guest.Permissions)) && !hasFeature(dc.features, "guest.operations_v1"))) {
		writeErr(w, http.StatusConflict, "device_guest_access_not_supported")
		return
	}
	if !s.deviceApproved(r.Context(), deviceID) {
		writeErr(w, http.StatusForbidden, "device_not_approved")
		return
	}
	if controllerID != "" && !hasFeature(dc.features, "controller.scoped_sessions") {
		writeErr(w, http.StatusConflict, "device_scoped_sessions_not_supported")
		return
	}
	if controllerID != "" && !hasFeature(dc.features, "controller.authorization_lease_v1") {
		writeErr(w, http.StatusConflict, "device_authorization_lease_not_supported")
		return
	}
	principal, _ := controllerFromContext(r.Context())

	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: s.cfg.AllowInsecure})
	if err != nil {
		return
	}
	ws.SetReadLimit(s.cfg.ReadLimitBytes)
	defer ws.Close(websocket.StatusNormalClosure, "")

	sessionID := randomPrefixedID("sig_", 12)
	sessionContext := r.Context()
	// A guest's or native controller's session can be revoked; the device's
	// `closed` acknowledgement is reported to the administrator who did it.
	var revocable *signalConnection
	// Nothing exists on the device for this session before its open is sent,
	// so there is nothing to close there or to confirm.
	openSent := false
	// The device answered for this session: `closed`, or a `close` of its own
	// (pending cleanup after the relay's close, or a session it retired).
	answered := false
	deviceConfirmed := false
	// publish reports the outcome to an administrator waiting on revocable.
	publish := func(confirmed bool) {
		if revocable != nil {
			revocable.finish(confirmed)
		}
	}
	if isGuest {
		var cancel context.CancelFunc
		sessionContext, cancel = context.WithDeadline(r.Context(), time.Unix(guest.ExpiresAt, 0))
		// A grant change that committed before this lock is seen here; one that
		// commits after it finds this session registered and cancels it.
		s.guestGrantsMu.Lock()
		registered := false
		if s.guestGrantCurrent(sessionContext, guest) {
			revocable = &signalConnection{cancel: cancel, done: make(chan struct{})}
			registered = s.registerGuestConnection(guest, sessionID, revocable)
		}
		s.guestGrantsMu.Unlock()
		defer func() {
			cancel()
			if registered {
				s.unregisterGuestConnection(guest.GrantID, sessionID)
			}
			publish(!openSent || deviceConfirmed)
		}()
		if !registered {
			_ = ws.Close(websocket.StatusPolicyViolation, "guest access ended")
			return
		}
	}
	if controllerID != "" {
		var cancelControllerSignal context.CancelFunc
		sessionContext, cancelControllerSignal = context.WithCancel(r.Context())
		// Revocations commit under the same lock: one before it fails this
		// check, one after it cancels the registered session.
		s.controllerGrantsMu.Lock()
		current := s.controllerGrantCurrent(sessionContext, controllerID, principal.AuthorizationRevision)
		if current {
			revocable = &signalConnection{cancel: cancelControllerSignal, done: make(chan struct{})}
			s.registerControllerSignal(controllerID, sessionID, revocable)
		}
		s.controllerGrantsMu.Unlock()
		defer func() {
			if current {
				s.unregisterControllerSignal(controllerID, sessionID)
			}
			cancelControllerSignal()
			publish(!openSent || deviceConfirmed)
		}()
		if !current {
			_ = ws.Close(websocket.StatusPolicyViolation, "controller access revoked")
			return
		}
	}
	// endUnopened ends a session the device never heard of: the outcome is
	// published before the close handshake, which waits for a cooperative peer.
	endUnopened := func(code websocket.StatusCode, reason string) {
		publish(true)
		_ = ws.Close(code, reason)
	}
	eventCh := make(chan signalTunnelEvent, 32)
	if !dc.registerSignal(sessionID, eventCh) {
		endUnopened(websocket.StatusGoingAway, "device offline")
		return
	}
	// Device writes never use sessionContext. Revocation cancels it, and a
	// websocket write that sees a cancelled context closes the whole device
	// transport, every other session on that device included.
	deviceWriteContext := func() (context.Context, context.CancelFunc) {
		return context.WithTimeout(context.Background(), s.writeTimeout())
	}
	// The device hears `close` once: from retireRevoked, ahead of the
	// controller's close handshake, or when the handler returns.
	var closeOnce sync.Once
	var closeErr error
	var closeDeadline time.Time
	sendDeviceClose := func() {
		closeOnce.Do(func() {
			closeDeadline = time.Now().Add(min(s.writeTimeout(), 2*time.Second))
			ctx, cancel := context.WithDeadline(context.Background(), closeDeadline)
			closeErr = dc.writeJSON(ctx, signalTunnelEvent{Type: "webrtc_signal", ID: sessionID, Kind: "close"})
			cancel()
		})
	}
	defer func() {
		defer dc.unregisterSignal(sessionID)
		if !openSent {
			return
		}
		sendDeviceClose()
		err := closeErr
		if err == nil && revocable != nil && !answered {
			// The device confirms retirement after input/channel teardown. Never mark a
			// cancelled relay socket as proof that a P2P device session has closed.
			deviceConfirmed = awaitDeviceClosed(eventCh, closeDeadline)
			answered = true
		}
		if err == nil && isGuest && !deviceConfirmed {
			err = context.DeadlineExceeded
		}
		if err != nil && dc.ws != nil {
			// This exact transport can no longer deliver revocations. Disconnect
			// it so the daemon drops all sessions owned by it, not a replacement.
			// A native controller's cleanup may legitimately outlast the wait (a
			// package removal finishes); only a failed write drops the transport.
			_ = dc.ws.CloseNow()
		}
	}()

	// Mint the ICE servers once per session (STUN + short-lived TURN creds) and
	// hand the same list to both ends: the device gets it in the "open" payload,
	// the controller/browser in "ready". Empty array when TURN/STUN isn't configured.
	ice := s.iceServersJSON(sessionID)

	open := signalOpenPayload{Role: role, ICE: ice, Scopes: scopes, AuthorizationRevision: principal.AuthorizationRevision}
	if isGuest {
		open.AccessMode = "guest-v1"
		open.Permissions = guest.Permissions
		open.AuthorizationRevision = guest.Revision
		open.AllowDirect = &guest.AllowDirect
		open.Scopes = nil
	}
	if controllerID != "" && hasFeature(dc.features, controllerIdentityFeature) {
		open.ControllerID = controllerID
	}
	openPayload, _ := json.Marshal(open)
	if sessionContext.Err() != nil {
		// Revoked or expired before the device heard of the session.
		endUnopened(websocket.StatusPolicyViolation, "authorization changed")
		return
	}
	// A revocation from here on finds an opened session and closes it below.
	openSent = true
	openCtx, cancel := deviceWriteContext()
	err = dc.writeJSON(openCtx, signalTunnelEvent{Type: "webrtc_signal", ID: sessionID, Kind: "open", Payload: openPayload})
	cancel()
	if err != nil {
		// The device transport failed with the write; it drops every session it
		// owned, which the relay cannot confirm.
		publish(false)
		_ = ws.Close(websocket.StatusInternalError, "device write failed")
		return
	}
	// Writes to the controller never use sessionContext either: a cancelled
	// write drops the socket without the 1008 that stops automatic retry.
	controllerWrite := func(message signalClientMessage) error {
		ctx, cancel := context.WithTimeout(context.Background(), s.writeTimeout())
		defer cancel()
		return wsjsonWrite(ctx, ws, message)
	}
	_ = controllerWrite(signalClientMessage{Kind: "ready", Payload: ice})
	auditFields := []any{"device_id", deviceID, "session_id", sessionID, "media", role}
	if controllerID != "" {
		auditFields = append(auditFields, "controller_id", controllerID, "scopes", scopes)
	}
	if isGuest {
		auditFields = append(auditFields, "grant_id", guest.GrantID)
	}
	s.audit(r, "webrtc_signal_open", auditFields...)

	readDone := make(chan struct{})
	readContext, stopRead := context.WithCancel(r.Context())
	go func() {
		defer close(readDone)
		for {
			messageType, payload, err := ws.Read(readContext)
			if err != nil {
				return
			}
			var msg signalClientMessage
			if messageType != websocket.MessageText || json.Unmarshal(payload, &msg) != nil ||
				!validControllerSignalMessage(msg) {
				_ = ws.Close(websocket.StatusUnsupportedData, "invalid signaling message")
				return
			}
			// After revocation the reader keeps reading, so the controller's close
			// handshake can complete, but forwards nothing more.
			if sessionContext.Err() != nil {
				continue
			}
			out := signalTunnelEvent{Type: "webrtc_signal", ID: sessionID, Kind: msg.Kind, Payload: msg.Payload}
			writeCtx, cancel := deviceWriteContext()
			err = dc.writeJSON(writeCtx, out)
			cancel()
			if err != nil {
				return
			}
		}
	}()

	// ICE negotiation can be the browser's last application message for hours.
	// Keep the revocation transport alive through idle network intermediaries;
	// native authorization challenges are deliberately not sent to the browser.
	// Ping waits must never block grant cancellation or device-event forwarding.
	// The heartbeat runs until the handler ends, not until revocation: a ping
	// write that sees a cancelled context would drop the controller's socket
	// before its 1008 close.
	heartbeatContext, stopHeartbeat := context.WithCancel(r.Context())
	heartbeatDone := signalHeartbeat(heartbeatContext, ws, s.cfg.HeartbeatEvery, s.writeTimeout())
	defer func() {
		stopHeartbeat()
		stopRead()
		<-readDone
		if heartbeatDone != nil {
			<-heartbeatDone
		}
	}()
	// retireRevoked ends a session whose grant was cancelled, changed or ran
	// out (or whose request context ended).
	retireRevoked := func() {
		if isGuest {
			// Do not wait for a peer to cooperate with a closing handshake before
			// delivering retirement to the device. The guest ends on any close.
			_ = ws.CloseNow()
			return
		}
		// The controller learns why (1008 stops its automatic retry), but its
		// close handshake waits for a cooperative peer, so the device hears
		// `close` first and its acknowledgement is published without waiting
		// for the handshake. The reader must keep running until the handshake
		// ends: cancelling it drops the socket without a close frame.
		sendDeviceClose()
		handshake := make(chan struct{})
		go func() {
			defer close(handshake)
			_ = ws.Close(websocket.StatusPolicyViolation, "authorization changed")
		}()
		if closeErr != nil {
			// This transport can no longer deliver revocations; see the deferred
			// teardown. The outcome is unconfirmed.
			if dc.ws != nil {
				_ = dc.ws.CloseNow()
			}
		} else if revocable != nil && !answered {
			deviceConfirmed = awaitDeviceClosed(eventCh, closeDeadline)
		}
		answered = true
		publish(deviceConfirmed)
		<-handshake
	}
	for {
		select {
		case event, ok := <-eventCh:
			if !ok {
				return
			}
			if event.Kind == "closed" || event.Kind == "close" {
				// The device retired the session on its own (an expiry, a failed
				// PeerConnection) or acknowledged it. Either way the session is
				// gone there: that is the device's confirmation, and its transport
				// stays. Its route ends with `close`, so nothing more arrives; the
				// relay still answers with its own `close`.
				answered = true
				deviceConfirmed = true
				if sessionContext.Err() != nil {
					retireRevoked()
				}
				return
			}
			if sessionContext.Err() != nil {
				retireRevoked()
				return
			}
			if event.Kind == "authorization_challenge" {
				challenge, valid := parseAuthorizationChallenge(event.Payload)
				validGrant := false
				renewal := event.Payload
				if valid && isGuest && challenge.Revision == guest.Revision && s.guestGrantCurrent(sessionContext, guest) {
					remaining := time.Until(time.Unix(guest.ExpiresAt, 0)).Milliseconds()
					if remaining > 0 {
						validGrant = true
						renewal, _ = json.Marshal(map[string]any{"nonce": challenge.Nonce, "authorization_revision": challenge.Revision, "remaining_ms": min(remaining, 20000)})
					}
				} else if valid && !isGuest && controllerID != "" && challenge.Revision == principal.AuthorizationRevision {
					validGrant = s.controllerGrantCurrent(sessionContext, controllerID, principal.AuthorizationRevision)
				}
				if !validGrant {
					// A well-formed challenge the current grant does not cover: the
					// grant was revoked, changed or ran out. A malformed one is a
					// device fault and ends the session without that verdict.
					if valid {
						retireRevoked()
					}
					return
				}
				if sessionContext.Err() != nil {
					retireRevoked()
					return
				}
				// Never forward challenges to a controller. Only this authenticated
				// device transport can renew its session's current grant.
				ctx, cancel := deviceWriteContext()
				err := dc.writeJSON(ctx, signalTunnelEvent{Type: "webrtc_signal", ID: sessionID, Kind: "authorization_renew", Payload: renewal})
				cancel()
				if err != nil {
					if sessionContext.Err() != nil {
						retireRevoked()
					}
					return
				}
				continue
			}
			if err := controllerWrite(signalClientMessage{Kind: event.Kind, Payload: event.Payload}); err != nil {
				if sessionContext.Err() != nil {
					retireRevoked()
				}
				return
			}
		case <-readDone:
			if sessionContext.Err() != nil {
				retireRevoked()
			}
			return
		case <-heartbeatDone:
			// A revocation while the heartbeat failed is still a revocation.
			if sessionContext.Err() == nil {
				_ = ws.CloseNow()
				return
			}
			retireRevoked()
			return
		case <-sessionContext.Done():
			retireRevoked()
			return
		}
	}
}

func signalHeartbeat(ctx context.Context, ws *websocket.Conn, interval, timeout time.Duration) <-chan struct{} {
	if interval <= 0 {
		return nil // Preserve the operator's explicit heartbeat-disable setting.
	}
	interval = min(interval, 25*time.Second)
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	timeout = min(timeout, 10*time.Second)
	done := make(chan struct{})
	go func() {
		defer close(done)
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				pingContext, cancel := context.WithTimeout(ctx, timeout)
				err := ws.Ping(pingContext)
				cancel()
				if err != nil {
					return
				}
			}
		}
	}()
	return done
}

type authorizationChallenge struct {
	Revision int64  `json:"authorization_revision"`
	Nonce    string `json:"nonce"`
}

func parseAuthorizationChallenge(payload json.RawMessage) (authorizationChallenge, bool) {
	var value authorizationChallenge
	if len(payload) > 256 || json.Unmarshal(payload, &value) != nil || value.Revision < 1 || value.Revision > 9007199254740991 {
		return value, false
	}
	decoded, err := hex.DecodeString(value.Nonce)
	return value, err == nil && len(decoded) == 32
}

func (s *server) registerControllerSignal(controllerID, sessionID string, connection *signalConnection) {
	s.controllerSignalsMu.Lock()
	defer s.controllerSignalsMu.Unlock()
	if s.controllerSignals == nil {
		s.controllerSignals = make(map[string]map[string]*signalConnection)
	}
	if s.controllerSignals[controllerID] == nil {
		s.controllerSignals[controllerID] = make(map[string]*signalConnection)
	}
	s.controllerSignals[controllerID][sessionID] = connection
}

func (s *server) unregisterControllerSignal(controllerID, sessionID string) {
	s.controllerSignalsMu.Lock()
	defer s.controllerSignalsMu.Unlock()
	sessions := s.controllerSignals[controllerID]
	delete(sessions, sessionID)
	if len(sessions) == 0 {
		delete(s.controllerSignals, controllerID)
	}
}

// closeControllerSignals cancels the controller's signaling sessions and
// returns them for waitSignalConnections, which callers run after releasing
// controllerGrantsMu.
func (s *server) closeControllerSignals(controllerID string) []*signalConnection {
	s.controllerSignalsMu.Lock()
	sessions := s.controllerSignals[controllerID]
	delete(s.controllerSignals, controllerID)
	s.controllerSignalsMu.Unlock()
	closing := make([]*signalConnection, 0, len(sessions))
	for _, connection := range sessions {
		connection.cancel()
		closing = append(closing, connection)
	}
	return closing
}

// An admin-authenticated browser has the legacy full-trust path and therefore
// omits scopes from the device open envelope. A native controller must have the
// scope that exposes the selected media track; its device scopes are forwarded
// to the authenticated device so it can omit unauthorized P2P DataChannels.
// Relay authority such as relay.admin never reaches a device.
func controllerSignalScopes(r *http.Request, role string) ([]string, string, bool) {
	principal, isController := controllerFromContext(r.Context())
	if !isController {
		return nil, "", true
	}
	required := "screen.view"
	if role == "camera" {
		required = "camera"
	}
	if _, allowed := principal.Scopes[required]; !allowed {
		return nil, principal.ControllerID, false
	}
	scopes := make([]string, 0, len(principal.Scopes))
	for scope := range principal.Scopes {
		if isControllerDeviceScope(scope) {
			scopes = append(scopes, scope)
		}
	}
	sort.Strings(scopes)
	return scopes, principal.ControllerID, true
}

func (dc *deviceConn) registerSignal(id string, ch chan signalTunnelEvent) bool {
	dc.mu.Lock()
	defer dc.mu.Unlock()
	if dc.closed {
		return false
	}
	if dc.pendingSignal == nil {
		dc.pendingSignal = make(map[string]chan signalTunnelEvent)
	}
	dc.pendingSignal[id] = ch
	return true
}

func (dc *deviceConn) unregisterSignal(id string) {
	dc.mu.Lock()
	delete(dc.pendingSignal, id)
	dc.mu.Unlock()
}

func (dc *deviceConn) sendSignalEvent(id string, event signalTunnelEvent, terminal bool) {
	dc.mu.Lock()
	ch := dc.pendingSignal[id]
	if ch == nil || dc.closed {
		dc.mu.Unlock()
		return
	}
	select {
	case ch <- event:
		if terminal {
			delete(dc.pendingSignal, id)
		}
	default:
		delete(dc.pendingSignal, id)
		close(ch)
	}
	dc.mu.Unlock()
}
