package relay

import (
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"nhooyr.io/websocket"
)

func TestControllerGrantRenewalAndLivePermissionChange(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	ts.relay.cfg.EnableWebRTC = true
	ts.relay.cfg.WriteTimeout = time.Second
	ts.relay.cfg.ReadLimitBytes = 1 << 20
	admin := ts.login(t)
	pairing := createPairingFixture(t, ts, admin, []string{"screen.view", "device.control"})
	key := newControllerKey(t)
	claim := claimPairing(t, ts, pairing.PairingID, signedClaimBody(t, pairing, key, "Phone", "ios"), 201)
	if _, err := ts.db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev','Test','approved',1,1)`); err != nil {
		t.Fatal(err)
	}
	dc := newSignalDeviceConn()
	dc.id = "dev"
	dc.features = []string{"controller.scoped_sessions", "controller.authorization_lease_v1"}
	ready := make(chan struct{})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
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
	defer deviceServer.Close()
	device, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(deviceServer.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer device.CloseNow()
	<-ready
	ts.relay.registerDevice(dc)
	req := signedControllerRequest(t, ts, key, claim.Tokens.AccessToken, "GET", "/api/controller/devices/dev/signal", nil, time.Now(), randomControllerNonce(t))
	controller, resp, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(req.URL.String(), "http"), &websocket.DialOptions{HTTPHeader: req.Header})
	if err != nil {
		t.Fatalf("signal dial: %v (%v)", err, resp)
	}
	defer controller.CloseNow()
	readDevice := func(want string) signalTunnelEvent {
		t.Helper()
		var event signalTunnelEvent
		if err := wsjsonRead(ctx, device, &event); err != nil {
			t.Fatal(err)
		}
		if event.Kind != want {
			t.Fatalf("got %s want %s", event.Kind, want)
		}
		return event
	}
	open := readDevice("open")
	var payload signalOpenPayload
	if json.Unmarshal(open.Payload, &payload) != nil || payload.AuthorizationRevision != 1 {
		t.Fatal("missing grant revision")
	}
	var clientReady signalClientMessage
	if err := wsjsonRead(ctx, controller, &clientReady); err != nil {
		t.Fatal(err)
	}
	challenge := signalTunnelEvent{Type: "webrtc_signal", ID: open.ID, Kind: "authorization_challenge", Payload: json.RawMessage(`{"nonce":"` + strings.Repeat("a", 64) + `","authorization_revision":1}`)}
	if err := wsjsonWrite(ctx, device, challenge); err != nil {
		t.Fatal(err)
	}
	renewed := readDevice("authorization_renew")
	if string(renewed.Payload) != string(challenge.Payload) {
		t.Fatal("challenge not bound to reply")
	}
	response := controllerRequest(t, ts, admin.cookie, "POST", "/api/admin/controllers/"+claim.Controller.ID+"/permissions", strings.NewReader(`{"scopes":["screen.view"],"expected_revision":1}`))
	response.Body.Close()
	if response.StatusCode != 200 {
		t.Fatalf("save: %d", response.StatusCode)
	}
	// Read the policy close concurrently so the WebSocket close handshake can
	// finish before the relay sends the device teardown.
	closed := make(chan error, 1)
	go func() { _, _, err := controller.Read(ctx); closed <- err }()
	readDevice("close")
	if err := <-closed; websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("not an authorization close: %v", err)
	}
	if ts.relay.controllerGrantCurrent(ctx, claim.Controller.ID, 1) {
		t.Fatal("old grant renewed")
	}
}

// controllerSignalRig is a paired controller with live signaling sessions to a
// fake device that answers the relay's `close` like a real one when asked to.
type controllerSignalRig struct {
	ts          adminSessionTestServer
	admin       testSession
	claim       claimFixture
	key         *ecdsa.PrivateKey
	ctx         context.Context
	device      *websocket.Conn
	deviceOpen  chan signalTunnelEvent
	closes      chan string
	acknowledge func(id string) bool
}

