package relay

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"slices"
	"sort"
	"strings"
	"time"
)

const (
	controllerPairingDefaultTTL = 5 * time.Minute
	controllerPairingMinTTL     = time.Minute
	controllerPairingMaxTTL     = 10 * time.Minute
	controllerAccessTTL         = 10 * time.Minute
	controllerRefreshTTL        = 30 * 24 * time.Hour
	controllerNameMaxRunes      = 80
)

var controllerScopes = map[string]struct{}{
	"screen.view":        {},
	"device.control":     {},
	"audio.listen":       {},
	"microphone.talk":    {},
	"camera":             {},
	"files.read":         {},
	"files.write":        {},
	"terminal":           {},
	"system.destructive": {},
	"device.update":      {},
	relayAdminScope:      {},
}

// relayAdminScope is relay authority, not device authority: it is never part of
// a preset, never forwarded to a device, and only a browser admin session may
// grant or remove it (see protocol/controller-admin-v1.md).
const relayAdminScope = "relay.admin"

// isControllerDeviceScope reports whether a device enforces the scope. Every
// other stored scope stays inside the relay.
func isControllerDeviceScope(scope string) bool {
	_, known := controllerScopes[scope]
	return known && scope != relayAdminScope
}

func containsRelayAdmin(scopes []string) bool {
	for _, scope := range scopes {
		if scope == relayAdminScope {
			return true
		}
	}
	return false
}

// requireBrowserForRelayAdmin rejects a relay.admin grant or removal unless a
// password-authenticated browser session made the request. It fails closed:
// any principal other than a verified admin session is refused.
func requireBrowserForRelayAdmin(w http.ResponseWriter, r *http.Request) bool {
	if _, browser := adminSessionFromContext(r.Context()); browser {
		return true
	}
	writeErr(w, http.StatusForbidden, "relay_admin_requires_browser")
	return false
}

type controllerPairingRequest struct {
	Name       string   `json:"name"`
	Scopes     []string `json:"scopes"`
	TTLSeconds int64    `json:"ttl_seconds"`
}

type controllerClaimRequest struct {
	RelayID   string `json:"relay_id"`
	Secret    string `json:"secret"`
	Name      string `json:"name"`
	Platform  string `json:"platform"`
	PublicKey string `json:"public_key"`
	Proof     string `json:"proof"`
}

type controllerTokenPair struct {
	AccessToken      string `json:"access_token"`
	AccessExpiresAt  int64  `json:"access_expires_at"`
	RefreshToken     string `json:"refresh_token"`
	RefreshExpiresAt int64  `json:"refresh_expires_at"`
}

func normalizeControllerName(name string) string {
	name = strings.TrimSpace(name)
	if name == "" {
		name = "My controller"
	}
	runes := []rune(name)
	if len(runes) > controllerNameMaxRunes {
		name = string(runes[:controllerNameMaxRunes])
	}
	return name
}

func normalizeControllerScopes(input []string) ([]string, error) {
	if len(input) == 0 || len(input) > len(controllerScopes) {
		return nil, errors.New("invalid scope count")
	}
	sortedUnique := true
	for i, scope := range input {
		if _, ok := controllerScopes[scope]; !ok {
			return nil, errors.New("unknown controller scope")
		}
		if i > 0 && scope <= input[i-1] {
			sortedUnique = false
		}
	}
	out := make([]string, len(input))
	copy(out, input)
	if sortedUnique {
		return out, nil
	}
	sort.Strings(out)
	return slices.Compact(out), nil
}

