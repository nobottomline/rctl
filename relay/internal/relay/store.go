package relay

import (
	"context"
	"database/sql"
	"runtime"
	"strings"
)

type stmtID int

const (
	stmtValidSessionSelect stmtID = iota
	stmtValidSessionUpdate
	stmtDeviceApproved
	stmtDeviceBySecret
	stmtControllerAuthSelect
	stmtControllerNonceInsert
	stmtControllerNoncePrune
	stmtControllerNonceDeleteExpired
	stmtControllerLastSeenUpdate
	stmtAuditInsert
	stmtAuditTrim
	stmtGuestAuthSelect
	stmtGuestGrantCurrent
	stmtControllerGrantCurrent
	stmtCount
)

type cachedStmt struct {
	db   *sql.DB
	stmt *sql.Stmt
}

func (s *server) cachedStmt(db *sql.DB, id stmtID, query string) (*sql.Stmt, error) {
	if e := s.stmts[id].Load(); e != nil && e.db == db {
		return e.stmt, nil
	}
	s.stmtMu.Lock()
	defer s.stmtMu.Unlock()
	if e := s.stmts[id].Load(); e != nil && e.db == db {
		return e.stmt, nil
	}
	st, err := db.Prepare(query)
	if err != nil {
		return nil, err
	}
	if prev := s.stmts[id].Swap(&cachedStmt{db: db, stmt: st}); prev != nil {
		_ = prev.stmt.Close()
	}
	return st, nil
}

func (s *server) closePreparedStmts() {
	s.stmtMu.Lock()
	defer s.stmtMu.Unlock()
	for i := range s.stmts {
		if prev := s.stmts[i].Swap(nil); prev != nil {
			_ = prev.stmt.Close()
		}
	}
}

func escapeSQLiteURIPath(path string) string {
	r := strings.NewReplacer("%", "%25", "?", "%3F", "#", "%23")
	return r.Replace(path)
}

// openRelayDB opens a serialized writer pool (MaxOpenConns=1, avoiding SQLite
// SQLITE_BUSY write-upgrade contention) and, for file-backed databases, a
// concurrent read-only WAL pool so read-heavy paths (session auth, device
// checks, controller auth, admin queries) never queue behind writes.
func openRelayDB(path string) (writeDB, readDB *sql.DB, err error) {
	if path == ":memory:" || strings.HasPrefix(path, "file:") {
		writeDB, err = sql.Open("sqlite", path)
		if err != nil {
			return nil, nil, err
		}
		writeDB.SetMaxOpenConns(1)
		writeDB.SetMaxIdleConns(1)
		writeDB.SetConnMaxLifetime(0)
		return writeDB, nil, nil
	}

	escaped := escapeSQLiteURIPath(path)
	writeDSN := "file:" + escaped +
		"?_pragma=busy_timeout(5000)" +
		"&_pragma=journal_mode(WAL)" +
		"&_pragma=synchronous(NORMAL)" +
		"&_pragma=foreign_keys(1)" +
		"&_pragma=temp_store(MEMORY)" +
		"&_pragma=cache_size(-16000)"
	writeDB, err = sql.Open("sqlite", writeDSN)
	if err != nil {
		return nil, nil, err
	}
	writeDB.SetMaxOpenConns(1)
	writeDB.SetMaxIdleConns(1)
	writeDB.SetConnMaxLifetime(0)
	// Ensure the file exists and WAL mode is active before opening readers.
	if err = writeDB.Ping(); err != nil {
		_ = writeDB.Close()
		return nil, nil, err
	}

	readDSN := "file:" + escaped +
		"?_pragma=busy_timeout(5000)" +
		"&_pragma=query_only(1)" +
		"&_pragma=temp_store(MEMORY)" +
		"&_pragma=cache_size(-8000)"
	readDB, err = sql.Open("sqlite", readDSN)
	if err != nil {
		_ = writeDB.Close()
		return nil, nil, err
	}
	readers := max(4, runtime.NumCPU())
	readDB.SetMaxOpenConns(readers)
	readDB.SetMaxIdleConns(readers)
	readDB.SetConnMaxLifetime(0)
	if err = readDB.Ping(); err != nil {
		_ = readDB.Close()
		_ = writeDB.Close()
		return nil, nil, err
	}
	return writeDB, readDB, nil
}

