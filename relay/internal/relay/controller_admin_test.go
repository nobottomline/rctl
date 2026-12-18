package relay

import (
	"context"
	"crypto/ecdsa"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"nhooyr.io/websocket"
)

type adminController struct {
	id      string
	key     *ecdsa.PrivateKey
	token   string
	refresh string
}

func pairAdminController(t *testing.T, ts adminSessionTestServer, admin testSession, name string, scopes ...string) adminController {
	t.Helper()
	pairing := createPairingFixture(t, ts, admin, scopes)
	key := newControllerKey(t)
	claim := claimPairing(t, ts, pairing.PairingID, signedClaimBody(t, pairing, key, name, "ios"), http.StatusCreated)
	return adminController{id: claim.Controller.ID, key: key, token: claim.Tokens.AccessToken, refresh: claim.Tokens.RefreshToken}
}

// request returns a freshly signed request; callers may add headers before
// sending it, because headers other than the proof are not signed.
func (c adminController) request(t *testing.T, ts adminSessionTestServer, method, path string, body []byte) *http.Request {
	t.Helper()
	req := signedControllerRequest(t, ts, c.key, c.token, method, path, body, time.Now(), randomControllerNonce(t))
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	return req
}

func (c adminController) do(t *testing.T, ts adminSessionTestServer, method, path string, body []byte) *http.Response {
	t.Helper()
	return send(t, ts, c.request(t, ts, method, path, body))
}

func send(t *testing.T, ts adminSessionTestServer, req *http.Request) *http.Response {
	t.Helper()
	resp, err := ts.client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	return resp
}

