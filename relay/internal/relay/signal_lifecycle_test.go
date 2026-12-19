package relay

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"nhooyr.io/websocket"
)

// Signaling session lifecycle around revocation and device-side closes. The
// device websocket is shared by every session on that device (admin browser,
// guests, other controllers), so no single session's teardown may drop it
// unless the device can no longer be told to close.

var identityFeatures = []string{"controller.scoped_sessions", "controller.authorization_lease_v1", controllerIdentityFeature}

// devicePing checks the device transport is still up; the rig's device side
// reads continuously, so it answers pings.
func devicePing(t *testing.T, dc *deviceConn) error {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	return dc.ws.Ping(ctx)
}

// dialController opens a native signaling websocket without waiting for the
// device's open, for tests that hold the handler before it reaches the device.
func (rig *controllerSignalRig) dialController(t *testing.T) *websocket.Conn {
	t.Helper()
	req := signedControllerRequest(t, rig.ts, rig.key, rig.claim.Tokens.AccessToken, "GET", "/api/controller/devices/dev/signal", nil, time.Now(), randomControllerNonce(t))
	controller, resp, err := websocket.Dial(rig.ctx, "ws"+strings.TrimPrefix(req.URL.String(), "http"), &websocket.DialOptions{HTTPHeader: req.Header})
	if err != nil {
		t.Fatalf("signal dial: %v (%v)", err, resp)
	}
	t.Cleanup(func() { controller.CloseNow() })
	return controller
}

func (rig *controllerSignalRig) revoke(t *testing.T) (map[string]any, time.Duration) {
	t.Helper()
	started := time.Now()
	response := controllerRequest(t, rig.ts, rig.admin.cookie, "POST", "/api/admin/controllers/"+rig.claim.Controller.ID+"/revoke", strings.NewReader(`{}`))
	defer response.Body.Close()
	var result map[string]any
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil || response.StatusCode != 200 {
		t.Fatalf("revoke: %d %v", response.StatusCode, err)
	}
	return result, time.Since(started)
}

func waitFor(t *testing.T, what string, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(2 * time.Millisecond)
	}
}

// S2-D3: a revocation that lands before the open reaches the device. The
// device never heard of the session, so it is not told to close one, its
// transport stays, and the result is confirmed (there is nothing to
// disconnect). The controller still gets 1008.
func TestControllerRevokedBeforeOpenLeavesTheDeviceAlone(t *testing.T) {
	rig := newControllerSignalRig(t, []string{"screen.view"}, identityFeatures, func(string) bool { return true })
	dc := rig.ts.relay.getDevice("dev")
	// Holding the device connection's route table parks the handler between
	// its registration and the open.
	dc.mu.Lock()
	controller := rig.dialController(t)
	waitFor(t, "registration", func() bool {
		rig.ts.relay.controllerSignalsMu.Lock()
		defer rig.ts.relay.controllerSignalsMu.Unlock()
		return len(rig.ts.relay.controllerSignals[rig.claim.Controller.ID]) == 1
	})
	cancelled := make(chan struct{})
	rig.ts.relay.controllerSignalsMu.Lock()
	for _, connection := range rig.ts.relay.controllerSignals[rig.claim.Controller.ID] {
		cancel := connection.cancel
		connection.cancel = func() { cancel(); close(cancelled) }
	}
	rig.ts.relay.controllerSignalsMu.Unlock()
	revoked := make(chan map[string]any, 1)
	go func() { result, _ := rig.revoke(t); revoked <- result }()
	<-cancelled
	released := time.Now()
	dc.mu.Unlock()
	closed := awaitPolicyClose(t, rig.ctx, controller)
	select {
	case result := <-revoked:
		if result["disconnect_confirmed"] != true {
			t.Fatalf("an unopened session is not confirmed: %v", result)
		}
		if waited := time.Since(released); waited > 1500*time.Millisecond {
			t.Fatalf("revocation waited %v for a session the device never had", waited)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("revocation did not return")
	}
	if err := <-closed; websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("not an authorization close: %v", err)
	}
	select {
	case event := <-rig.deviceOpen:
		t.Fatalf("device got an open after revocation: %+v", event)
	case id := <-rig.closes:
		t.Fatalf("device was told to close a session it never opened: %s", id)
	case <-time.After(300 * time.Millisecond):
	}
	if err := devicePing(t, dc); err != nil {
		t.Fatalf("device transport dropped: %v", err)
	}
}