func (s *server) relayIdentity(ctx context.Context) (string, error) {
	var value string
	err := s.db.QueryRowContext(ctx, `SELECT value FROM relay_metadata WHERE key='relay_id'`).Scan(&value)
	if err == nil {
		return value, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	value = base64.RawURLEncoding.EncodeToString(raw)
	_, err = s.db.ExecContext(ctx, `INSERT OR IGNORE INTO relay_metadata(key,value) VALUES('relay_id',?)`, value)
	if err != nil {
		return "", err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT value FROM relay_metadata WHERE key='relay_id'`).Scan(&value); err != nil {
		return "", err
	}
	return value, nil
}

func (s *server) handleCreateControllerPairing(w http.ResponseWriter, r *http.Request) {
	var req controllerPairingRequest
	if err := readStrictJSON(r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_json")
		return
	}
	scopes, err := normalizeControllerScopes(req.Scopes)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_scopes")
		return
	}
	if containsRelayAdmin(scopes) && !requireBrowserForRelayAdmin(w, r) {
		return
	}
	ttl := controllerPairingDefaultTTL
	if req.TTLSeconds != 0 {
		ttl = time.Duration(req.TTLSeconds) * time.Second
	}
	if ttl < controllerPairingMinTTL || ttl > controllerPairingMaxTTL {
		writeErr(w, http.StatusBadRequest, "invalid_expiry")
		return
	}
	id, secret, err := newTokenPair("pair")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "token_generation_failed")
		return
	}
	now := time.Now()
	expiresAt := now.Add(ttl).Unix()
	scopesJSON, _ := json.Marshal(scopes)
	if _, err := s.db.ExecContext(r.Context(), `
INSERT INTO controller_pairings(id,secret_hash,name,scopes_json,expires_at,created_at)
VALUES(?,?,?,?,?,?)`, id, hmacToken(s.cfg.SessionSecret, id+"."+secret), normalizeControllerName(req.Name), string(scopesJSON), expiresAt, now.Unix()); err != nil {
		writeErr(w, http.StatusInternalServerError, "pairing_create_failed")
		return
	}
	relayID, err := s.relayIdentity(r.Context())
	if err != nil {
		_, _ = s.db.ExecContext(r.Context(), `DELETE FROM controller_pairings WHERE id=?`, id)
		writeErr(w, http.StatusInternalServerError, "relay_identity_failed")
		return
	}
	payload := map[string]any{
		"v": 1, "origin": strings.TrimRight(s.cfg.PublicURL, "/"), "pairing_id": id,
		"secret": secret, "expires_at": expiresAt, "protocol_major": protocolMajor,
		"relay_id": relayID,
	}
	w.Header().Set("Cache-Control", "no-store")
	s.audit(r, "controller_pairing_created", "pairing_id", id, "expires_at", expiresAt, "scopes", scopes)
	writeJSON(w, http.StatusCreated, map[string]any{"pairing": payload})
}

func (s *server) handleRevokeControllerPairing(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !strings.HasPrefix(id, "pair_") || len(id) > 64 {
		writeErr(w, http.StatusNotFound, "pairing_not_found")
		return
	}
	now := time.Now().Unix()
	res, err := s.db.ExecContext(r.Context(), `
UPDATE controller_pairings SET revoked_at=?
WHERE id=? AND used_at IS NULL AND revoked_at IS NULL AND expires_at>=?`, now, id, now)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "pairing_revoke_failed")
		return
	}
	if changed, _ := res.RowsAffected(); changed != 1 {
		writeErr(w, http.StatusNotFound, "pairing_not_found")
		return
	}
	s.audit(r, "controller_pairing_revoked", "pairing_id", id)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func parseControllerPublicKey(encoded string) (*ecdsa.PublicKey, []byte, string, error) {
	if encoded == "" || len(encoded) > 1024 {
		return nil, nil, "", errors.New("invalid public key")
	}
	der, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil || len(der) == 0 || len(der) > 512 {
		return nil, nil, "", errors.New("invalid public key")
	}
	parsed, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return nil, nil, "", err
	}
	key, ok := parsed.(*ecdsa.PublicKey)
	if !ok || key.Curve != elliptic.P256() || !key.Curve.IsOnCurve(key.X, key.Y) {
		return nil, nil, "", errors.New("public key must be P-256")
	}
	digest := sha256.Sum256(der)
	return key, der, base64.RawURLEncoding.EncodeToString(digest[:]), nil
}

func pairingProofMessage(relayID, origin, id, secret, name, platform, fingerprint string) []byte {
	return []byte(strings.Join([]string{"rctl-pair-v2", relayID, strings.TrimRight(origin, "/"), id, secret, name, platform, fingerprint}, "\n"))
}

func verifyPairingProof(key *ecdsa.PublicKey, message []byte, encoded string) bool {
	if encoded == "" || len(encoded) > 256 {
		return false
	}
	signature, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil || len(signature) == 0 || len(signature) > 128 {
		return false
	}
	digest := sha256.Sum256(message)
	return ecdsa.VerifyASN1(key, digest[:], signature)
}

func (s *server) handleClaimControllerPairing(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !strings.HasPrefix(id, "pair_") || len(id) > 64 {
		writeErr(w, http.StatusNotFound, "pairing_not_found")
		return
	}
	var req controllerClaimRequest
	if err := readStrictJSON(r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_json")
		return
	}
	if req.Platform != "ios" && req.Platform != "android" {
		writeErr(w, http.StatusBadRequest, "invalid_platform")
		return
	}
	relayID, err := s.relayIdentity(r.Context())
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "relay_identity_failed")
		return
	}
	// Identity is an audience, not a credential. Reject mismatches before
	// consuming the pairing; the proof also binds the configured origin.
	if req.RelayID != relayID {
		writeErr(w, http.StatusUnauthorized, "relay_identity_mismatch")
		return
	}
	name := normalizeControllerName(req.Name)
	key, der, fingerprint, err := parseControllerPublicKey(req.PublicKey)
	if err != nil || !verifyPairingProof(key, pairingProofMessage(relayID, s.cfg.PublicURL, id, req.Secret, name, req.Platform, fingerprint), req.Proof) {
		writeErr(w, http.StatusUnauthorized, "invalid_pairing_proof")
		return
	}
	now := time.Now()
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "pairing_claim_failed")
		return
	}
	defer tx.Rollback()
	var secretHash, scopesJSON string
	var expiresAt int64
	var usedAt, revokedAt sql.NullInt64
	err = tx.QueryRowContext(r.Context(), `
SELECT secret_hash,scopes_json,expires_at,used_at,revoked_at FROM controller_pairings WHERE id=?`, id).
		Scan(&secretHash, &scopesJSON, &expiresAt, &usedAt, &revokedAt)
	if err != nil || usedAt.Valid || revokedAt.Valid || expiresAt < now.Unix() ||
		!hmacTokenMatch(secretHash, s.cfg.SessionSecret, id, ".", req.Secret) {
		writeErr(w, http.StatusUnauthorized, "pairing_unavailable")
		return
	}
	controllerID, _, err := newTokenPair("ctl")
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "token_generation_failed")
		return
	}
	clientIP := s.clientIP(r)
	if _, err = tx.ExecContext(r.Context(), `
INSERT INTO controllers(id,name,platform,public_key_der,public_key_sha256,scopes_json,status,created_at,last_seen_at,paired_ip,last_ip,user_agent)
VALUES(?,?,?,?,?,?, 'active',?,?,?,?,?)`, controllerID, name, req.Platform, der, fingerprint, scopesJSON, now.Unix(), now.Unix(),
		clientIP, clientIP, boundedUserAgent(r)); err != nil {
		writeErr(w, http.StatusConflict, "controller_key_already_registered")
		return
	}
	res, err := tx.ExecContext(r.Context(), `
UPDATE controller_pairings SET used_at=? WHERE id=? AND used_at IS NULL AND revoked_at IS NULL AND expires_at>=?`, now.Unix(), id, now.Unix())
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "pairing_claim_failed")
		return
	}
	if changed, _ := res.RowsAffected(); changed != 1 {
		writeErr(w, http.StatusConflict, "pairing_already_used")
		return
	}
	tokens, err := s.createControllerTokens(r.Context(), tx, controllerID, now)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "token_generation_failed")
		return
	}
	if err := tx.Commit(); err != nil {
		writeErr(w, http.StatusConflict, "pairing_claim_failed")
		return
	}
	var scopes []string
	_ = json.Unmarshal([]byte(scopesJSON), &scopes)
	w.Header().Set("Cache-Control", "no-store")
	s.audit(r, "controller_paired", "pairing_id", id, "controller_id", controllerID, "controller_name", name, "platform", req.Platform)
	writeJSON(w, http.StatusCreated, map[string]any{
		"relay_id":   relayID,
		"controller": map[string]any{"id": controllerID, "name": name, "platform": req.Platform, "scopes": scopes, "authorization_revision": 1},
		"tokens":     tokens,
	})
}

func (s *server) createControllerTokens(ctx context.Context, tx *sql.Tx, controllerID string, now time.Time) (controllerTokenPair, error) {
	accessID, accessSecret, err := newTokenPair("cat")
	if err != nil {
		return controllerTokenPair{}, err
	}
	refreshID, refreshSecret, err := newTokenPair("crt")
	if err != nil {
		return controllerTokenPair{}, err
	}
	generation := randomHex(16)
	accessExpires, refreshExpires := now.Add(controllerAccessTTL).Unix(), now.Add(controllerRefreshTTL).Unix()
	for _, token := range []struct {
		id, secret, kind string
		expires          int64
	}{
		{accessID, accessSecret, "access", accessExpires},
		{refreshID, refreshSecret, "refresh", refreshExpires},
	} {
		if _, err := tx.ExecContext(ctx, `INSERT INTO controller_tokens(id,controller_id,kind,secret_hash,expires_at,created_at,generation) VALUES(?,?,?,?,?,?,?)`,
			token.id, controllerID, token.kind, hmacToken(s.cfg.SessionSecret, token.id+"."+token.secret), token.expires, now.Unix(), generation); err != nil {
			return controllerTokenPair{}, err
		}
	}
	return controllerTokenPair{
		AccessToken:      accessID + "." + accessSecret,
		AccessExpiresAt:  accessExpires,
		RefreshToken:     refreshID + "." + refreshSecret,
		RefreshExpiresAt: refreshExpires,
	}, nil
}

func (s *server) createControllerAccessToken(
	ctx context.Context,
	tx *sql.Tx,
	controllerID string,
	generation string,
	now time.Time,
) (string, int64, error) {
	accessID, accessSecret, err := newTokenPair("cat")
	if err != nil {
		return "", 0, err
	}
	accessToken := accessID + "." + accessSecret
	accessExpiresAt := now.Add(controllerAccessTTL).Unix()
	_, err = tx.ExecContext(ctx, `
INSERT INTO controller_tokens(id,controller_id,kind,secret_hash,expires_at,created_at,generation)
VALUES(?,?,?,?,?,?,?)`, accessID, controllerID, "access",
		hmacToken(s.cfg.SessionSecret, accessToken), accessExpiresAt, now.Unix(), generation)
	if err != nil {
		return "", 0, err
	}
	return accessToken, accessExpiresAt, nil
}

func (s *server) handleListControllers(w http.ResponseWriter, r *http.Request) {
	rows, err := s.readerDB().QueryContext(r.Context(), `
SELECT id,name,platform,scopes_json,status,created_at,last_seen_at,revoked_at,heartbeat_at,
       public_key_sha256,paired_ip,last_ip,user_agent,
       client_json,client_updated_at,telemetry_json,telemetry_updated_at,authorization_revision
FROM controllers ORDER BY created_at DESC`)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "controller_list_failed")
		return
	}
	defer rows.Close()
	s.controllerSignalsMu.Lock()
	var signalCounts map[string]int
	if len(s.controllerSignals) > 0 {
		signalCounts = make(map[string]int, len(s.controllerSignals))
		for cid, sigs := range s.controllerSignals {
			signalCounts[cid] = len(sigs)
		}
	}
	s.controllerSignalsMu.Unlock()
	type item struct {
		AuthorizationRevision int64    `json:"authorization_revision"`
		ID                    string   `json:"id"`
		Name                  string   `json:"name"`
		Platform              string   `json:"platform"`
		Status                string   `json:"status"`
		Scopes                []string `json:"scopes"`
		CreatedAt             int64    `json:"created_at"`
		LastSeenAt            *int64   `json:"last_seen_at,omitempty"`
		RevokedAt             *int64   `json:"revoked_at,omitempty"`
		Presence              string   `json:"presence"`
		HeartbeatAt           *int64   `json:"heartbeat_at,omitempty"`
		OpenSessions          int      `json:"open_sessions"`
		// Identity and network facts observed by the relay.
		KeyFingerprint string `json:"key_fingerprint"`
		PairedIP       string `json:"paired_ip,omitempty"`
		LastIP         string `json:"last_ip,omitempty"`
		UserAgent      string `json:"user_agent,omitempty"`
		// Facts the controller reported about itself (see controller_client.go).
		Client             map[string]any `json:"client,omitempty"`
		ClientUpdatedAt    *int64         `json:"client_updated_at,omitempty"`
		Telemetry          map[string]any `json:"telemetry,omitempty"`
		TelemetryUpdatedAt *int64         `json:"telemetry_updated_at,omitempty"`
	}
	now := time.Now()
	out := []item{}
	for rows.Next() {
		var v item
		var scopes string
		var last, revoked, heartbeat, clientAt, telemetryAt sql.NullInt64
		var pairedIP, lastIP, userAgent, clientJSON, telemetryJSON sql.NullString
		if err := rows.Scan(&v.ID, &v.Name, &v.Platform, &scopes, &v.Status, &v.CreatedAt, &last, &revoked, &heartbeat,
			&v.KeyFingerprint, &pairedIP, &lastIP, &userAgent, &clientJSON, &clientAt, &telemetryJSON, &telemetryAt, &v.AuthorizationRevision); err != nil {
			writeErr(w, http.StatusInternalServerError, "controller_scan_failed")
			return
		}
		_ = json.Unmarshal([]byte(scopes), &v.Scopes)
		if last.Valid {
			v.LastSeenAt = &last.Int64
		}
		if revoked.Valid {
			v.RevokedAt = &revoked.Int64
		}
		v.PairedIP, v.LastIP, v.UserAgent = pairedIP.String, lastIP.String, userAgent.String
		if clientJSON.Valid && clientJSON.String != "" {
			_ = json.Unmarshal([]byte(clientJSON.String), &v.Client)
		}
		if clientAt.Valid {
			v.ClientUpdatedAt = &clientAt.Int64
		}
		if telemetryJSON.Valid && telemetryJSON.String != "" {
			_ = json.Unmarshal([]byte(telemetryJSON.String), &v.Telemetry)
		}
		if telemetryAt.Valid {
			v.TelemetryUpdatedAt = &telemetryAt.Int64
		}
		v.Presence = controllerPresence(v.Status, heartbeat, now)
		if heartbeat.Valid {
			v.HeartbeatAt = &heartbeat.Int64
		}
		if v.Status == "active" {
			v.OpenSessions = signalCounts[v.ID]
		}
		out = append(out, v)
	}
	if rows.Err() != nil {
		writeErr(w, http.StatusInternalServerError, "controller_list_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"controllers": out})
}

func (s *server) handleRenameController(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Name string `json:"name"`
	}
	if readStrictJSON(r, &req) != nil || strings.TrimSpace(req.Name) == "" {
		writeErr(w, http.StatusBadRequest, "invalid_name")
		return
	}
	name := normalizeControllerName(req.Name)
	res, err := s.db.ExecContext(r.Context(), `UPDATE controllers SET name=? WHERE id=?`, name, r.PathValue("id"))
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "controller_rename_failed")
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		writeErr(w, http.StatusNotFound, "controller_not_found")
		return
	}
	s.audit(r, "controller_renamed", "controller_id", r.PathValue("id"))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "name": name})
}

func (s *server) handleRevokeController(w http.ResponseWriter, r *http.Request) {
	s.revokeController(w, r, r.PathValue("id"), "controller_revoked")
}

// handleDeleteController removes a controller from history. Only a revoked
// controller qualifies: revocation is the security action (it cancels tokens and
// live sessions), deletion is bookkeeping, and forcing the order keeps a live
// phone from disappearing in one click. Tokens and nonces cascade; audit rows
// keep their snapshot of the name.
func (s *server) handleDeleteController(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "controller_delete_failed")
		return
	}
	defer tx.Rollback()
	var name, platform, status string
	if err := tx.QueryRowContext(r.Context(), `SELECT name,platform,status FROM controllers WHERE id=?`, id).Scan(&name, &platform, &status); err != nil {
		writeErr(w, http.StatusNotFound, "controller_not_found")
		return
	}
	if status != "revoked" {
		writeErr(w, http.StatusConflict, "controller_active")
		return
	}
	if _, err := tx.ExecContext(r.Context(), `DELETE FROM controllers WHERE id=? AND status='revoked'`, id); err != nil {
		writeErr(w, http.StatusInternalServerError, "controller_delete_failed")
		return
	}
	if err := tx.Commit(); err != nil {
		writeErr(w, http.StatusInternalServerError, "controller_delete_failed")
		return
	}
	s.controllerKeys.delete(id)
	s.audit(r, "controller_deleted", "controller_id", id, "controller_name", name, "platform", platform)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

// handleClearControllerHistory deletes every revoked controller at once.
func (s *server) handleClearControllerHistory(w http.ResponseWriter, r *http.Request) {
	res, err := s.db.ExecContext(r.Context(), `DELETE FROM controllers WHERE status='revoked'`)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "controller_delete_failed")
		return
	}
	n, _ := res.RowsAffected()
	s.audit(r, "controller_history_cleared", "deleted", n)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deleted": n})
}

func (s *server) handleRevokeCurrentController(w http.ResponseWriter, r *http.Request) {
	principal, ok := controllerFromContext(r.Context())
	if !ok {
		writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
		return
	}
	// The target comes only from the verified identity, never a client-supplied ID.
	s.revokeController(w, r, principal.ControllerID, "controller_self_revoked")
}

func (s *server) revokeController(w http.ResponseWriter, r *http.Request, id, event string) {
	s.controllerGrantsMu.Lock()
	now := time.Now().Unix()
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusInternalServerError, "controller_revoke_failed")
		return
	}
	committed := false
	defer func() {
		if !committed {
			_ = tx.Rollback()
		}
	}()
	res, err := tx.ExecContext(r.Context(), `UPDATE controllers SET status='revoked',revoked_at=?,authorization_revision=authorization_revision+1 WHERE id=? AND status='active'`, now, id)
	if err != nil {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusInternalServerError, "controller_revoke_failed")
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusNotFound, "controller_not_found")
		return
	}
	if _, err = tx.ExecContext(r.Context(), `UPDATE controller_tokens SET revoked_at=? WHERE controller_id=? AND revoked_at IS NULL`, now, id); err != nil {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusInternalServerError, "controller_revoke_failed")
		return
	}
	if err = tx.Commit(); err != nil {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusInternalServerError, "controller_revoke_failed")
		return
	}
	committed = true
	s.controllerKeys.delete(id)
	closing := s.closeControllerSignals(id)
	s.controllerGrantsMu.Unlock()
	confirmed := waitSignalConnections(closing)
	s.audit(r, event, "controller_id", id)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "disconnect_confirmed": confirmed})
}
