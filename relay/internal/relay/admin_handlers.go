package relay

import (
	"crypto/subtle"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"

	"nhooyr.io/websocket"
)

func (s *server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// touchHeader reads navigator.maxTouchPoints from the X-RCTL-Touch header the admin
// SPA sends. iPadOS Safari reports a macOS User-Agent, so touch capability (iPad > 1,
// Mac 0) is the only way to tell them apart. Returns nil (SQL NULL) when absent or
// invalid, so a backfill COALESCE leaves an existing value untouched.
func touchHeader(r *http.Request) any {
	v := r.Header.Get("X-Rctl-Touch")
	if v == "" {
		return nil
	}
	if n, err := strconv.Atoi(v); err == nil && n >= 0 && n <= 32 {
		return n
	}
	return nil
}

func (s *server) handleRoot(w http.ResponseWriter, r *http.Request) {
	http.Redirect(w, r, "/admin", http.StatusFound)
}

func (s *server) handleAdminLogin(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Secret string `json:"secret"`
	}
	if err := readJSON(r, &req); err != nil {
		s.audit(r, "admin_login_failed", "reason", "invalid_json")
		writeErr(w, http.StatusBadRequest, "invalid_json")
		return
	}
	if subtle.ConstantTimeCompare([]byte(req.Secret), []byte(s.cfg.AdminSecret)) != 1 {
		s.audit(r, "admin_login_failed", "reason", "invalid_secret")
		writeErr(w, http.StatusUnauthorized, "invalid_secret")
		return
	}
	sessionID, sessionSecret, err := newTokenPair("sess")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "token_generation_failed")
		return
	}
	now := time.Now()
	ua := r.UserAgent()
	if len(ua) > 200 {
		ua = ua[:200]
	}
	// Sec-CH-UA client hints distinguish Brave/Edge/Opera, which all share Chrome's
	// User-Agent string. Sent by Chromium browsers on secure origins; empty otherwise.
	hints := r.Header.Get("Sec-Ch-Ua")
	if len(hints) > 256 {
		hints = hints[:256]
	}
	_, err = s.db.ExecContext(r.Context(),
		`INSERT INTO sessions(id, secret_hash, expires_at, created_at, last_seen_at, ip, user_agent, client_hints, touch_points) VALUES(?,?,?,?,?,?,?,?,?)`,
		sessionID, hmacToken(s.cfg.SessionSecret, sessionSecret), now.Add(s.cfg.SessionLifetime).Unix(), now.Unix(), now.Unix(), s.clientIP(r), ua, hints, touchHeader(r))
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "session_create_failed")
		return
	}
	s.audit(r, "admin_login_succeeded", "session_id", sessionID)
	http.SetCookie(w, &http.Cookie{
		Name:     "rctl_session",
		Value:    sessionID + "." + sessionSecret,
		Path:     "/",
		HttpOnly: true,
		Secure:   s.cfg.CookieSecure,
		SameSite: http.SameSiteStrictMode,
		MaxAge:   int(s.cfg.SessionLifetime.Seconds()),
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *server) handleAdminLogout(w http.ResponseWriter, r *http.Request) {
	sessionID, _ := adminSessionFromContext(r.Context())
	if sessionID != "" {
		_, _ = s.db.ExecContext(r.Context(), `DELETE FROM sessions WHERE id=?`, sessionID)
	}
	s.audit(r, "admin_logout", "session_id", sessionID)
	s.clearSessionCookie(w)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// A controller caller holds no browser session, so no row is current for it.
func (s *server) handleListSessions(w http.ResponseWriter, r *http.Request) {
	currentID, _ := adminSessionFromContext(r.Context())
	now := time.Now().Unix()
	_, _ = s.db.ExecContext(r.Context(), `DELETE FROM sessions WHERE expires_at<?`, now)
	rows, err := s.readerDB().QueryContext(r.Context(), `
SELECT id, expires_at, created_at, last_seen_at, ip, user_agent, client_hints, touch_points
FROM sessions
WHERE expires_at>=?
ORDER BY last_seen_at DESC`, now)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "session_list_failed")
		return
	}
	defer rows.Close()

	type session struct {
		ID          string `json:"id"`
		Current     bool   `json:"current"`
		ExpiresAt   int64  `json:"expires_at"`
		CreatedAt   int64  `json:"created_at"`
		LastSeenAt  int64  `json:"last_seen_at"`
		IP          string `json:"ip"`
		UserAgent   string `json:"user_agent"`
		ClientHints string `json:"client_hints"`
		TouchPoints int    `json:"touch_points"`
	}
	out := []session{}
	for rows.Next() {
		var item session
		var ip, ua, ch sql.NullString
		var tp sql.NullInt64
		if err := rows.Scan(&item.ID, &item.ExpiresAt, &item.CreatedAt, &item.LastSeenAt, &ip, &ua, &ch, &tp); err != nil {
			writeErr(w, http.StatusInternalServerError, "session_scan_failed")
			return
		}
		item.IP = ip.String
		item.UserAgent = ua.String
		item.ClientHints = ch.String
		item.TouchPoints = int(tp.Int64)
		item.Current = currentID != "" && item.ID == currentID
		out = append(out, item)
	}
	if err := rows.Err(); err != nil {
		writeErr(w, http.StatusInternalServerError, "session_list_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sessions": out})
}

