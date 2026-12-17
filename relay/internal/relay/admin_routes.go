package relay

import (
	"mime"
	"net/http"
	"strconv"
	"time"
)

// adminRoute is one relay administration operation. The browser route under
// /api/admin and the native controller route under /api/controller/admin are
// both registered from this list, so they share one handler and cannot drift.
type adminRoute struct {
	method  string
	suffix  string
	handler http.HandlerFunc
	// browser wraps the handler for the cookie-authenticated route. Nil means
	// the operation exists only for controllers (typed device operations).
	browser func(http.HandlerFunc) http.HandlerFunc
	// jsonBody makes the controller route demand an application/json body, a
	// guarantee the browser wrapper already gives that route.
	jsonBody bool
}

// controllerAdminReadBudget bounds dashboard polling per controller. Writes use
// the browser admin write budget instead. A variable so tests can exhaust it.
var controllerAdminReadBudget = rateLimitConfig{Max: 240, Window: time.Minute}

func (s *server) adminRoutes() []adminRoute {
	read, write, guest := s.withAdmin, s.adminWrite, s.guestAdmin
	routes := []adminRoute{
		{method: "GET", suffix: "status", handler: s.handleStatus, browser: read},
		{method: "GET", suffix: "updates", handler: s.handleHostUpdateStatus, browser: read},
		{method: "GET", suffix: "sessions", handler: s.handleListSessions, browser: read},
		{method: "POST", suffix: "sessions/revoke-all", handler: s.handleRevokeAllSessions, browser: write},
		{method: "POST", suffix: "sessions/{id}/revoke", handler: s.handleRevokeSession, browser: write},
		{method: "GET", suffix: "audit", handler: s.handleListAudit, browser: read},
		{method: "GET", suffix: "devices", handler: s.handleListDevices, browser: read},
		{method: "POST", suffix: "devices/{id}/approve", handler: s.handleApproveDevice, browser: write},
		{method: "POST", suffix: "devices/{id}/revoke", handler: s.handleRevokeDevice, browser: write},
		{method: "POST", suffix: "devices/{id}/delete", handler: s.handleDeleteDevice, browser: write},
		{method: "POST", suffix: "devices/{id}/update", handler: s.handleUpdateDevice, browser: write},
		{method: "GET", suffix: "enrollments", handler: s.handleListEnrollments, browser: read},
		{method: "POST", suffix: "enrollments", handler: s.handleCreateEnrollment, browser: write},
		{method: "POST", suffix: "enrollments/{id}/revoke", handler: s.handleRevokeEnrollment, browser: write},
		{method: "POST", suffix: "enrollments/{id}/delete", handler: s.handleDeleteEnrollment, browser: write},
		{method: "POST", suffix: "enrollments/clear-history", handler: s.handleClearEnrollmentHistory, browser: write},
		{method: "POST", suffix: "device-package", handler: s.handleCreateDevicePackage, browser: write},
		{method: "GET", suffix: "controllers", handler: s.handleListControllers, browser: read},
		{method: "POST", suffix: "controller-pairings", handler: s.handleCreateControllerPairing, browser: write},
		{method: "POST", suffix: "controller-pairings/{id}/revoke", handler: s.handleRevokeControllerPairing, browser: write},
		{method: "POST", suffix: "controllers/{id}/rename", handler: s.handleRenameController, browser: write},
		{method: "POST", suffix: "controllers/{id}/permissions", handler: s.handleUpdateControllerPermissions, browser: write},
		{method: "POST", suffix: "controllers/{id}/revoke", handler: s.handleRevokeController, browser: write},
		{method: "POST", suffix: "controllers/{id}/delete", handler: s.handleDeleteController, browser: write},
		{method: "POST", suffix: "controllers/clear-history", handler: s.handleClearControllerHistory, browser: write},
		{method: "GET", suffix: "guest-grants", handler: s.handleListGuestGrants, browser: read},
		{method: "POST", suffix: "guest-grants", handler: s.handleCreateGuestGrant, browser: guest, jsonBody: true},
		{method: "POST", suffix: "guest-grants/{id}/permissions", handler: s.handleGuestPermissions, browser: guest, jsonBody: true},
		{method: "POST", suffix: "guest-grants/{id}/revoke", handler: s.handleGuestRevoke, browser: guest, jsonBody: true},
		{method: "POST", suffix: "guest-grants/revoke-all", handler: s.handleGuestRevokeAll, browser: guest, jsonBody: true},
		{method: "POST", suffix: "guest-grants/{id}/delete", handler: s.handleGuestDelete, browser: guest, jsonBody: true},
		{method: "GET", suffix: "devices/{id}/info", handler: s.deviceReadOperation("/v1/deviceinfo")},
		{method: "GET", suffix: "devices/{id}/diagnostics", handler: s.deviceReadOperation("/v1/diagnostics")},
		{method: "GET", suffix: "devices/{id}/update-status", handler: s.deviceReadOperation("/v1/update_status")},
		{method: "GET", suffix: "devices/{id}/local-access", handler: s.deviceReadOperation("/v1/local_access")},
		{method: "POST", suffix: "devices/{id}/local-access", handler: s.handleDeviceLocalAccess},
		{method: "POST", suffix: "devices/{id}/respring", handler: s.handleDeviceRespring},
	}
	for _, action := range []string{"check", "install", "policy"} {
		routes = append(routes, adminRoute{method: "POST", suffix: "updates/" + action, handler: s.hostUpdateAction("/" + action), browser: write})
	}
	return routes
}