func newControllerSignalRig(t *testing.T, scopes, features []string, acknowledge func(string) bool) *controllerSignalRig {
	t.Helper()
	ts := newAdminSessionTestServer(t)
	ts.relay.cfg.EnableWebRTC = true
	ts.relay.cfg.WriteTimeout = time.Second
	ts.relay.cfg.ReadLimitBytes = 1 << 20
	rig := &controllerSignalRig{ts: ts, admin: ts.login(t), deviceOpen: make(chan signalTunnelEvent, 8), closes: make(chan string, 8), acknowledge: acknowledge}
	pairing := createPairingFixture(t, ts, rig.admin, scopes)
	rig.key = newControllerKey(t)
	rig.claim = claimPairing(t, ts, pairing.PairingID, signedClaimBody(t, pairing, rig.key, "Phone", "ios"), 201)
	if _, err := ts.db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES('dev','Test','approved',1,1)`); err != nil {
		t.Fatal(err)
	}
	dc := newSignalDeviceConn()
	dc.id = "dev"
	dc.features = features
	ready := make(chan struct{})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	rig.ctx = ctx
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
	rig.device = device
	ts.relay.registerDevice(dc)
	// The fake device: opens are reported, challenges renewed by the test,
	// and `close` answered with `closed` (teardown done) when acknowledge says so.
	go func() {
		for {
			var event signalTunnelEvent
			if wsjsonRead(ctx, device, &event) != nil {
				return
			}
			switch event.Kind {
			case "open":
				rig.deviceOpen <- event
			case "close":
				rig.closes <- event.ID
				if rig.acknowledge(event.ID) {
					_ = wsjsonWrite(ctx, device, signalTunnelEvent{Type: "webrtc_signal", ID: event.ID, Kind: "closed"})
				}
			}
		}
	}()
	return rig
}

// dial opens a native signaling session and returns its socket and the
// device-side open envelope.
func (rig *controllerSignalRig) dial(t *testing.T, media string) (*websocket.Conn, signalTunnelEvent) {
	t.Helper()
	path := "/api/controller/devices/dev/signal"
	if media != "" {
		path += "?media=" + media
	}
	req := signedControllerRequest(t, rig.ts, rig.key, rig.claim.Tokens.AccessToken, "GET", path, nil, time.Now(), randomControllerNonce(t))
	controller, resp, err := websocket.Dial(rig.ctx, "ws"+strings.TrimPrefix(req.URL.String(), "http"), &websocket.DialOptions{HTTPHeader: req.Header})
	if err != nil {
		t.Fatalf("signal dial: %v (%v)", err, resp)
	}
	t.Cleanup(func() { controller.CloseNow() })
	var open signalTunnelEvent
	select {
	case open = <-rig.deviceOpen:
	case <-rig.ctx.Done():
		t.Fatal("no open")
	}
	var clientReady signalClientMessage
	if err := wsjsonRead(rig.ctx, controller, &clientReady); err != nil || clientReady.Kind != "ready" {
		t.Fatalf("no ready: %v", err)
	}
	return controller, open
}

func openPayload(t *testing.T, open signalTunnelEvent) map[string]any {
	t.Helper()
	var payload map[string]any
	if err := json.Unmarshal(open.Payload, &payload); err != nil {
		t.Fatal(err)
	}
	return payload
}

// awaitPolicyClose reads until the controller socket closes and checks it was
// closed for an authorization change, which stops the app's automatic retry.
func awaitPolicyClose(t *testing.T, ctx context.Context, controller *websocket.Conn) <-chan error {
	t.Helper()
	result := make(chan error, 1)
	go func() {
		for {
			if _, _, err := controller.Read(ctx); err != nil {
				result <- err
				return
			}
		}
	}()
	return result
}

func TestControllerOpenCarriesIdentityOnlyToIdentityDevices(t *testing.T) {
	features := []string{"controller.scoped_sessions", "controller.authorization_lease_v1", controllerIdentityFeature}
	rig := newControllerSignalRig(t, []string{"screen.view", "camera"}, features, func(string) bool { return true })
	_, screen := rig.dial(t, "")
	_, camera := rig.dial(t, "camera")
	for _, open := range []signalTunnelEvent{screen, camera} {
		payload := openPayload(t, open)
		if payload["controller_id"] != rig.claim.Controller.ID {
			t.Fatalf("open lacks the controller identity: %s", open.Payload)
		}
		// The identity is the relay id: never a token, a key or a name.
		for _, secret := range []string{rig.claim.Tokens.AccessToken, rig.claim.Tokens.RefreshToken, "Phone"} {
			if strings.Contains(string(open.Payload), secret) {
				t.Fatalf("open leaks %q", secret)
			}
		}
	}
	if !slices.Contains(rig.ts.relay.features(), controllerIdentityFeature) {
		t.Fatal("relay does not advertise the identity feature")
	}

	older := newControllerSignalRig(t, []string{"screen.view"}, features[:2], func(string) bool { return true })
	_, open := older.dial(t, "")
	if _, present := openPayload(t, open)["controller_id"]; present {
		t.Fatalf("identity sent to a device without the feature: %s", open.Payload)
	}
}

func TestControllerRevocationReportsDeviceConfirmation(t *testing.T) {
	features := []string{"controller.scoped_sessions", "controller.authorization_lease_v1", controllerIdentityFeature}
	for _, test := range []struct {
		name        string
		acknowledge bool
		stalled     bool
		path        func(id string) (string, string)
	}{
		{name: "revoke, device confirms", acknowledge: true, path: func(id string) (string, string) {
			return "/api/admin/controllers/" + id + "/revoke", `{}`
		}},
		{name: "revoke, device silent", path: func(id string) (string, string) {
			return "/api/admin/controllers/" + id + "/revoke", `{}`
		}},
		{name: "permission change, device confirms", acknowledge: true, path: func(id string) (string, string) {
			return "/api/admin/controllers/" + id + "/permissions", `{"scopes":["screen.view"],"expected_revision":1}`
		}},
		// A controller that does not answer the close handshake (up to ten
		// seconds) neither delays the device teardown nor its confirmation.
		{name: "revoke, controller stalls its close handshake", acknowledge: true, stalled: true, path: func(id string) (string, string) {
			return "/api/admin/controllers/" + id + "/revoke", `{}`
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			rig := newControllerSignalRig(t, []string{"screen.view", "camera"}, features, func(string) bool { return test.acknowledge })
			screen, _ := rig.dial(t, "")
			camera, _ := rig.dial(t, "camera")
			var screenClosed, cameraClosed <-chan error
			if !test.stalled {
				screenClosed = awaitPolicyClose(t, rig.ctx, screen)
				cameraClosed = awaitPolicyClose(t, rig.ctx, camera)
			}
			path, body := test.path(rig.claim.Controller.ID)
			started := time.Now()
			response := controllerRequest(t, rig.ts, rig.admin.cookie, "POST", path, strings.NewReader(body))
			var result map[string]any
			if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			if response.StatusCode != 200 || result["disconnect_confirmed"] != test.acknowledge {
				t.Fatalf("got %d %v", response.StatusCode, result)
			}
			// Bounded: the relay never waits on a silent device past its window
			// (one second here), nor on a controller's close handshake.
			if elapsed := time.Since(started); elapsed > 2500*time.Millisecond {
				t.Fatalf("revocation waited %v", elapsed)
			}
			if test.stalled {
				screenClosed = awaitPolicyClose(t, rig.ctx, screen)
				cameraClosed = awaitPolicyClose(t, rig.ctx, camera)
			}
			closed := map[string]bool{}
			for len(closed) < 2 {
				select {
				case id := <-rig.closes:
					closed[id] = true
				case <-rig.ctx.Done():
					t.Fatal("device not told to close both sessions")
				}
			}
			for _, result := range []<-chan error{screenClosed, cameraClosed} {
				if err := <-result; websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
					t.Fatalf("not an authorization close: %v", err)
				}
			}
		})
	}
}

func TestControllerChangeWithoutSessionsIsConfirmed(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	pairing := createPairingFixture(t, ts, admin, []string{"screen.view"})
	claim := claimPairing(t, ts, pairing.PairingID, signedClaimBody(t, pairing, newControllerKey(t), "Phone", "ios"), 201)
	for _, request := range []struct{ path, body string }{
		{"/api/admin/controllers/" + claim.Controller.ID + "/permissions", `{"scopes":["screen.view"],"expected_revision":1}`},
		{"/api/admin/controllers/" + claim.Controller.ID + "/revoke", `{}`},
	} {
		response := controllerRequest(t, ts, admin.cookie, "POST", request.path, strings.NewReader(request.body))
		body, _ := io.ReadAll(response.Body)
		response.Body.Close()
		if response.StatusCode != 200 || !strings.Contains(string(body), `"disconnect_confirmed":true`) {
			t.Fatalf("%s: %d %s", request.path, response.StatusCode, body)
		}
	}
}