// controllerAuditPageMax bounds one audit page for a native controller, which
// pages with before_id instead of loading the whole history like the browser.
const controllerAuditPageMax = 500

func (s *server) handleListAudit(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	limit := 100
	if v := query.Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if _, controller := controllerFromContext(r.Context()); controller {
			if err == nil && n > 0 {
				limit = min(n, controllerAuditPageMax)
			}
		} else if err == nil && n > 0 && n <= 20000 {
			limit = n
		}
	}
	where, args := "", []any{}
	if v := query.Get("before_id"); v != "" {
		beforeID, err := strconv.ParseInt(v, 10, 64)
		if err != nil || beforeID < 1 {
			writeErr(w, http.StatusBadRequest, "invalid_before_id")
			return
		}
		where, args = "WHERE id<?\n", append(args, beforeID)
	}
	rows, err := s.readerDB().QueryContext(r.Context(), `
SELECT id, ts, event, ip, session_id, method, path, detail,
       actor_kind, actor_id, actor_label, actor_ua, actor_hints, actor_touch
FROM audit_log
`+where+`ORDER BY id DESC
LIMIT ?`, append(args, limit)...)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "audit_list_failed")
		return
	}
	defer rows.Close()

	type entry struct {
		ID        int64  `json:"id"`
		TS        int64  `json:"ts"`
		Event     string `json:"event"`
		IP        string `json:"ip"`
		SessionID string `json:"session_id,omitempty"`
		Method    string `json:"method"`
		Path      string `json:"path"`
		Detail    string `json:"detail,omitempty"`
		// Actor snapshot taken when the event was written (see auditActor).
		ActorKind  string `json:"actor_kind,omitempty"`
		ActorID    string `json:"actor_id,omitempty"`
		ActorLabel string `json:"actor_label,omitempty"`
		ActorUA    string `json:"actor_ua,omitempty"`
		ActorHints string `json:"actor_hints,omitempty"`
		ActorTouch *int   `json:"actor_touch,omitempty"`
	}
	out := make([]entry, 0, min(limit, 256))
	for rows.Next() {
		var item entry
		var ip, sid, method, path, detail, actorKind, actorID, actorLabel, actorUA, actorHints sql.NullString
		var actorTouch sql.NullInt64
		if err := rows.Scan(&item.ID, &item.TS, &item.Event, &ip, &sid, &method, &path, &detail,
			&actorKind, &actorID, &actorLabel, &actorUA, &actorHints, &actorTouch); err != nil {
			writeErr(w, http.StatusInternalServerError, "audit_scan_failed")
			return
		}
		item.IP = ip.String
		item.SessionID = sid.String
		item.Method = method.String
		item.Path = path.String
		item.Detail = detail.String
		item.ActorKind = actorKind.String
		item.ActorID = actorID.String
		item.ActorLabel = actorLabel.String
		item.ActorUA = actorUA.String
		item.ActorHints = actorHints.String
		if actorTouch.Valid {
			touch := int(actorTouch.Int64)
			item.ActorTouch = &touch
		}
		out = append(out, item)
	}
	if err := rows.Err(); err != nil {
		writeErr(w, http.StatusInternalServerError, "audit_list_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"audit": out})
}

// Only a browser caller can revoke its own session; a controller never sets or
// clears a cookie because it has none.
func (s *server) handleRevokeSession(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	currentID, browser := adminSessionFromContext(r.Context())
	if !browser {
		var createdAt int64
		err := s.db.QueryRowContext(r.Context(), `SELECT created_at FROM sessions WHERE id=?`, id).Scan(&createdAt)
		if errors.Is(err, sql.ErrNoRows) {
			writeErr(w, http.StatusNotFound, "session_not_found")
			return
		}
		if err != nil {
			writeErr(w, http.StatusInternalServerError, "session_revoke_failed")
			return
		}
		if createdAt >= recentBrowserSessionCutoff(time.Now()) {
			writeErr(w, http.StatusConflict, "session_recently_authenticated")
			return
		}
	}
	res, err := s.db.ExecContext(r.Context(), `DELETE FROM sessions WHERE id=?`, id)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "session_revoke_failed")
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		writeErr(w, http.StatusNotFound, "session_not_found")
		return
	}
	current := currentID != "" && id == currentID
	if current {
		s.clearSessionCookie(w)
	}
	s.audit(r, "admin_session_revoked", "session_id", id, "current_revoked", current)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "current_revoked": current})
}