// S2-D4: a grant the relay no longer covers when the device asks to renew
// (here changed behind the session registry's back) ends the session as a
// revocation: the device is told to close and the controller gets 1008, which
// stops its automatic retry.
func TestControllerWithoutCurrentGrantAlwaysGetsPolicyClose(t *testing.T) {
	rig := newControllerSignalRig(t, []string{"screen.view"}, identityFeatures, func(string) bool { return true })
	controller, open := rig.dial(t, "")
	closed := awaitPolicyClose(t, rig.ctx, controller)
	if _, err := rig.ts.db.Exec(`UPDATE controllers SET authorization_revision=authorization_revision+1 WHERE id=?`, rig.claim.Controller.ID); err != nil {
		t.Fatal(err)
	}
	challenge := signalTunnelEvent{Type: "webrtc_signal", ID: open.ID, Kind: "authorization_challenge", Payload: json.RawMessage(`{"nonce":"` + strings.Repeat("b", 64) + `","authorization_revision":1}`)}
	if err := wsjsonWrite(rig.ctx, rig.device, challenge); err != nil {
		t.Fatal(err)
	}
	select {
	case id := <-rig.closes:
		if id != open.ID {
			t.Fatalf("closed %s, want %s", id, open.ID)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("device not told to close")
	}
	if err := <-closed; websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("not an authorization close: %v", err)
	}
	if err := devicePing(t, rig.ts.relay.getDevice("dev")); err != nil {
		t.Fatalf("device transport dropped: %v", err)
	}
}

// S2-D4: when the device can no longer be told to close (its transport broke),
// revocation publishes the unconfirmed result at once instead of waiting for a
// controller that stalls its close handshake.
func TestFailedDeviceClosePublishesWithoutWaitingForTheController(t *testing.T) {
	rig := newControllerSignalRig(t, []string{"screen.view"}, identityFeatures, func(string) bool { return true })
	controller, _ := rig.dial(t, "")
	rig.device.CloseNow()
	waitFor(t, "device transport loss", func() bool { return devicePing(t, rig.ts.relay.getDevice("dev")) != nil })
	result, waited := rig.revoke(t)
	if result["disconnect_confirmed"] != false {
		t.Fatalf("a revocation the device never heard is confirmed: %v", result)
	}
	if waited > 2*time.Second {
		t.Fatalf("revocation waited %v on the controller's close handshake", waited)
	}
	// The controller still learns why once it reads.
	if err := <-awaitPolicyClose(t, rig.ctx, controller); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("not an authorization close: %v", err)
	}
}

// P1: revoking a controller while it is still trickling ICE candidates. The
// reader forwards candidates to the device; a forward must never carry the
// revoked session's cancelled context, which would close the shared device
// transport.
func TestControllerRevocationDuringTrickleKeepsDeviceTransport(t *testing.T) {
	const runs = 8
	for i := 0; i < runs; i++ {
		rig := newControllerSignalRig(t, []string{"screen.view"}, identityFeatures, func(string) bool { return true })
		controller, _ := rig.dial(t, "")
		stop := make(chan struct{})
		trickled := make(chan struct{})
		go func() {
			defer close(trickled)
			candidate := signalClientMessage{Kind: "candidate", Payload: json.RawMessage(`{"candidate":"candidate:1 1 udp 2122260223 192.0.2.1 50000 typ host","mid":"0"}`)}
			for {
				select {
				case <-stop:
					return
				default:
				}
				if wsjsonWrite(rig.ctx, controller, candidate) != nil {
					return
				}
			}
		}()
		time.Sleep(20 * time.Millisecond)
		rig.revoke(t)
		time.Sleep(100 * time.Millisecond)
		close(stop)
		<-trickled
		if err := devicePing(t, rig.ts.relay.getDevice("dev")); err != nil {
			t.Fatalf("run %d: device transport dropped by a revocation during trickle ICE: %v", i, err)
		}
	}
}

// guestSignalRig is a claimed guest grant with a device whose transport the
// test can watch.
type guestSignalRig struct {
	f       guestFixture
	dc      *deviceConn
	device  *websocket.Conn
	server  *httptest.Server
	ctx     context.Context
	grantID string
	cookie  *http.Cookie
}

func newGuestSignalRig(t *testing.T) *guestSignalRig {
	t.Helper()
	f := newGuestFixture(t)
	dc := f.s.getDevice("test-device")
	dc.features = []string{guestCapability, "guest.operations_v1"}
	id, secret := f.create(t, "screen.view", "input.touch")
	cookie := responseCookie(t, f.claim(t, id, secret, f.prepare(t)), guestCookie)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	ready := make(chan struct{})
	deviceServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer ws.CloseNow()
		dc.ws = ws
		close(ready)
		for {
			_, raw, err := ws.Read(ctx)
			if err != nil {
				return
			}
			dc.handleControlMessage(raw)
		}
	}))
	t.Cleanup(deviceServer.Close)
	device, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(deviceServer.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { device.CloseNow() })
	<-ready
	server := httptest.NewServer(f.mux)
	t.Cleanup(server.Close)
	return &guestSignalRig{f: f, dc: dc, device: device, server: server, ctx: ctx, grantID: id, cookie: cookie}
}