func (s *server) migrate(ctx context.Context) error {
	_, err := s.db.ExecContext(ctx, `
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA busy_timeout=5000;
PRAGMA foreign_keys=ON;
PRAGMA temp_store=MEMORY;
PRAGMA cache_size=-16000;

CREATE TABLE IF NOT EXISTS devices (
	id TEXT PRIMARY KEY,
	name TEXT NOT NULL,
	status TEXT NOT NULL CHECK(status IN ('pending','approved','revoked')),
	device_secret_hash TEXT,
	enroll_token_hash TEXT,
	created_at INTEGER NOT NULL,
	updated_at INTEGER NOT NULL,
	last_seen_at INTEGER,
	approved_at INTEGER,
	revoked_at INTEGER
);

CREATE TABLE IF NOT EXISTS enrollments (
	id TEXT PRIMARY KEY,
	token_hash TEXT NOT NULL UNIQUE,
	expires_at INTEGER NOT NULL,
	used_at INTEGER,
	created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sessions (
	id TEXT PRIMARY KEY,
	secret_hash TEXT NOT NULL,
	expires_at INTEGER NOT NULL,
	created_at INTEGER NOT NULL,
	last_seen_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS audit_log (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	ts INTEGER NOT NULL,
	event TEXT NOT NULL,
	ip TEXT,
	method TEXT,
	path TEXT,
	detail TEXT
);

CREATE TABLE IF NOT EXISTS guest_grants (
 id TEXT PRIMARY KEY,
 device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
 label TEXT NOT NULL,
 permissions_json TEXT NOT NULL,
 authorization_revision INTEGER NOT NULL DEFAULT 1,
 expires_at INTEGER NOT NULL,
 created_at INTEGER NOT NULL,
 revoked_at INTEGER,
 invitation_hash TEXT NOT NULL,
 claim_deadline INTEGER NOT NULL,
 claimed_at INTEGER,
 claim_binding_hash TEXT,
 recovery_deadline INTEGER,
 acknowledged INTEGER NOT NULL DEFAULT 0,
 allow_direct INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS guest_sessions (
 id TEXT PRIMARY KEY,
 grant_id TEXT NOT NULL REFERENCES guest_grants(id) ON DELETE CASCADE,
 secret_hash TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 ended_at INTEGER,
 UNIQUE(grant_id)
);
CREATE TABLE IF NOT EXISTS guest_claims (
 id TEXT PRIMARY KEY,
 secret_hash TEXT NOT NULL,
 expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_guest_grants_expiry ON guest_grants(expires_at);
CREATE INDEX IF NOT EXISTS idx_guest_sessions_grant ON guest_sessions(grant_id);

CREATE TABLE IF NOT EXISTS relay_metadata (
	key TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS controller_pairings (
	id TEXT PRIMARY KEY,
	secret_hash TEXT NOT NULL UNIQUE,
	name TEXT NOT NULL,
	scopes_json TEXT NOT NULL,
	expires_at INTEGER NOT NULL,
	used_at INTEGER,
	revoked_at INTEGER,
	created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS controllers (
	id TEXT PRIMARY KEY,
	name TEXT NOT NULL,
	platform TEXT NOT NULL CHECK(platform IN ('ios','android')),
	public_key_der BLOB NOT NULL,
	public_key_sha256 TEXT NOT NULL UNIQUE,
	scopes_json TEXT NOT NULL,
	status TEXT NOT NULL CHECK(status IN ('active','revoked')),
	created_at INTEGER NOT NULL,
	last_seen_at INTEGER,
	revoked_at INTEGER
);

CREATE TABLE IF NOT EXISTS controller_tokens (
	id TEXT PRIMARY KEY,
	controller_id TEXT NOT NULL REFERENCES controllers(id) ON DELETE CASCADE,
	kind TEXT NOT NULL CHECK(kind IN ('access','refresh')),
	secret_hash TEXT NOT NULL,
	expires_at INTEGER NOT NULL,
	created_at INTEGER NOT NULL,
	generation TEXT NOT NULL,
	revoked_at INTEGER
);

CREATE TABLE IF NOT EXISTS controller_nonces (
	controller_id TEXT NOT NULL REFERENCES controllers(id) ON DELETE CASCADE,
	nonce TEXT NOT NULL,
	expires_at INTEGER NOT NULL,
	PRIMARY KEY(controller_id, nonce)
);

CREATE INDEX IF NOT EXISTS idx_devices_status ON devices(status);
CREATE INDEX IF NOT EXISTS idx_enrollments_token_hash ON enrollments(token_hash);
CREATE INDEX IF NOT EXISTS idx_sessions_secret_hash ON sessions(secret_hash);
CREATE INDEX IF NOT EXISTS idx_audit_log_ts ON audit_log(ts);
CREATE INDEX IF NOT EXISTS idx_controller_pairings_expiry ON controller_pairings(expires_at);
CREATE INDEX IF NOT EXISTS idx_controller_tokens_controller ON controller_tokens(controller_id, kind);
CREATE INDEX IF NOT EXISTS idx_controller_tokens_expiry ON controller_tokens(expires_at);
CREATE INDEX IF NOT EXISTS idx_controller_nonces_expiry ON controller_nonces(expires_at);
`)
	if err != nil {
		return err
	}
	// Additive column migrations (idempotent: ignore "duplicate column" so this
	// runs cleanly on both fresh and existing databases).
	for _, stmt := range []string{
		`ALTER TABLE enrollments ADD COLUMN label TEXT`,
		`ALTER TABLE enrollments ADD COLUMN revoked_at INTEGER`,
		`ALTER TABLE sessions ADD COLUMN ip TEXT`,
		`ALTER TABLE sessions ADD COLUMN user_agent TEXT`,
		`ALTER TABLE sessions ADD COLUMN client_hints TEXT`,
		// navigator.maxTouchPoints (X-RCTL-Touch) — iPadOS Safari sends a macOS
		// User-Agent, so touch capability is the only signal that tells an iPad apart.
		`ALTER TABLE sessions ADD COLUMN touch_points INTEGER`,
		`ALTER TABLE audit_log ADD COLUMN session_id TEXT`,
		`ALTER TABLE devices ADD COLUMN daemon_version TEXT`,
		`ALTER TABLE devices ADD COLUMN browser_version TEXT`,
		`ALTER TABLE devices ADD COLUMN protocol_major INTEGER`,
		`ALTER TABLE devices ADD COLUMN protocol_minor INTEGER`,
		`ALTER TABLE devices ADD COLUMN capabilities_json TEXT`,
		`ALTER TABLE devices ADD COLUMN compatibility_error TEXT`,
		`ALTER TABLE controllers ADD COLUMN heartbeat_at INTEGER`,
		`ALTER TABLE controllers ADD COLUMN authorization_revision INTEGER NOT NULL DEFAULT 1`,
		// Controller self-reported profile (static facts sent once per change) and
		// telemetry (dynamic facts carried by the presence heartbeat), plus the
		// network metadata the relay observes itself.
		`ALTER TABLE controllers ADD COLUMN client_json TEXT`,
		`ALTER TABLE controllers ADD COLUMN client_updated_at INTEGER`,
		`ALTER TABLE controllers ADD COLUMN telemetry_json TEXT`,
		`ALTER TABLE controllers ADD COLUMN telemetry_updated_at INTEGER`,
		`ALTER TABLE controllers ADD COLUMN paired_ip TEXT`,
		`ALTER TABLE controllers ADD COLUMN last_ip TEXT`,
		`ALTER TABLE controllers ADD COLUMN user_agent TEXT`,
		// Audit actor snapshot: who performed the event, captured at write time so
		// the activity feed keeps a readable label after the session expires or the
		// controller is deleted from history.
		`ALTER TABLE audit_log ADD COLUMN actor_kind TEXT`,
		`ALTER TABLE audit_log ADD COLUMN actor_id TEXT`,
		`ALTER TABLE audit_log ADD COLUMN actor_label TEXT`,
		`ALTER TABLE audit_log ADD COLUMN actor_ua TEXT`,
		`ALTER TABLE audit_log ADD COLUMN actor_hints TEXT`,
		`ALTER TABLE audit_log ADD COLUMN actor_touch INTEGER`,
	} {
		if _, e := s.db.ExecContext(ctx, stmt); e != nil &&
			!strings.Contains(e.Error(), "duplicate column") {
			return e
		}
	}
	for _, idx := range []string{
		`CREATE INDEX IF NOT EXISTS idx_audit_log_actor ON audit_log(actor_id)`,
		`CREATE INDEX IF NOT EXISTS idx_audit_log_missing_actor ON audit_log(id) WHERE actor_kind IS NULL`,
		`CREATE INDEX IF NOT EXISTS idx_devices_secret_status ON devices(device_secret_hash, status, id) WHERE device_secret_hash IS NOT NULL`,
		`CREATE INDEX IF NOT EXISTS idx_sessions_expires_at ON sessions(expires_at)`,
		`CREATE INDEX IF NOT EXISTS idx_enrollments_revoked_at ON enrollments(revoked_at) WHERE revoked_at IS NOT NULL`,
		`CREATE INDEX IF NOT EXISTS idx_enrollments_used_at ON enrollments(used_at) WHERE used_at IS NOT NULL`,
		`CREATE INDEX IF NOT EXISTS idx_enrollments_active_expires ON enrollments(expires_at) WHERE revoked_at IS NULL AND used_at IS NULL`,
		`CREATE INDEX IF NOT EXISTS idx_controllers_revoked_at ON controllers(revoked_at) WHERE status='revoked' AND revoked_at IS NOT NULL`,
		`CREATE INDEX IF NOT EXISTS idx_guest_grants_device ON guest_grants(device_id)`,
		`CREATE INDEX IF NOT EXISTS idx_guest_grants_active_expiry ON guest_grants(expires_at) WHERE revoked_at IS NULL`,
		`CREATE INDEX IF NOT EXISTS idx_guest_grants_revoked_at ON guest_grants(revoked_at) WHERE revoked_at IS NOT NULL`,
		`CREATE INDEX IF NOT EXISTS idx_guest_grants_unclaimed_deadline ON guest_grants(claim_deadline) WHERE claimed_at IS NULL`,
		`CREATE INDEX IF NOT EXISTS idx_guest_sessions_ended_at ON guest_sessions(ended_at, grant_id) WHERE ended_at IS NOT NULL`,
		`CREATE INDEX IF NOT EXISTS idx_guest_claims_expiry ON guest_claims(expires_at)`,
	} {
		if _, err := s.db.ExecContext(ctx, idx); err != nil {
			return err
		}
	}
	return s.backfillAuditActors(ctx)
}