func (s *server) handleRevokeOtherSessions(w http.ResponseWriter, r *http.Request) {
	currentID, ok := adminSessionFromContext(r.Context())
	if !ok {
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	res, err := s.db.ExecContext(r.Context(), `DELETE FROM sessions WHERE id<>?`, currentID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "session_revoke_failed")
		return
	}
	n, _ := res.RowsAffected()
	s.audit(r, "admin_other_sessions_revoked", "current_session_id", currentID, "revoked", n)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "revoked": n})
}

// A controller signs out only browser sessions older than the recent-login
// window, so a stolen relay.admin phone cannot keep evicting the owner faster
// than a fresh password sign-in can revoke it.
func (s *server) handleRevokeAllSessions(w http.ResponseWriter, r *http.Request) {
	_, browser := adminSessionFromContext(r.Context())
	var res sql.Result
	var err error
	if browser {
		res, err = s.db.ExecContext(r.Context(), `DELETE FROM sessions`)
	} else {
		res, err = s.db.ExecContext(r.Context(), `DELETE FROM sessions WHERE created_at<?`, recentBrowserSessionCutoff(time.Now()))
	}
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "session_revoke_failed")
		return
	}
	n, _ := res.RowsAffected()
	if browser {
		s.clearSessionCookie(w)
	}
	s.audit(r, "admin_all_sessions_revoked", "revoked", n)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "revoked": n, "current_revoked": browser})
}

// recentBrowserSessionWindow protects fresh password sign-ins from controller
// revocation for long enough to revoke a compromised controller.
const recentBrowserSessionWindow = 10 * time.Minute

func recentBrowserSessionCutoff(now time.Time) int64 {
	return now.Add(-recentBrowserSessionWindow).Unix()
}

func (s *server) clearSessionCookie(w http.ResponseWriter) {
	http.SetCookie(w, &http.Cookie{Name: "rctl_session", Value: "", Path: "/", MaxAge: -1, HttpOnly: true, Secure: s.cfg.CookieSecure, SameSite: http.SameSiteStrictMode})
}

const maxEnrollmentTTL = 90 * 24 * time.Hour

// neverExpiresUnix (2100-01-01 UTC) is the expiry stored for "never" tokens —
// far enough out to be effectively permanent while staying a real timestamp.
const neverExpiresUnix = 4102444800

type enrollmentOptions struct {
	Label      string `json:"label"`
	TTLSeconds int64  `json:"ttl_seconds"`
}

type createdEnrollment struct {
	ID        string
	Token     string
	ExpiresAt time.Time
}