// result reads a response's status and error code and closes it.
func result(t *testing.T, resp *http.Response) (int, string) {
	t.Helper()
	defer resp.Body.Close()
	var body struct {
		Error string `json:"error"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&body)
	return resp.StatusCode, body.Error
}

func expect(t *testing.T, resp *http.Response, status int, code string) {
	t.Helper()
	gotStatus, gotCode := result(t, resp)
	if gotStatus != status || gotCode != code {
		t.Fatalf("got %d %q, want %d %q", gotStatus, gotCode, status, code)
	}
}

func decodeBody(t *testing.T, resp *http.Response, status int, dst any) {
	t.Helper()
	defer resp.Body.Close()
	if resp.StatusCode != status {
		t.Fatalf("status=%d want %d", resp.StatusCode, status)
	}
	if err := json.NewDecoder(resp.Body).Decode(dst); err != nil {
		t.Fatal(err)
	}
}

func adminPath(suffix string) string {
	return "/api/controller/admin/" + suffix
}

func TestControllerAdminRoutesRequireRelayAdminProof(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope, "screen.view")
	viewer := pairAdminController(t, ts, admin, "Viewer phone", "screen.view", "device.control")
	revoked := pairAdminController(t, ts, admin, "Lost phone", relayAdminScope)
	ts.post(t, admin.cookie, "/api/admin/controllers/"+revoked.id+"/revoke", http.StatusOK).Body.Close()
	impostorKey := newControllerKey(t)

	routes := ts.relay.adminRoutes()
	if len(routes) < 40 {
		t.Fatalf("route table unexpectedly small: %d", len(routes))
	}
	for _, route := range routes {
		path := adminPath(strings.ReplaceAll(route.suffix, "{id}", "missing"))
		var body []byte
		if route.method == http.MethodPost {
			body = []byte(`{}`)
		}
		t.Run(route.method+" "+route.suffix, func(t *testing.T) {
			plain, _ := http.NewRequest(route.method, ts.URL+path, strings.NewReader(string(body)))
			resp := send(t, ts, plain)
			if resp.Header.Get("Cache-Control") != "no-store" {
				t.Fatalf("missing no-store on rejection: %q", resp.Header.Get("Cache-Control"))
			}
			expect(t, resp, http.StatusUnauthorized, "controller_unauthorized")

			forged := signedControllerRequest(t, ts, impostorKey, owner.token, route.method, path, body, time.Now(), randomControllerNonce(t))
			expect(t, send(t, ts, forged), http.StatusUnauthorized, "controller_unauthorized")

			expect(t, viewer.do(t, ts, route.method, path, body), http.StatusForbidden, "insufficient_scope")
			expect(t, revoked.do(t, ts, route.method, path, body), http.StatusUnauthorized, "controller_unauthorized")

			accepted := owner.request(t, ts, route.method, path, body)
			replay := accepted.Clone(context.Background())
			replay.Body, _ = accepted.GetBody()
			resp = send(t, ts, accepted)
			if resp.Header.Get("Cache-Control") == "" || !strings.HasPrefix(resp.Header.Get("Cache-Control"), "no-store") {
				t.Fatalf("missing no-store: %q", resp.Header.Get("Cache-Control"))
			}
			status, code := result(t, resp)
			switch code {
			case "controller_unauthorized", "insufficient_scope", "origin_rejected", "ambiguous_credentials", "rate_limited", "json_required":
				t.Fatalf("relay.admin controller rejected by middleware: %d %s", status, code)
			}
			expect(t, send(t, ts, replay), http.StatusUnauthorized, "controller_unauthorized")
		})
	}
}

func TestControllerAdminRejectsBrowserCredentialsAndOrigins(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)

	// A cookie is never a fallback credential, and the check runs before the
	// proof so the nonce stays unspent.
	withCookie := owner.request(t, ts, http.MethodGet, adminPath("status"), nil)
	retry := withCookie.Clone(context.Background())
	withCookie.AddCookie(admin.cookie)
	expect(t, send(t, ts, withCookie), http.StatusBadRequest, "ambiguous_credentials")
	resp := send(t, ts, retry)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("unspent nonce was rejected: %d", resp.StatusCode)
	}
	resp.Body.Close()

	for _, header := range []struct{ name, value string }{
		{"Origin", "https://untrusted.invalid"},
		{"Sec-Fetch-Site", "cross-site"},
		{"Sec-Fetch-Site", "same-site"},
	} {
		req := owner.request(t, ts, http.MethodGet, adminPath("status"), nil)
		req.Header.Set(header.name, header.value)
		expect(t, send(t, ts, req), http.StatusForbidden, "origin_rejected")
	}
	req := owner.request(t, ts, http.MethodGet, adminPath("status"), nil)
	req.Header.Set("Origin", ts.URL)
	if status, _ := result(t, send(t, ts, req)); status != http.StatusOK {
		t.Fatalf("matching origin rejected: %d", status)
	}

	// Browser routes still accept only the admin cookie.
	for _, path := range []string{"/api/admin/status", "/api/admin/controllers", "/api/admin/audit"} {
		expect(t, owner.do(t, ts, http.MethodGet, path, nil), http.StatusUnauthorized, "unauthorized")
	}
	expect(t, owner.do(t, ts, http.MethodPost, "/api/admin/enrollments", []byte(`{}`)), http.StatusUnauthorized, "unauthorized")
	// No generic device tunnel exists for a controller, even a relay administrator.
	for _, path := range []string{"/proxy/devices/dev1/v1/deviceinfo", "/stream/devices/dev1/v1/file", "/term/devices/dev1", "/signal/devices/dev1", "/client/devices/dev1", "/control/devices/dev1"} {
		expect(t, owner.do(t, ts, http.MethodGet, path, nil), http.StatusUnauthorized, "unauthorized")
	}
	expect(t, owner.do(t, ts, http.MethodPost, "/proxy/devices/dev1/v1/confirmation", []byte(`{"action":"respring","target":"SpringBoard"}`)), http.StatusUnauthorized, "unauthorized")
	// A refresh token authorizes only token refresh.
	withRefresh := signedControllerRequest(t, ts, owner.key, owner.refresh, http.MethodGet, adminPath("status"), nil, time.Now(), randomControllerNonce(t))
	expect(t, send(t, ts, withRefresh), http.StatusUnauthorized, "controller_unauthorized")
	// Browser-only operations have no controller route.
	for _, suffix := range []string{"login", "logout", "sessions/revoke-others"} {
		if status, _ := result(t, owner.do(t, ts, http.MethodPost, adminPath(suffix), []byte(`{}`))); status != http.StatusMethodNotAllowed && status != http.StatusNotFound {
			t.Fatalf("%s reachable by a controller: %d", suffix, status)
		}
	}
}

func TestControllerAdminGuestGrantRoutesRequireJSON(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
	for _, suffix := range []string{"guest-grants", "guest-grants/g1/permissions", "guest-grants/g1/revoke", "guest-grants/revoke-all", "guest-grants/g1/delete"} {
		req := owner.request(t, ts, http.MethodPost, adminPath(suffix), []byte(`{}`))
		req.Header.Set("Content-Type", "text/plain")
		resp := send(t, ts, req)
		if resp.Header.Get("Cache-Control") != "no-store" {
			t.Fatalf("%s cache control=%q", suffix, resp.Header.Get("Cache-Control"))
		}
		expect(t, resp, http.StatusUnsupportedMediaType, "json_required")
	}
	resp := owner.do(t, ts, http.MethodGet, adminPath("guest-grants"), nil)
	var listed struct {
		Grants []any `json:"grants"`
	}
	decodeBody(t, resp, http.StatusOK, &listed)
}

func TestRelayAdminGrantRules(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope, "screen.view")
	plain := pairAdminController(t, ts, admin, "Family tablet", "screen.view")
	deputy := pairAdminController(t, ts, admin, "Spare phone", relayAdminScope, "screen.view")

	permissions := func(id string) string { return "/api/admin/controllers/" + id + "/permissions" }
	controllerPermissions := func(id string) string { return adminPath("controllers/" + id + "/permissions") }
	edit := func(scopes string, revision int) []byte {
		return []byte(fmt.Sprintf(`{"scopes":%s,"expected_revision":%d}`, scopes, revision))
	}
	browserEdit := func(id string, body []byte, want int) {
		t.Helper()
		resp := controllerRequest(t, ts, admin.cookie, http.MethodPost, permissions(id), strings.NewReader(string(body)))
		if status, code := result(t, resp); status != want {
			t.Fatalf("browser edit got %d %s want %d", status, code, want)
		}
	}

	// The browser grants and removes relay.admin.
	browserEdit(plain.id, edit(`["screen.view","relay.admin"]`, 1), http.StatusOK)
	browserEdit(plain.id, edit(`["screen.view"]`, 2), http.StatusOK)

	// A controller may pair device scopes but never relay.admin.
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("controller-pairings"),
		[]byte(`{"name":"New","scopes":["screen.view","relay.admin"],"ttl_seconds":300}`)), http.StatusForbidden, "relay_admin_requires_browser")
	resp := owner.do(t, ts, http.MethodPost, adminPath("controller-pairings"), []byte(`{"name":"New","scopes":["screen.view","camera"],"ttl_seconds":300}`))
	var created struct {
		Pairing pairingFixture `json:"pairing"`
	}
	decodeBody(t, resp, http.StatusCreated, &created)
	if created.Pairing.Secret == "" || resp.Header.Get("Cache-Control") != "no-store" {
		t.Fatal("controller pairing response incomplete or cacheable")
	}

	// Adding or removing relay.admin on any controller, itself included, is browser-only.
	expect(t, owner.do(t, ts, http.MethodPost, controllerPermissions(plain.id), edit(`["screen.view","relay.admin"]`, 3)), http.StatusForbidden, "relay_admin_requires_browser")
	expect(t, owner.do(t, ts, http.MethodPost, controllerPermissions(owner.id), edit(`["screen.view"]`, 1)), http.StatusForbidden, "relay_admin_requires_browser")
	expect(t, owner.do(t, ts, http.MethodPost, controllerPermissions(deputy.id), edit(`["screen.view"]`, 1)), http.StatusForbidden, "relay_admin_requires_browser")

	// Device-scope edits that keep membership are allowed on any controller.
	for _, target := range []struct {
		id, scopes string
		revision   int
	}{
		{plain.id, `["screen.view","device.control"]`, 3},
		{deputy.id, `["relay.admin","camera","screen.view"]`, 1},
		{owner.id, `["relay.admin","screen.view","device.control"]`, 1},
	} {
		resp := owner.do(t, ts, http.MethodPost, controllerPermissions(target.id), edit(target.scopes, target.revision))
		var updated struct {
			Changed  bool  `json:"changed"`
			Revision int64 `json:"authorization_revision"`
		}
		decodeBody(t, resp, http.StatusOK, &updated)
		if !updated.Changed || updated.Revision != int64(target.revision+1) {
			t.Fatalf("device-scope edit not applied: %+v", updated)
		}
	}
	var scopes string
	if err := ts.db.QueryRow(`SELECT scopes_json FROM controllers WHERE id=?`, deputy.id).Scan(&scopes); err != nil || !strings.Contains(scopes, relayAdminScope) {
		t.Fatalf("relay.admin membership lost: %s %v", scopes, err)
	}

	// The revision check runs first: a stale editor is told to reload, not
	// accused of changing a membership it never saw.
	expect(t, owner.do(t, ts, http.MethodPost, controllerPermissions(plain.id), edit(`["screen.view","relay.admin"]`, 3)), http.StatusConflict, "controller_permissions_changed")
	ts.post(t, admin.cookie, "/api/admin/controllers/"+plain.id+"/revoke", http.StatusOK).Body.Close()
	expect(t, owner.do(t, ts, http.MethodPost, controllerPermissions(plain.id), edit(`["screen.view"]`, 4)), http.StatusConflict, "controller_revoked")

	// Removing relay.admin from the browser ends administration on the next request.
	browserEdit(deputy.id, edit(`["camera","screen.view"]`, 2), http.StatusOK)
	expect(t, deputy.do(t, ts, http.MethodGet, adminPath("status"), nil), http.StatusForbidden, "insufficient_scope")
}

// A stored list this build cannot normalize (for example after rolling back
// from a relay that knew more scopes) still counts as relay.admin membership.
func TestRelayAdminMembershipSurvivesUnknownStoredScope(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
	deputy := pairAdminController(t, ts, admin, "Spare phone", relayAdminScope, "screen.view")
	if _, err := ts.db.Exec(`UPDATE controllers SET scopes_json=? WHERE id=?`, `["relay.admin","relay.future","screen.view"]`, deputy.id); err != nil {
		t.Fatal(err)
	}
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("controllers/"+deputy.id+"/permissions"),
		[]byte(`{"scopes":["screen.view"],"expected_revision":1}`)), http.StatusForbidden, "relay_admin_requires_browser")

	if _, err := ts.db.Exec(`UPDATE controllers SET scopes_json='not json' WHERE id=?`, deputy.id); err != nil {
		t.Fatal(err)
	}
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("controllers/"+deputy.id+"/permissions"),
		[]byte(`{"scopes":["screen.view"],"expected_revision":1}`)), http.StatusInternalServerError, "controller_scopes_unreadable")
	// The browser can still repair the record by saving a new grant.
	resp := controllerRequest(t, ts, admin.cookie, http.MethodPost, "/api/admin/controllers/"+deputy.id+"/permissions",
		strings.NewReader(`{"scopes":["screen.view"],"expected_revision":1}`))
	var repaired struct {
		Changed  bool  `json:"changed"`
		Revision int64 `json:"authorization_revision"`
	}
	decodeBody(t, resp, http.StatusOK, &repaired)
	if !repaired.Changed || repaired.Revision != 2 {
		t.Fatalf("browser repair not applied: %+v", repaired)
	}
	var stored string
	if err := ts.db.QueryRow(`SELECT scopes_json FROM controllers WHERE id=?`, deputy.id).Scan(&stored); err != nil || stored != `["screen.view"]` {
		t.Fatalf("stored scopes after repair = %q, %v", stored, err)
	}
}

func TestControllerAdminAuditAttribution(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
	target := pairAdminController(t, ts, admin, "Kitchen tablet", "screen.view")

	resp := owner.do(t, ts, http.MethodPost, adminPath("controllers/"+target.id+"/rename"), []byte(`{"name":"Hall tablet"}`))
	resp.Body.Close()
	ts.post(t, admin.cookie, "/api/admin/enrollments", http.StatusCreated).Body.Close()

	row := func(event string) (kind, id, label, session string) {
		t.Helper()
		var sessionID, actorLabel *string
		if err := ts.db.QueryRow(`SELECT actor_kind, actor_id, actor_label, session_id FROM audit_log WHERE event=? ORDER BY id DESC LIMIT 1`, event).
			Scan(&kind, &id, &actorLabel, &sessionID); err != nil {
			t.Fatalf("%s: %v", event, err)
		}
		if actorLabel != nil {
			label = *actorLabel
		}
		if sessionID != nil {
			session = *sessionID
		}
		return
	}
	if kind, id, label, session := row("controller_renamed"); kind != "controller" || id != owner.id || label != "Owner phone" || session != "" {
		t.Fatalf("controller action attributed to %s %s %q session=%q", kind, id, label, session)
	}
	if kind, id, _, session := row("admin_enrollment_created"); kind != "admin" || id != admin.id || session != admin.id {
		t.Fatalf("browser action attributed to %s %s session=%q", kind, id, session)
	}

	// An unverified cookie names no actor: here a pairing claim, which has no
	// route authentication, carries a forged session cookie.
	pairing := createPairingFixture(t, ts, admin, []string{"screen.view"})
	claim, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/controller/pairings/"+pairing.PairingID+"/claim",
		strings.NewReader(string(signedClaimBody(t, pairing, newControllerKey(t), "Claimed phone", "ios"))))
	claim.Header.Set("Content-Type", "application/json")
	claim.AddCookie(&http.Cookie{Name: "rctl_session", Value: admin.id + ".forged"})
	if status, _ := result(t, send(t, ts, claim)); status != http.StatusCreated {
		t.Fatalf("claim status=%d", status)
	}
	if kind, _, label, session := row("controller_paired"); kind != "controller" || label != "Claimed phone" || session != "" {
		t.Fatalf("forged cookie became the actor: %s %q session=%q", kind, label, session)
	}

	// The handler-level guarantee holds even if a controller request reached
	// audit with a cookie attached.
	r := httptest.NewRequest(http.MethodPost, "/api/controller/admin/devices/d1/respring", nil)
	r.AddCookie(&http.Cookie{Name: "rctl_session", Value: admin.id + ".forged"})
	r = r.WithContext(context.WithValue(r.Context(), controllerContextKey{}, controllerPrincipal{ControllerID: owner.id, Name: "Owner phone"}))
	ts.relay.audit(r, "attribution_probe", "session_id", admin.id)
	if kind, id, _, session := row("attribution_probe"); kind != "controller" || id != owner.id || session != "" {
		t.Fatalf("probe attributed to %s %s session=%q", kind, id, session)
	}
}

func TestControllerAdminSessionsNeverTouchCookies(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	first := ts.login(t)
	second := ts.login(t)
	owner := pairAdminController(t, ts, first, "Owner phone", relayAdminScope)

	var list sessionListResponse
	decodeBody(t, owner.do(t, ts, http.MethodGet, adminPath("sessions"), nil), http.StatusOK, &list)
	if len(list.Sessions) != 2 {
		t.Fatalf("sessions=%d", len(list.Sessions))
	}
	for _, session := range list.Sessions {
		if session.Current {
			t.Fatal("a controller has no current browser session")
		}
	}

	ageBrowserSession(t, ts, first.id)
	ageBrowserSession(t, ts, second.id)
	resp := owner.do(t, ts, http.MethodPost, adminPath("sessions/"+second.id+"/revoke"), []byte(`{}`))
	if len(resp.Cookies()) != 0 {
		t.Fatal("controller revoke set a cookie")
	}
	var revoked struct {
		CurrentRevoked bool `json:"current_revoked"`
	}
	decodeBody(t, resp, http.StatusOK, &revoked)
	if revoked.CurrentRevoked {
		t.Fatal("controller revoke reported its own session")
	}
	ts.get(t, second.cookie, "/api/admin/status", http.StatusUnauthorized).Body.Close()
	ts.get(t, first.cookie, "/api/admin/status", http.StatusOK).Body.Close()

	resp = owner.do(t, ts, http.MethodPost, adminPath("sessions/revoke-all"), []byte(`{}`))
	if len(resp.Cookies()) != 0 {
		t.Fatal("controller revoke-all set a cookie")
	}
	var all struct {
		Revoked        int64 `json:"revoked"`
		CurrentRevoked bool  `json:"current_revoked"`
	}
	decodeBody(t, resp, http.StatusOK, &all)
	if all.Revoked != 1 || all.CurrentRevoked {
		t.Fatalf("revoke-all=%+v", all)
	}
	ts.get(t, first.cookie, "/api/admin/status", http.StatusUnauthorized).Body.Close()
	// Revoking every browser session leaves the controller and the admin secret.
	if status, _ := result(t, owner.do(t, ts, http.MethodGet, adminPath("status"), nil)); status != http.StatusOK {
		t.Fatalf("controller lost access with browser sessions: %d", status)
	}
	ts.login(t)
}

func ageBrowserSession(t *testing.T, ts adminSessionTestServer, id string) {
	t.Helper()
	old := time.Now().Add(-recentBrowserSessionWindow - time.Minute).Unix()
	if _, err := ts.db.Exec(`UPDATE sessions SET created_at=? WHERE id=?`, old, id); err != nil {
		t.Fatal(err)
	}
}

// A stolen relay.admin phone must not be able to evict a fresh password
// sign-in before that browser revokes the phone.
func TestControllerAdminCannotEvictFreshBrowserSessions(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	stale := ts.login(t)
	owner := pairAdminController(t, ts, stale, "Owner phone", relayAdminScope)
	ageBrowserSession(t, ts, stale.id)
	fresh := ts.login(t)

	expect(t, owner.do(t, ts, http.MethodPost, adminPath("sessions/"+fresh.id+"/revoke"), []byte(`{}`)), http.StatusConflict, "session_recently_authenticated")
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("sessions/sess_missing/revoke"), []byte(`{}`)), http.StatusNotFound, "session_not_found")

	var all struct {
		Revoked int64 `json:"revoked"`
	}
	decodeBody(t, owner.do(t, ts, http.MethodPost, adminPath("sessions/revoke-all"), []byte(`{}`)), http.StatusOK, &all)
	if all.Revoked != 1 {
		t.Fatalf("revoke-all revoked %d sessions, want only the stale one", all.Revoked)
	}
	ts.get(t, stale.cookie, "/api/admin/status", http.StatusUnauthorized).Body.Close()
	ts.get(t, fresh.cookie, "/api/admin/status", http.StatusOK).Body.Close()

	// The fresh browser keeps full authority, including over the phone.
	ts.post(t, fresh.cookie, "/api/admin/controllers/"+owner.id+"/revoke", http.StatusOK).Body.Close()
	expect(t, owner.do(t, ts, http.MethodGet, adminPath("status"), nil), http.StatusUnauthorized, "controller_unauthorized")
}

func TestControllerAdminHostUpdatesUseRouteAction(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	// t.TempDir embeds the test name, which overflows the unix socket path limit.
	dir, err := os.MkdirTemp("", "rctl-upd")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "u.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var paths []string
	updater := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		paths = append(paths, r.Method+" "+r.URL.Path)
		mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]string{"phase": "idle"})
	})}
	go func() { _ = updater.Serve(listener) }()
	t.Cleanup(func() { _ = updater.Shutdown(context.Background()); _ = listener.Close() })
	ts.relay.cfg.HostUpdateSocket = socket
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)

	for _, action := range []string{"check", "install", "policy"} {
		if status, _ := result(t, owner.do(t, ts, http.MethodPost, adminPath("updates/"+action), []byte(`{}`))); status != http.StatusOK {
			t.Fatalf("%s status=%d", action, status)
		}
	}
	if status, _ := result(t, owner.do(t, ts, http.MethodGet, adminPath("updates"), nil)); status != http.StatusOK {
		t.Fatalf("status read=%d", status)
	}
	req := owner.request(t, ts, http.MethodPost, adminPath("updates/install"), []byte(`{}`))
	req.Header.Set("Content-Type", "text/plain")
	expect(t, send(t, ts, req), http.StatusForbidden, "invalid_update_origin")
	if status, _ := result(t, owner.do(t, ts, http.MethodPost, adminPath("updates/shell"), []byte(`{}`))); status != http.StatusMethodNotAllowed {
		t.Fatalf("unknown action status=%d", status)
	}
	mu.Lock()
	got := strings.Join(paths, ",")
	mu.Unlock()
	if got != "POST /check,POST /install,POST /policy,GET /status" {
		t.Fatalf("forwarded=%s", got)
	}
	var kind, detail string
	if err := ts.db.QueryRow(`SELECT actor_kind, detail FROM audit_log WHERE event='admin_host_update_request' ORDER BY id DESC LIMIT 1`).Scan(&kind, &detail); err != nil || kind != "controller" || !strings.Contains(detail, "/policy") {
		t.Fatalf("update audit=%s %s %v", kind, detail, err)
	}
}

func TestAuditPagination(t *testing.T) {
	ts := newAdminSessionTestServer(t)
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
	if _, err := ts.db.Exec(`DELETE FROM audit_log`); err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 600; i++ {
		if _, err := ts.db.Exec(`INSERT INTO audit_log(id, ts, event, ip) VALUES(?, ?, ?, '')`, i, i, fmt.Sprintf("probe_%d", i)); err != nil {
			t.Fatal(err)
		}
	}
	type page struct {
		Audit []struct {
			ID int64 `json:"id"`
		} `json:"audit"`
	}
	ids := func(p page) (first, last int64, n int) {
		if len(p.Audit) == 0 {
			return 0, 0, 0
		}
		return p.Audit[0].ID, p.Audit[len(p.Audit)-1].ID, len(p.Audit)
	}
	var p page
	decodeBody(t, owner.do(t, ts, http.MethodGet, adminPath("audit"), nil), http.StatusOK, &p)
	if first, last, n := ids(p); first != 600 || last != 501 || n != 100 {
		t.Fatalf("default page=%d..%d (%d)", first, last, n)
	}
	decodeBody(t, owner.do(t, ts, http.MethodGet, adminPath("audit?limit=2&before_id=501"), nil), http.StatusOK, &p)
	if first, last, n := ids(p); first != 500 || last != 499 || n != 2 {
		t.Fatalf("before_id page=%d..%d (%d)", first, last, n)
	}
	decodeBody(t, owner.do(t, ts, http.MethodGet, adminPath("audit?limit=20000"), nil), http.StatusOK, &p)
	if _, _, n := ids(p); n != controllerAuditPageMax {
		t.Fatalf("controller limit not capped: %d", n)
	}
	decodeBody(t, owner.do(t, ts, http.MethodGet, adminPath("audit?before_id=3"), nil), http.StatusOK, &p)
	if first, last, n := ids(p); first != 2 || last != 1 || n != 2 {
		t.Fatalf("tail page=%d..%d (%d)", first, last, n)
	}
	for _, query := range []string{"before_id=0", "before_id=x", "before_id=-1"} {
		expect(t, owner.do(t, ts, http.MethodGet, adminPath("audit?"+query), nil), http.StatusBadRequest, "invalid_before_id")
	}

	// The browser keeps its historical limits and gains the same cursor.
	browserPage := func(query string) page {
		var p page
		decodeBody(t, ts.get(t, admin.cookie, "/api/admin/audit"+query, http.StatusOK), http.StatusOK, &p)
		return p
	}
	if _, _, n := ids(browserPage("?limit=600")); n != 600 {
		t.Fatalf("browser limit changed: %d", n)
	}
	if _, _, n := ids(browserPage("?limit=20001")); n != 100 {
		t.Fatalf("browser out-of-range limit changed: %d", n)
	}
	if first, _, n := ids(browserPage("?limit=5&before_id=10")); first != 9 || n != 5 {
		t.Fatalf("browser cursor=%d (%d)", first, n)
	}
}

func TestControllerAdminBudgetsAreIndependent(t *testing.T) {
	saved := controllerAdminReadBudget
	controllerAdminReadBudget = rateLimitConfig{Max: 5, Window: time.Minute}
	t.Cleanup(func() { controllerAdminReadBudget = saved })
	ts := newAdminSessionTestServer(t, func(cfg *config) {
		cfg.ControllerLimit = rateLimitConfig{Max: 3, Window: time.Minute}
		cfg.AdminLimit = rateLimitConfig{Max: 4, Window: time.Minute}
	})
	admin := ts.login(t)
	// Two browser pairings spend two browser writes; two claims spend two of
	// the three shared controller requests.
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
	deputy := pairAdminController(t, ts, admin, "Spare phone", relayAdminScope)

	for i := 0; i < 5; i++ {
		if status, code := result(t, owner.do(t, ts, http.MethodGet, adminPath("status"), nil)); status != http.StatusOK {
			t.Fatalf("read %d: %d %s", i, status, code)
		}
	}
	resp := owner.do(t, ts, http.MethodGet, adminPath("controllers"), nil)
	if resp.Header.Get("Retry-After") == "" {
		t.Fatal("429 without Retry-After")
	}
	expect(t, resp, http.StatusTooManyRequests, "rate_limited")
	if status, _ := result(t, deputy.do(t, ts, http.MethodGet, adminPath("status"), nil)); status != http.StatusOK {
		t.Fatalf("read budget shared between controllers: %d", status)
	}

	for i := 0; i < 4; i++ {
		if status, code := result(t, owner.do(t, ts, http.MethodPost, adminPath("enrollments"), []byte(`{}`))); status != http.StatusCreated {
			t.Fatalf("write %d: %d %s", i, status, code)
		}
	}
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("enrollments"), []byte(`{}`)), http.StatusTooManyRequests, "rate_limited")
	if status, _ := result(t, deputy.do(t, ts, http.MethodPost, adminPath("enrollments"), []byte(`{}`))); status != http.StatusCreated {
		t.Fatalf("write budget shared between controllers: %d", status)
	}
	ts.post(t, admin.cookie, "/api/admin/enrollments", http.StatusCreated).Body.Close()

	// None of that touched the shared controller bucket: its last request
	// still refreshes the token, and the bucket is real.
	refresh := signedControllerRequest(t, ts, owner.key, owner.refresh, http.MethodPost, "/api/controller/token/refresh", nil, time.Now(), randomControllerNonce(t))
	if status, code := result(t, send(t, ts, refresh)); status != http.StatusOK {
		t.Fatalf("administration starved token refresh: %d %s", status, code)
	}
	expect(t, owner.do(t, ts, http.MethodGet, "/api/controller/me", nil), http.StatusTooManyRequests, "rate_limited")
}

func TestControllerAdminPreAuthBucket(t *testing.T) {
	ts := newAdminSessionTestServer(t, func(cfg *config) {
		cfg.ControllerAdminLimit = rateLimitConfig{Max: 2, Window: time.Minute}
	})
	admin := ts.login(t)
	owner := pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
	for i := 0; i < 2; i++ {
		resp, err := ts.client.Get(ts.URL + adminPath("status"))
		if err != nil {
			t.Fatal(err)
		}
		expect(t, resp, http.StatusUnauthorized, "controller_unauthorized")
	}
	resp := owner.do(t, ts, http.MethodGet, adminPath("status"), nil)
	if resp.Header.Get("Cache-Control") != "no-store" || resp.Header.Get("Retry-After") == "" {
		t.Fatal("pre-auth 429 lacks no-store or Retry-After")
	}
	expect(t, resp, http.StatusTooManyRequests, "rate_limited")
	if status, _ := result(t, owner.do(t, ts, http.MethodGet, "/api/controller/me", nil)); status != http.StatusOK {
		t.Fatalf("pre-auth admin bucket shared with controller routes: %d", status)
	}
}

func TestControllerSignalScopesNeverForwardRelayAdmin(t *testing.T) {
	principal := controllerPrincipal{ControllerID: "ctl_1", Scopes: map[string]struct{}{
		relayAdminScope: {}, "screen.view": {}, "device.control": {},
	}}
	r := httptest.NewRequest(http.MethodGet, "/api/controller/devices/dev1/signal", nil)
	r = r.WithContext(context.WithValue(r.Context(), controllerContextKey{}, principal))
	scopes, _, ok := controllerSignalScopes(r, "screen")
	if !ok || strings.Join(scopes, ",") != "device.control,screen.view" {
		t.Fatalf("forwarded scopes=%v ok=%t", scopes, ok)
	}
	adminOnly := controllerPrincipal{ControllerID: "ctl_2", Scopes: map[string]struct{}{relayAdminScope: {}}}
	r = r.WithContext(context.WithValue(context.Background(), controllerContextKey{}, adminOnly))
	if _, _, ok := controllerSignalScopes(r, "screen"); ok {
		t.Fatal("relay.admin granted a media track")
	}
}

func TestCapabilitiesAdvertiseRelayAdministration(t *testing.T) {
	s := &server{}
	recorder := httptest.NewRecorder()
	s.handleCapabilities(recorder, httptest.NewRequest(http.MethodGet, "/v1/capabilities", nil))
	if !strings.Contains(recorder.Body.String(), `"controller.relay_admin_v1"`) {
		t.Fatalf("capability missing: %s", recorder.Body.String())
	}
}

type fakeDeviceRequest struct {
	Method string
	Path   string
	Body   map[string]any
}

type fakeAdminDevice struct {
	mu       sync.Mutex
	requests []fakeDeviceRequest
}

func (f *fakeAdminDevice) seen() []fakeDeviceRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]fakeDeviceRequest(nil), f.requests...)
}

// attachFakeAdminDevice connects a device over a real WebSocket pair. respond
// returns the HTTP status and body; 0 never answers and a negative status
// reports a device-side transport failure.
func attachFakeAdminDevice(t *testing.T, ts adminSessionTestServer, id, status string, features []string, respond func(fakeDeviceRequest) (int, string)) *fakeAdminDevice {
	t.Helper()
	now := time.Now().Unix()
	if _, err := ts.db.Exec(`INSERT INTO devices(id,name,status,created_at,updated_at) VALUES(?,?,?,?,?)`, id, "Test iPad", status, now, now); err != nil {
		t.Fatal(err)
	}
	dc := newSignalDeviceConn()
	dc.id = id
	dc.features = features
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	ready := make(chan struct{})
	relaySide := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		ws.SetReadLimit(8 << 20)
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
	t.Cleanup(relaySide.Close)
	device, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(relaySide.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	device.SetReadLimit(8 << 20)
	t.Cleanup(func() { _ = device.CloseNow() })
	<-ready
	ts.relay.registerDevice(dc)
	fake := &fakeAdminDevice{}
	go func() {
		for {
			var req httpTunnelRequest
			if err := wsjsonRead(ctx, device, &req); err != nil {
				return
			}
			body, _ := base64.StdEncoding.DecodeString(req.Body)
			seen := fakeDeviceRequest{Method: req.Method, Path: req.Path}
			_ = json.Unmarshal(body, &seen.Body)
			fake.mu.Lock()
			fake.requests = append(fake.requests, seen)
			fake.mu.Unlock()
			code, reply := respond(seen)
			response := httpTunnelResponse{Type: "http_response", ID: req.ID, Status: code, Body: base64.StdEncoding.EncodeToString([]byte(reply))}
			switch {
			case code == 0:
				continue
			case code == fakeReplyTooLarge:
				response = httpTunnelResponse{Type: "http_response", ID: req.ID, Status: http.StatusOK, Error: "device_response_too_large"}
			case code == fakeReplyBadEncoding:
				response = httpTunnelResponse{Type: "http_response", ID: req.ID, Status: http.StatusOK, Body: "!not-base64!"}
			case code < 0:
				response = httpTunnelResponse{Type: "http_response", ID: req.ID, Status: http.StatusBadGateway, Error: "local_request_failed"}
			}
			if err := wsjsonWrite(ctx, device, response); err != nil {
				return
			}
		}
	}()
	return fake
}

// Negative fake reply codes simulate connection-level outcomes instead of an
// HTTP status from the daemon.
const (
	fakeReplyTooLarge    = -2
	fakeReplyBadEncoding = -3
)

const testConfirmationToken = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

func confirmingDevice(mutation func(fakeDeviceRequest) (int, string)) func(fakeDeviceRequest) (int, string) {
	return func(req fakeDeviceRequest) (int, string) {
		if req.Path == "/v1/confirmation" {
			return http.StatusOK, `{"token":"` + testConfirmationToken + `","action":"x","target":"y","expires_in":30}`
		}
		return mutation(req)
	}
}

func newDeviceOpsServer(t *testing.T) (adminSessionTestServer, adminController) {
	t.Helper()
	ts := newAdminSessionTestServer(t, func(cfg *config) {
		cfg.WriteTimeout = 2 * time.Second
		cfg.TunnelTimeout = 2 * time.Second
	})
	admin := ts.login(t)
	return ts, pairAdminController(t, ts, admin, "Owner phone", relayAdminScope)
}

func TestTypedDeviceReadOperations(t *testing.T) {
	ts, owner := newDeviceOpsServer(t)
	replies := map[string]struct {
		status int
		body   string
	}{
		"/v1/deviceinfo":    {200, `{"model":"iPad7,5","name":"Test iPad"}`},
		"/v1/diagnostics":   {500, `{"error":"diagnostics failed"}`},
		"/v1/update_status": {409, `{"error":"update_busy"}`},
		"/v1/local_access":  {403, `{"error":"Not allowed here"}`},
	}
	device := attachFakeAdminDevice(t, ts, "dev1", "approved", nil, func(req fakeDeviceRequest) (int, string) {
		reply := replies[req.Path]
		return reply.status, reply.body
	})

	resp := owner.do(t, ts, http.MethodGet, adminPath("devices/dev1/info"), nil)
	var info map[string]string
	decodeBody(t, resp, http.StatusOK, &info)
	if info["model"] != "iPad7,5" || resp.Header.Get("Content-Type") != "application/json" {
		t.Fatalf("info=%v type=%s", info, resp.Header.Get("Content-Type"))
	}
	expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/dev1/diagnostics"), nil), http.StatusBadGateway, "device_failed")
	expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/dev1/update-status"), nil), http.StatusConflict, "update_busy")
	expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/dev1/local-access"), nil), http.StatusForbidden, "device_rejected_request")

	var paths []string
	for _, req := range device.seen() {
		paths = append(paths, req.Method+" "+req.Path)
	}
	if strings.Join(paths, ",") != "GET /v1/deviceinfo,GET /v1/diagnostics,GET /v1/update_status,GET /v1/local_access" {
		t.Fatalf("device paths=%v", paths)
	}

	expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/offline1/info"), nil), http.StatusNotFound, "device_offline")
	attachFakeAdminDevice(t, ts, "pending1", "pending", nil, func(fakeDeviceRequest) (int, string) { return 200, `{}` })
	expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/pending1/info"), nil), http.StatusForbidden, "device_not_approved")
}

func TestTypedDeviceReplyRules(t *testing.T) {
	for _, tc := range []struct {
		name   string
		status int
		body   string
		want   int
		code   string
	}{
		{"device 401 is not a credential failure", 401, `{"error":"local_auth_required"}`, 502, "local_auth_required"},
		{"device timeout", 504, `{"error":"no reply from device"}`, 504, "device_timeout"},
		{"transport failure", -1, ``, 502, "device_unreachable"},
		{"invalid JSON", 200, `not json`, 502, "invalid_device_response"},
		{"oversized reply", 200, `"` + strings.Repeat("a", deviceOperationReplyMax) + `"`, 502, "device_response_too_large"},
		{"redirect", 302, `{}`, 502, "invalid_device_response"},
		{"relay buffer exceeded", fakeReplyTooLarge, ``, 502, "device_response_too_large"},
		{"undecodable tunnel body", fakeReplyBadEncoding, ``, 502, "invalid_device_response"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ts, owner := newDeviceOpsServer(t)
			attachFakeAdminDevice(t, ts, "dev1", "approved", nil, func(fakeDeviceRequest) (int, string) { return tc.status, tc.body })
			expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/dev1/info"), nil), tc.want, tc.code)
		})
	}
	t.Run("busy connection", func(t *testing.T) {
		recorder := httptest.NewRecorder()
		writeDeviceTransportError(recorder, errDeviceBusy)
		if recorder.Code != http.StatusServiceUnavailable || recorder.Header().Get("Retry-After") == "" ||
			!strings.Contains(recorder.Body.String(), `"device_busy"`) {
			t.Fatalf("busy=%d %q %s", recorder.Code, recorder.Header().Get("Retry-After"), recorder.Body.String())
		}
	})
	t.Run("timeout", func(t *testing.T) {
		ts := newAdminSessionTestServer(t, func(cfg *config) {
			cfg.WriteTimeout = time.Second
			cfg.TunnelTimeout = 200 * time.Millisecond
		})
		owner := pairAdminController(t, ts, ts.login(t), "Owner phone", relayAdminScope)
		attachFakeAdminDevice(t, ts, "dev1", "approved", nil, func(fakeDeviceRequest) (int, string) { return 0, "" })
		expect(t, owner.do(t, ts, http.MethodGet, adminPath("devices/dev1/info"), nil), http.StatusGatewayTimeout, "device_timeout")
	})
}

func TestTypedDeviceLocalAccess(t *testing.T) {
	ts, owner := newDeviceOpsServer(t)
	device := attachFakeAdminDevice(t, ts, "dev1", "approved", []string{"network.local_access_policy"}, confirmingDevice(func(req fakeDeviceRequest) (int, string) {
		return http.StatusAccepted, `{"ok":true,"enabled":false,"mode":"relay-only","restarting":true}`
	}))
	legacy := attachFakeAdminDevice(t, ts, "dev2", "approved", nil, func(fakeDeviceRequest) (int, string) { return 200, `{}` })

	for _, body := range []string{`{}`, `{"enabled":"yes"}`, `{"enabled":null}`, `{"enabled":true,"mode":"lan"}`, `{"enabled":true} {}`, ``} {
		expect(t, owner.do(t, ts, http.MethodPost, adminPath("devices/dev1/local-access"), []byte(body)), http.StatusBadRequest, "invalid_local_access_request")
	}
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("devices/dev2/local-access"), []byte(`{"enabled":true}`)), http.StatusConflict, "device_local_access_not_supported")
	if len(device.seen()) != 0 || len(legacy.seen()) != 0 {
		t.Fatal("rejected request reached a device")
	}

	resp := owner.do(t, ts, http.MethodPost, adminPath("devices/dev1/local-access"), []byte(`{"enabled":false}`))
	var state struct {
		Mode       string `json:"mode"`
		Restarting bool   `json:"restarting"`
	}
	decodeBody(t, resp, http.StatusAccepted, &state)
	if state.Mode != "relay-only" || !state.Restarting {
		t.Fatalf("state=%+v", state)
	}
	seen := device.seen()
	if len(seen) != 2 || seen[0].Path != "/v1/confirmation" || seen[0].Body["action"] != "local_access" || seen[0].Body["target"] != "relay-only" ||
		seen[1].Method != http.MethodPost || seen[1].Path != "/v1/local_access" || seen[1].Body["enabled"] != false || seen[1].Body["token"] != testConfirmationToken {
		t.Fatalf("device saw %+v", seen)
	}
	var kind, actor, detail string
	if err := ts.db.QueryRow(`SELECT actor_kind, actor_id, detail FROM audit_log WHERE event='admin_device_local_access_changed'`).Scan(&kind, &actor, &detail); err != nil {
		t.Fatal(err)
	}
	if kind != "controller" || actor != owner.id || !strings.Contains(detail, `"mode":"relay-only"`) || strings.Contains(detail, testConfirmationToken) {
		t.Fatalf("audit %s %s %s", kind, actor, detail)
	}
}

func TestTypedDeviceLocalAccessForwardsDeviceRefusal(t *testing.T) {
	ts, owner := newDeviceOpsServer(t)
	attachFakeAdminDevice(t, ts, "dev1", "approved", []string{"network.local_access_policy"}, confirmingDevice(func(fakeDeviceRequest) (int, string) {
		return http.StatusConflict, `{"error":"approved_relay_required"}`
	}))
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("devices/dev1/local-access"), []byte(`{"enabled":false}`)), http.StatusConflict, "approved_relay_required")
	var events int
	if err := ts.db.QueryRow(`SELECT count(*) FROM audit_log WHERE event='admin_device_local_access_changed'`).Scan(&events); err != nil || events != 0 {
		t.Fatalf("refused change audited as applied: %d %v", events, err)
	}
}

func TestTypedDeviceRespring(t *testing.T) {
	ts, owner := newDeviceOpsServer(t)
	device := attachFakeAdminDevice(t, ts, "dev1", "approved", nil, confirmingDevice(func(fakeDeviceRequest) (int, string) {
		return http.StatusOK, `{"ok":true}`
	}))
	for _, body := range []string{`{"target":"SpringBoard"}`, `[]`, `null`, ``} {
		expect(t, owner.do(t, ts, http.MethodPost, adminPath("devices/dev1/respring"), []byte(body)), http.StatusBadRequest, "invalid_respring_request")
	}
	if len(device.seen()) != 0 {
		t.Fatal("invalid request reached the device")
	}
	resp := owner.do(t, ts, http.MethodPost, adminPath("devices/dev1/respring"), []byte(`{}`))
	var ok struct {
		OK bool `json:"ok"`
	}
	decodeBody(t, resp, http.StatusOK, &ok)
	seen := device.seen()
	if !ok.OK || len(seen) != 2 || seen[0].Body["action"] != "respring" || seen[0].Body["target"] != "SpringBoard" ||
		seen[1].Path != "/v1/respring" || seen[1].Body["token"] != testConfirmationToken || len(seen[1].Body) != 1 {
		t.Fatalf("device saw %+v", seen)
	}
	var kind string
	if err := ts.db.QueryRow(`SELECT actor_kind FROM audit_log WHERE event='admin_device_respring_requested'`).Scan(&kind); err != nil || kind != "controller" {
		t.Fatalf("respring audit=%q %v", kind, err)
	}
}

func TestTypedDeviceMutationStopsWhenConfirmationIsRefused(t *testing.T) {
	ts, owner := newDeviceOpsServer(t)
	device := attachFakeAdminDevice(t, ts, "dev1", "approved", nil, func(req fakeDeviceRequest) (int, string) {
		if req.Path == "/v1/confirmation" {
			return http.StatusForbidden, `{"error":"unsupported_action"}`
		}
		return http.StatusOK, `{"ok":true}`
	})
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("devices/dev1/respring"), []byte(`{}`)), http.StatusForbidden, "unsupported_action")
	if seen := device.seen(); len(seen) != 1 {
		t.Fatalf("mutation sent without a confirmation: %+v", seen)
	}
	attachFakeAdminDevice(t, ts, "dev2", "approved", nil, func(req fakeDeviceRequest) (int, string) { return http.StatusOK, `{"ok":true}` })
	expect(t, owner.do(t, ts, http.MethodPost, adminPath("devices/dev2/respring"), []byte(`{}`)), http.StatusBadGateway, "device_confirmation_failed")
}
