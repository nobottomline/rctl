package relay

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"
)

// auditLogCap bounds the audit_log table; older rows are pruned past this. Kept
// generous so history survives — 20k rows is months of events yet still a few MB
// of SQLite, and the UI virtualizes the list so render cost is independent of it.
const auditLogCap = 20000

// auditActor is the "who" of an audit row, captured at write time. Admin actors
// carry the browser fingerprint the admin SPA sends on every request so the feed
// can label them after the session is gone; controller actors carry the name the
// controller had at that moment so deleting it from history keeps the label.
type auditActor struct {
	Kind  string // admin | controller | device | system
	ID    string
	Label string
	UA    string
	Hints string
	Touch any // int or nil
}

func (s *server) audit(r *http.Request, event string, args ...any) {
	s.auditAs(r, s.actorFor(r, args), event, args...)
}

// auditAs records an event on behalf of an explicit actor. Handlers that know the
// principal before the request context does (pairing claim) use it directly.
func (s *server) auditAs(r *http.Request, actor auditActor, event string, args ...any) {
	ip := s.clientIP(r)
	// Only a session withAdmin verified is recorded; an attached cookie proves
	// nothing on routes that authenticate some other principal.
	sessionID := ""
	if verified, ok := adminSessionFromContext(r.Context()); ok && actor.Kind == "admin" && actor.ID == verified {
		sessionID = verified
	}
	if s.log != nil {
		fields := []any{
			"event", event,
			"remote", ip,
			"method", r.Method,
			"path", r.URL.Path,
		}
		if actor.Kind != "" {
			fields = append(fields, "actor_kind", actor.Kind, "actor_id", actor.ID)
		}
		fields = append(fields, args...)
		s.log.Info("audit", fields...)
	}
	s.persistAudit(event, ip, sessionID, r.Method, r.URL.Path, actor, args...)
}

// actorFor resolves the acting principal: a principal the route middleware
// verified (guest, admin session, controller) wins, then explicit ids in the
// event fields (a controller finishing a pairing claim, a device on its own
// socket). Event fields never override a verified principal: a controller that
// revokes an admin session names that session in its fields.
func (s *server) actorFor(r *http.Request, args []any) auditActor {
	if p, ok := guestFromContext(r.Context()); ok {
		return auditActor{Kind: "guest", ID: p.SessionID, Label: p.Label}
	}
	if sessionID, ok := adminSessionFromContext(r.Context()); ok {
		return adminActor(r, sessionID)
	}
	if principal, ok := controllerFromContext(r.Context()); ok {
		return auditActor{Kind: "controller", ID: principal.ControllerID, Label: principal.Name}
	}
	var sessionID, controllerID, controllerName, deviceID string
	for i := 0; i+1 < len(args); i += 2 {
		key, ok := args[i].(string)
		if !ok {
			continue
		}
		val, ok := args[i+1].(string)
		if !ok {
			continue
		}
		switch key {
		case "session_id":
			sessionID = val
		case "controller_id":
			controllerID = val
		case "controller_name":
			controllerName = val
		case "device_id":
			deviceID = val
		}
	}
	// Login has no cookie yet; the handler names the session it just created.
	if strings.HasPrefix(sessionID, "sess_") {
		return adminActor(r, sessionID)
	}
	if controllerID != "" {
		return auditActor{Kind: "controller", ID: controllerID, Label: controllerName}
	}
	if deviceID != "" {
		return auditActor{Kind: "device", ID: deviceID}
	}
	return auditActor{}
}

func adminActor(r *http.Request, sessionID string) auditActor {
	ua := r.UserAgent()
	if len(ua) > 200 {
		ua = ua[:200]
	}
	hints := r.Header.Get("Sec-Ch-Ua")
	if len(hints) > 256 {
		hints = hints[:256]
	}
	return auditActor{Kind: "admin", ID: sessionID, UA: ua, Hints: hints, Touch: touchHeader(r)}
}

// persistAudit records the event in the audit_log table so the admin UI can show
// an activity history. Best-effort: a failure here must never break a handler.
func (s *server) persistAudit(event, ip, sessionID, method, path string, actor auditActor, args ...any) {
	if s.db == nil {
		return
	}
	detail := ""
	if len(args) > 1 {
		kv := make(map[string]any, len(args)/2)
		for i := 0; i+1 < len(args); i += 2 {
			if key, ok := args[i].(string); ok {
				kv[key] = args[i+1]
			}
		}
		if len(kv) > 0 {
			if b, err := json.Marshal(kv); err == nil {
				detail = string(b)
			}
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	stmt, err := s.cachedStmt(s.db, stmtAuditInsert, `
INSERT INTO audit_log (ts, event, ip, session_id, method, path, detail, actor_kind, actor_id, actor_label, actor_ua, actor_hints, actor_touch)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if err != nil {
		if s.log != nil {
			s.log.Warn("audit persist failed", "error", err)
		}
		return
	}
	res, err := stmt.ExecContext(ctx,
		time.Now().Unix(), event, ip, sessionID, method, path, detail,
		nullIfEmpty(actor.Kind), nullIfEmpty(actor.ID), nullIfEmpty(actor.Label),
		nullIfEmpty(actor.UA), nullIfEmpty(actor.Hints), actor.Touch)
	if err != nil {
		if s.log != nil {
			s.log.Warn("audit persist failed", "error", err)
		}
		return
	}
	// Keep the table bounded; skip the prune query entirely until the row ID
	// crosses the cap, and use a direct PK range delete without a subquery.
	if lastID, err := res.LastInsertId(); err == nil && lastID > auditLogCap {
		if trimStmt, err := s.cachedStmt(s.db, stmtAuditTrim, `DELETE FROM audit_log WHERE id <= ?`); err == nil {
			_, _ = trimStmt.ExecContext(ctx, lastID-auditLogCap)
		}
	}
}

// auditSystem records an event the relay performed on its own (retention, startup
// housekeeping): no request, no session, actor "system".
func (s *server) auditSystem(event string, args ...any) {
	if s.log != nil {
		s.log.Info("audit", append([]any{"event", event, "actor_kind", "system"}, args...)...)
	}
	s.persistAudit(event, "", "", "", "", auditActor{Kind: "system", ID: "relay"}, args...)
}

func nullIfEmpty(v string) any {
	if v == "" {
		return nil
	}
	return v
}