func (s *server) handleCreateEnrollment(w http.ResponseWriter, r *http.Request) {
	var req enrollmentOptions
	_ = readJSON(r, &req) // body is optional (curl-friendly)
	enrollment, err := s.createEnrollment(r, req)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "enrollment_create_failed")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"token":      enrollment.Token,
		"expires_at": enrollment.ExpiresAt.UTC().Format(time.RFC3339),
		"relay_url":  s.deviceWebSocketURL(),
	})
}

func (s *server) createEnrollment(r *http.Request, req enrollmentOptions) (createdEnrollment, error) {
	now := time.Now()
	var expiresAt time.Time
	if req.TTLSeconds < 0 {
		expiresAt = time.Unix(neverExpiresUnix, 0) // never
	} else {
		ttl := s.cfg.TokenTTL
		if req.TTLSeconds > 0 {
			ttl = time.Duration(req.TTLSeconds) * time.Second
			if ttl < time.Minute {
				ttl = time.Minute
			}
			if ttl > maxEnrollmentTTL {
				ttl = maxEnrollmentTTL
			}
		}
		expiresAt = now.Add(ttl)
	}
	label := strings.TrimSpace(req.Label)
	if n := []rune(label); len(n) > 80 {
		label = string(n[:80])
	}

	tokenID, tokenSecret, err := newTokenPair("enroll")
	if err != nil {
		return createdEnrollment{}, err
	}
	token := tokenID + "." + tokenSecret
	_, err = s.db.ExecContext(r.Context(),
		`INSERT INTO enrollments(id, token_hash, expires_at, created_at, label) VALUES(?,?,?,?,?)`,
		tokenID, hashToken(token), expiresAt.Unix(), now.Unix(), label)
	if err != nil {
		return createdEnrollment{}, err
	}
	s.audit(r, "admin_enrollment_created", "enrollment_id", tokenID, "expires_at", expiresAt.UTC().Format(time.RFC3339))
	return createdEnrollment{ID: tokenID, Token: token, ExpiresAt: expiresAt}, nil
}

func enrollmentStatus(now int64, expiresAt int64, usedAt, revokedAt sql.NullInt64) string {
	switch {
	case revokedAt.Valid:
		return "revoked"
	case usedAt.Valid:
		return "used"
	case expiresAt < now:
		return "expired"
	default:
		return "active"
	}
}

func (s *server) handleListEnrollments(w http.ResponseWriter, r *http.Request) {
	now := time.Now().Unix()
	rows, err := s.readerDB().QueryContext(r.Context(), `
SELECT id, label, expires_at, used_at, revoked_at, created_at
FROM enrollments
ORDER BY created_at DESC`)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "enrollment_list_failed")
		return
	}
	defer rows.Close()

	type enrollment struct {
		ID        string `json:"id"`
		Label     string `json:"label"`
		Status    string `json:"status"`
		CreatedAt int64  `json:"created_at"`
		ExpiresAt int64  `json:"expires_at"`
		UsedAt    *int64 `json:"used_at,omitempty"`
		RevokedAt *int64 `json:"revoked_at,omitempty"`
	}
	out := []enrollment{}
	for rows.Next() {
		var e enrollment
		var label sql.NullString
		var used, revoked sql.NullInt64
		if err := rows.Scan(&e.ID, &label, &e.ExpiresAt, &used, &revoked, &e.CreatedAt); err != nil {
			writeErr(w, http.StatusInternalServerError, "enrollment_scan_failed")
			return
		}
		e.Label = label.String
		e.Status = enrollmentStatus(now, e.ExpiresAt, used, revoked)
		if used.Valid {
			e.UsedAt = &used.Int64
		}
		if revoked.Valid {
			e.RevokedAt = &revoked.Int64
		}
		out = append(out, e)
	}
	if err := rows.Err(); err != nil {
		writeErr(w, http.StatusInternalServerError, "enrollment_list_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"enrollments": out})
}

func (s *server) handleRevokeEnrollment(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	res, err := s.db.ExecContext(r.Context(),
		`UPDATE enrollments SET revoked_at=? WHERE id=? AND revoked_at IS NULL`,
		time.Now().Unix(), id)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "enrollment_revoke_failed")
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		writeErr(w, http.StatusNotFound, "enrollment_not_found")
		return
	}
	s.audit(r, "admin_enrollment_revoked", "enrollment_id", id)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// enrollmentTerminalWhere matches tokens that can no longer enroll a device:
