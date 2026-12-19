package relay

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
)

// The revision is a compare-and-swap token, not a credential. All grant changes
// close existing sessions; channels are never promoted in place.
func (s *server) handleUpdateControllerPermissions(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Scopes           []string `json:"scopes"`
		ExpectedRevision int64    `json:"expected_revision"`
	}
	if readStrictJSON(r, &req) != nil || req.ExpectedRevision < 1 || req.ExpectedRevision >= 9007199254740991 {
		writeErr(w, http.StatusBadRequest, "invalid_permissions_request")
		return
	}
	scopes, err := normalizeControllerScopes(req.Scopes)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_scopes")
		return
	}
	id := r.PathValue("id")
	s.controllerGrantsMu.Lock()
	var status, previous string
	var revision int64
	err = s.db.QueryRowContext(r.Context(), `SELECT status,scopes_json,authorization_revision FROM controllers WHERE id=?`, id).Scan(&status, &previous, &revision)
	if errors.Is(err, sql.ErrNoRows) {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusNotFound, "controller_not_found")
		return
	}
	if err != nil {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusInternalServerError, "controller_permissions_failed")
		return
	}
	if status != "active" {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusConflict, "controller_revoked")
		return
	}
	if revision != req.ExpectedRevision {
		s.controllerGrantsMu.Unlock()
		writeErr(w, http.StatusConflict, "controller_permissions_changed")
		return
	}
	encoded, _ := json.Marshal(scopes)
	var oldScopes []string
	if err := json.Unmarshal([]byte(previous), &oldScopes); err != nil {
		// Without a readable grant a controller cannot prove it keeps
		// relay.admin membership; the browser may still overwrite the record.
		if _, browser := adminSessionFromContext(r.Context()); !browser {
			s.controllerGrantsMu.Unlock()
			writeErr(w, http.StatusInternalServerError, "controller_scopes_unreadable")
			return
		}
		oldScopes = nil
	}
	normalizedOld, err := normalizeControllerScopes(oldScopes)
	if err != nil {
		// Keep the stored list in the audit trail rather than recording null.
		normalizedOld = oldScopes
	}
	oldJSON, _ := json.Marshal(normalizedOld)
	// Checked after the revision so a stale editor reloads instead of being
	// told it touched a membership it never saw change. Membership comes from
	// the stored list itself: normalization drops a list holding a scope this
	// build does not know, which must not read as "not an administrator".
	if containsRelayAdmin(oldScopes) != containsRelayAdmin(scopes) {
		if _, browser := adminSessionFromContext(r.Context()); !browser {
			s.controllerGrantsMu.Unlock()
			requireBrowserForRelayAdmin(w, r)
			return
		}
	}
	changed := string(oldJSON) != string(encoded)
	var closing []*signalConnection
	if changed {
		res, err := s.db.ExecContext(r.Context(), `UPDATE controllers SET scopes_json=?,authorization_revision=authorization_revision+1 WHERE id=? AND status='active' AND authorization_revision=?`, string(encoded), id, revision)
		if err != nil {
			s.controllerGrantsMu.Unlock()
			writeErr(w, http.StatusInternalServerError, "controller_permissions_failed")
			return
		}
		if n, _ := res.RowsAffected(); n != 1 {
			s.controllerGrantsMu.Unlock()
			writeErr(w, http.StatusConflict, "controller_permissions_changed")
			return
		}
		revision++
		closing = s.closeControllerSignals(id)
	}
	s.controllerGrantsMu.Unlock()
	// The grant is already denied at the relay; this reports whether every
	// device has also retired the controller's existing sessions.
	confirmed := waitSignalConnections(closing)
	if changed {
		s.audit(r, "controller_permissions_changed", "controller_id", id, "previous_scopes", normalizedOld, "scopes", scopes, "authorization_revision", revision)
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "scopes": scopes, "authorization_revision": revision, "changed": changed, "disconnect_confirmed": confirmed})
}

func (s *server) controllerGrantCurrent(ctx context.Context, id string, revision int64) bool {
	var current int64
	var status string
	stmt, err := s.cachedStmt(s.readerDB(), stmtControllerGrantCurrent, `SELECT authorization_revision,status FROM controllers WHERE id=?`)
	if err != nil {
		return false
	}
	err = stmt.QueryRowContext(ctx, id).Scan(&current, &status)
	return err == nil && status == "active" && revision > 0 && current == revision
}