// backfillAuditActors attributes audit rows written before the actor columns
// existed. Idempotent: every statement only touches rows still lacking an actor,
// so a steady-state start is a handful of indexed no-op scans. Best-effort by
// design: the feed degrades to unlabeled rows, never to a failed start.
func (s *server) backfillAuditActors(ctx context.Context) error {
	for _, stmt := range []string{
		`UPDATE audit_log SET actor_kind='admin', actor_id=session_id
		 WHERE actor_kind IS NULL AND session_id IS NOT NULL AND session_id<>''`,
		`UPDATE audit_log SET
		   actor_ua=(SELECT user_agent FROM sessions s WHERE s.id=audit_log.actor_id),
		   actor_hints=(SELECT client_hints FROM sessions s WHERE s.id=audit_log.actor_id),
		   actor_touch=(SELECT touch_points FROM sessions s WHERE s.id=audit_log.actor_id)
		 WHERE actor_kind='admin' AND actor_ua IS NULL
		   AND EXISTS(SELECT 1 FROM sessions s WHERE s.id=audit_log.actor_id)`,
		`UPDATE audit_log SET actor_kind='controller', actor_id=json_extract(detail,'$.controller_id')
		 WHERE actor_kind IS NULL AND detail IS NOT NULL AND json_valid(detail)
		   AND event IN ('controller_paired','controller_access_refreshed','controller_self_revoked','webrtc_signal_open')
		   AND json_extract(detail,'$.controller_id') IS NOT NULL`,
		`UPDATE audit_log SET actor_label=(SELECT name FROM controllers c WHERE c.id=audit_log.actor_id)
		 WHERE actor_kind='controller' AND actor_label IS NULL
		   AND EXISTS(SELECT 1 FROM controllers c WHERE c.id=audit_log.actor_id)`,
		`UPDATE audit_log SET actor_kind='device', actor_id=json_extract(detail,'$.device_id')
		 WHERE actor_kind IS NULL AND detail IS NOT NULL AND json_valid(detail)
		   AND event LIKE 'device\_%' ESCAPE '\'
		   AND json_extract(detail,'$.device_id') IS NOT NULL`,
	} {
		if _, err := s.db.ExecContext(ctx, stmt); err != nil {
			return err
		}
	}
	return nil
}