// revoked, already used, or expired. Only those may leave history; a live token
// must be revoked first so the audit trail always shows the revocation.
const enrollmentTerminalWhere = `(revoked_at IS NOT NULL OR used_at IS NOT NULL OR expires_at<?)`

func (s *server) handleDeleteEnrollment(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	now := time.Now().Unix()
	res, err := s.db.ExecContext(r.Context(), `DELETE FROM enrollments WHERE id=? AND `+enrollmentTerminalWhere, id, now)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "enrollment_delete_failed")
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		var exists int
		if err := s.db.QueryRowContext(r.Context(), `SELECT count(*) FROM enrollments WHERE id=?`, id).Scan(&exists); err == nil && exists > 0 {
			writeErr(w, http.StatusConflict, "enrollment_active")
			return
		}
		writeErr(w, http.StatusNotFound, "enrollment_not_found")
		return
	}
	s.audit(r, "admin_enrollment_deleted", "enrollment_id", id)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleClearEnrollmentHistory removes every terminal token at once. Active
// tokens are untouched by construction (same predicate as single delete).
func (s *server) handleClearEnrollmentHistory(w http.ResponseWriter, r *http.Request) {
	res, err := s.db.ExecContext(r.Context(), `DELETE FROM enrollments WHERE `+enrollmentTerminalWhere, time.Now().Unix())
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "enrollment_delete_failed")
		return
	}
	n, _ := res.RowsAffected()
	s.audit(r, "admin_enrollment_history_cleared", "deleted", n)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deleted": n})
}

func (s *server) handleListDevices(w http.ResponseWriter, r *http.Request) {
	s.writeDeviceList(w, r, false)
}

func (s *server) handleListControllerDevices(w http.ResponseWriter, r *http.Request) {
	s.writeDeviceList(w, r, true)
}