func (rig *guestSignalRig) dial(t *testing.T) *websocket.Conn {
	t.Helper()
	headers := http.Header{"Origin": []string{rig.f.s.cfg.PublicURL}, "Cookie": []string{rig.cookie.String()}}
	browser, _, err := websocket.Dial(rig.ctx, "ws"+strings.TrimPrefix(rig.server.URL, "http")+"/api/guest/signal?media=screen", &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { browser.CloseNow() })
	return browser
}

// P2: the device retires a guest session on its own (lease expiry, a failed
// PeerConnection). Its `close` is the device's confirmation; the relay
// answers with its own and keeps the device transport.
func TestGuestDeviceInitiatedCloseKeepsDeviceTransport(t *testing.T) {
	rig := newGuestSignalRig(t)
	browser := rig.dial(t)
	var open signalTunnelEvent
	if wsjsonRead(rig.ctx, rig.device, &open) != nil || open.Kind != "open" {
		t.Fatal("no open")
	}
	var clientReady signalClientMessage
	if wsjsonRead(rig.ctx, browser, &clientReady) != nil {
		t.Fatal("no ready")
	}
	challenge := signalTunnelEvent{Type: "webrtc_signal", ID: open.ID, Kind: "authorization_challenge", Payload: json.RawMessage(fmt.Sprintf(`{"nonce":%q,"authorization_revision":1}`, strings.Repeat("a", 64)))}
	if wsjsonWrite(rig.ctx, rig.device, challenge) != nil {
		t.Fatal("challenge")
	}
	var renewed signalTunnelEvent
	if wsjsonRead(rig.ctx, rig.device, &renewed) != nil || renewed.Kind != "authorization_renew" {
		t.Fatal("no renewal")
	}
	if wsjsonWrite(rig.ctx, rig.device, signalTunnelEvent{Type: "webrtc_signal", ID: open.ID, Kind: "close"}) != nil {
		t.Fatal("device close")
	}
	var relayClose signalTunnelEvent
	if err := wsjsonRead(rig.ctx, rig.device, &relayClose); err != nil || relayClose.Kind != "close" || relayClose.ID != open.ID {
		t.Fatalf("no relay close: %v %+v", err, relayClose)
	}
	_ = wsjsonWrite(rig.ctx, rig.device, signalTunnelEvent{Type: "webrtc_signal", ID: open.ID, Kind: "closed"})
	readCtx, stop := context.WithTimeout(rig.ctx, 1500*time.Millisecond)
	defer stop()
	if _, _, err := rig.device.Read(readCtx); err != nil && readCtx.Err() == nil {
		t.Fatalf("device transport dropped after a device-initiated guest close: %v", err)
	}
}

// S2-D3 for guests: a revocation before the open reaches the device must
// never drop the device transport (a guest's unconfirmed teardown does).
func TestGuestRevokedBeforeOpenKeepsDeviceTransport(t *testing.T) {
	rig := newGuestSignalRig(t)
	rig.dc.mu.Lock()
	browser := rig.dial(t)
	waitFor(t, "registration", func() bool {
		rig.f.s.guestConnectionsMu.Lock()
		defer rig.f.s.guestConnectionsMu.Unlock()
		return len(rig.f.s.guestConnections[rig.grantID]) == 1
	})
	cancelled := make(chan struct{})
	rig.f.s.guestConnectionsMu.Lock()
	for _, connection := range rig.f.s.guestConnections[rig.grantID] {
		cancel := connection.cancel
		connection.cancel = func() { cancel(); close(cancelled) }
	}
	rig.f.s.guestConnectionsMu.Unlock()
	revoked := make(chan string, 1)
	go func() {
		w := rig.f.request(t, "POST", "/api/admin/guest-grants/"+rig.grantID+"/revoke", map[string]any{}, rig.f.admin)
		revoked <- fmt.Sprintf("%d %s", w.Code, w.Body.String())
	}()
	<-cancelled
	rig.dc.mu.Unlock()
	select {
	case result := <-revoked:
		if !strings.HasPrefix(result, "200") || !strings.Contains(result, `"disconnect_confirmed":true`) {
			t.Fatalf("revoke: %s", result)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("revocation did not return")
	}
	_, _, err := browser.Read(rig.ctx)
	if err == nil {
		t.Fatal("guest socket stayed open")
	}
	readCtx, stop := context.WithTimeout(rig.ctx, 500*time.Millisecond)
	defer stop()
	if _, raw, err := rig.device.Read(readCtx); err == nil {
		t.Fatalf("device got a message for a session it never opened: %s", raw)
	} else if readCtx.Err() == nil {
		t.Fatalf("device transport dropped: %v", err)
	}
}