func (s *server) registerAdminRoutes(mux *http.ServeMux) {
	for _, route := range s.adminRoutes() {
		if route.browser != nil {
			mux.HandleFunc(route.method+" /api/admin/"+route.suffix, route.browser(route.handler))
		}
		mux.HandleFunc(route.method+" /api/controller/admin/"+route.suffix, s.controllerAdmin(route))
	}
}

// controllerAdmin authenticates a native relay administrator. The pre-auth
// per-IP bucket and the per-controller buckets are separate from the shared
// "controller" bucket, so dashboard refreshes cannot starve token refresh or
// signaling. Authorization-header requests need no CSRF check, but a browser
// must never drive these routes, and a cookie is never a fallback credential.
func (s *server) controllerAdmin(route adminRoute) http.HandlerFunc {
	next := route.handler
	if route.jsonBody {
		next = requireJSONBody(next)
	}
	next = s.withControllerAdminBudget(route.method != http.MethodGet, next)
	next = s.withControllerScope(relayAdminScope, next)
	next = rejectSessionCookie(next)
	next = s.guardOrigin(true, next)
	next = s.withRateLimit("controller-admin", s.cfg.ControllerAdminLimit, next)
	return noStore(next)
}

func (s *server) withControllerAdminBudget(write bool, next http.HandlerFunc) http.HandlerFunc {
	prefix, budget := "controller-admin-read:", controllerAdminReadBudget
	if write {
		prefix, budget = "controller-admin-write:", s.cfg.AdminLimit
	}
	return func(w http.ResponseWriter, r *http.Request) {
		principal, ok := controllerFromContext(r.Context())
		if !ok {
			writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
			return
		}
		if allowed, retryAfter := s.limiter.allow(prefix+principal.ControllerID, budget, time.Now()); !allowed {
			writeRateLimited(w, retryAfter)
			return
		}
		next(w, r)
	}
}

// rejectSessionCookie refuses a controller-admin request that also carries a
// browser session, so a handler can never mistake one principal for the other.
func rejectSessionCookie(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if _, err := r.Cookie("rctl_session"); err == nil {
			writeErr(w, http.StatusBadRequest, "ambiguous_credentials")
			return
		}
		next(w, r)
	}
}

func requireJSONBody(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if err != nil || mediaType != "application/json" {
			writeErr(w, http.StatusUnsupportedMediaType, "json_required")
			return
		}
		next(w, r)
	}
}

func noStore(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		next(w, r)
	}
}

func writeRateLimited(w http.ResponseWriter, retryAfter time.Duration) {
	w.Header().Set("Retry-After", strconv.Itoa(int(retryAfter.Seconds())+1))
	writeErr(w, http.StatusTooManyRequests, "rate_limited")
}