func (s *server) writeDeviceList(w http.ResponseWriter, r *http.Request, approvedOnly bool) {
	query := `
SELECT id, name, status, created_at, updated_at, last_seen_at, approved_at, revoked_at
     , daemon_version, browser_version, protocol_major, protocol_minor
     , capabilities_json, compatibility_error
FROM devices
`
	if approvedOnly {
		query += "WHERE status='approved'\n"
	}
	query += "ORDER BY updated_at DESC"
	rows, err := s.readerDB().QueryContext(r.Context(), query)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "device_list_failed")
		return
	}
	defer rows.Close()

	type device struct {
		ID                 string   `json:"id"`
		Name               string   `json:"name"`
		Status             string   `json:"status"`
		Online             bool     `json:"online"`
		CreatedAt          int64    `json:"created_at"`
		UpdatedAt          int64    `json:"updated_at"`
		LastSeenAt         *int64   `json:"last_seen_at,omitempty"`
		ApprovedAt         *int64   `json:"approved_at,omitempty"`
		RevokedAt          *int64   `json:"revoked_at,omitempty"`
		DaemonVersion      string   `json:"daemon_version,omitempty"`
		PackageVersion     string   `json:"package_version,omitempty"`
		UpdateAvailable    bool     `json:"update_available"`
		BrowserVersion     string   `json:"browser_version,omitempty"`
		ProtocolMajor      *int     `json:"protocol_major,omitempty"`
		ProtocolMinor      *int     `json:"protocol_minor,omitempty"`
		Features           []string `json:"features"`
		Compatible         bool     `json:"compatible"`
		CompatibilityError string   `json:"compatibility_error,omitempty"`
		LegacyProtocol     bool     `json:"legacy_protocol,omitempty"`
	}
	out := []device{}
	for rows.Next() {
		var d device
		var last, approved, revoked, protocolMajorValue, protocolMinorValue sql.NullInt64
		var daemonVersion, browserVersion, capabilitiesJSON, compatibilityError sql.NullString
		if err := rows.Scan(&d.ID, &d.Name, &d.Status, &d.CreatedAt, &d.UpdatedAt,
			&last, &approved, &revoked, &daemonVersion, &browserVersion,
			&protocolMajorValue, &protocolMinorValue, &capabilitiesJSON, &compatibilityError); err != nil {
			writeErr(w, http.StatusInternalServerError, "device_scan_failed")
			return
		}
		if last.Valid {
			d.LastSeenAt = &last.Int64
		}
		if approved.Valid {
			d.ApprovedAt = &approved.Int64
		}
		if revoked.Valid {
			d.RevokedAt = &revoked.Int64
		}
		d.DaemonVersion = daemonVersion.String
		d.BrowserVersion = browserVersion.String
		if protocolMajorValue.Valid {
			major := int(protocolMajorValue.Int64)
			d.ProtocolMajor = &major
		}
		if protocolMinorValue.Valid {
			minor := int(protocolMinorValue.Int64)
			d.ProtocolMinor = &minor
		}
		d.Features = []string{}
		if capabilitiesJSON.Valid {
			var stored []string
			if err := json.Unmarshal([]byte(capabilitiesJSON.String), &stored); err == nil {
				d.Features = normalizeDeviceFeatures(stored)
			}
		}
		d.CompatibilityError = compatibilityError.String
		d.Compatible = d.CompatibilityError == "" &&
			(!protocolMajorValue.Valid || protocolCompatible(int(protocolMajorValue.Int64)))
		if connection := s.getDevice(d.ID); connection != nil {
			d.Online = true
			d.PackageVersion = connection.packageVersion
			d.Features = normalizeDeviceFeatures(connection.features)
			manifest, target := s.cfg.deviceUpdateCatalog(connection.features)
			d.UpdateAvailable = d.Status == "approved" && d.Compatible && hasFeature(connection.features, "update.transactional") && manifest != "" && (target == "" || newerDeviceRelease(connection.updateVersion(), target))
		}
		d.LegacyProtocol = protocolMajorValue.Valid && d.DaemonVersion == "" && len(d.Features) == 0
		out = append(out, d)
	}
	if err := rows.Err(); err != nil {
		writeErr(w, http.StatusInternalServerError, "device_list_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": out})
}

func (s *server) handleApproveDevice(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	deviceSecretID, deviceSecret, err := newTokenPair("dev")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "token_generation_failed")
		return
	}
	now := time.Now().Unix()
	fullSecret := deviceSecretID + "." + deviceSecret
	secretHash := hashToken(fullSecret)
	res, err := s.db.ExecContext(r.Context(),
		`UPDATE devices SET status='approved', device_secret_hash=?, updated_at=?, approved_at=?, revoked_at=NULL WHERE id=? AND status='pending'`,
		secretHash, now, now, id)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "device_approve_failed")
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		writeErr(w, http.StatusNotFound, "pending_device_not_found")
		return
	}
	s.deviceSecrets.put(s.deviceSecrets.key(fullSecret), id, secretHash)
	s.audit(r, "admin_device_approved", "device_id", id)
	s.sendDeviceControl(id, map[string]any{"type": "approved", "device_secret": fullSecret})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *server) handleRevokeDevice(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	now := time.Now().Unix()
	_, err := s.db.ExecContext(r.Context(),
		`UPDATE devices SET status='revoked', updated_at=?, revoked_at=? WHERE id=?`,
		now, now, id)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "device_revoke_failed")
		return
	}
	s.deviceSecrets.deleteDevice(id)
	s.audit(r, "admin_device_revoked", "device_id", id)
	s.closeDevice(id, websocket.StatusPolicyViolation, "device revoked")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *server) handleDeleteDevice(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	res, err := s.db.ExecContext(r.Context(), `DELETE FROM devices WHERE id=?`, id)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "device_delete_failed")
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		writeErr(w, http.StatusNotFound, "device_not_found")
		return
	}
	s.deviceSecrets.deleteDevice(id)
	s.audit(r, "admin_device_deleted", "device_id", id)
	s.closeDevice(id, websocket.StatusPolicyViolation, "device deleted")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
