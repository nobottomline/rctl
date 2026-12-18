package relay

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/x509"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	controllerClockSkew     = 90 * time.Second
	controllerNonceLifetime = 3 * time.Minute
	controllerProofBodyMax  = 1 << 20
	maxControllerKeyCache   = 256
	controllerNoncePruneSec = 30
)

// base64.RawURLEncoding.EncodeToString(sha256.Sum256(nil)[:])
const emptyBodySHA256B64 = "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU"

type cachedControllerKey struct {
	der        []byte
	key        *ecdsa.PublicKey
	scopesJSON string
	scopes     map[string]struct{}
}

type controllerKeyCache struct {
	mu      sync.RWMutex
	entries map[string]cachedControllerKey
}

func (c *controllerKeyCache) lookupOrParse(controllerID string, der []byte, scopesJSON string) (*ecdsa.PublicKey, map[string]struct{}, error) {
	c.mu.RLock()
	entry, ok := c.entries[controllerID]
	c.mu.RUnlock()
	if ok && bytes.Equal(entry.der, der) {
		if entry.scopesJSON == scopesJSON {
			return entry.key, entry.scopes, nil
		}
		scopes, err := parseScopeSet(scopesJSON)
		if err != nil {
			return nil, nil, err
		}
		c.mu.Lock()
		if cur, still := c.entries[controllerID]; still && bytes.Equal(cur.der, der) {
			cur.scopesJSON = scopesJSON
			cur.scopes = scopes
			c.entries[controllerID] = cur
		}
		c.mu.Unlock()
		return entry.key, scopes, nil
	}

	parsed, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return nil, nil, err
	}
	publicKey, ok := parsed.(*ecdsa.PublicKey)
	if !ok {
		return nil, nil, errors.New("invalid controller key")
	}
	scopes, err := parseScopeSet(scopesJSON)
	if err != nil {
		return nil, nil, err
	}
	derCopy := append([]byte(nil), der...)
	c.mu.Lock()
	if c.entries == nil {
		c.entries = make(map[string]cachedControllerKey, 16)
	} else if len(c.entries) >= maxControllerKeyCache {
		if _, exists := c.entries[controllerID]; !exists {
			for evictID := range c.entries {
				delete(c.entries, evictID)
				break
			}
		}
	}
	c.entries[controllerID] = cachedControllerKey{
		der:        derCopy,
		key:        publicKey,
		scopesJSON: scopesJSON,
		scopes:     scopes,
	}
	c.mu.Unlock()
	return publicKey, scopes, nil
}

func (c *controllerKeyCache) delete(controllerID string) {
	c.mu.Lock()
	delete(c.entries, controllerID)
	c.mu.Unlock()
}

func parseScopeSet(scopesJSON string) (map[string]struct{}, error) {
	var scopes []string
	if json.Unmarshal([]byte(scopesJSON), &scopes) != nil {
		return nil, errors.New("invalid stored scopes")
	}
	set := make(map[string]struct{}, len(scopes))
	for _, scope := range scopes {
		set[scope] = struct{}{}
	}
	return set, nil
}

type controllerPrincipal struct {
	AuthorizationRevision int64
	ControllerID          string
	TokenID               string
	TokenExpires          int64
	Generation            string
	Name                  string
	Platform              string
	Scopes                map[string]struct{}
}

type controllerContextKey struct{}

func controllerFromContext(ctx context.Context) (controllerPrincipal, bool) {
	principal, ok := ctx.Value(controllerContextKey{}).(controllerPrincipal)
	return principal, ok
}

func (s *server) withControllerToken(kind string, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		principal, err := s.authenticateControllerRequest(r, kind, time.Now())
		if err != nil {
			writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
			return
		}
		next(w, r.WithContext(context.WithValue(r.Context(), controllerContextKey{}, principal)))
	}
}

func (s *server) withControllerScope(scope string, next http.HandlerFunc) http.HandlerFunc {
	return s.withControllerToken("access", func(w http.ResponseWriter, r *http.Request) {
		principal, ok := controllerFromContext(r.Context())
		if !ok {
			writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
			return
		}
		if _, ok := principal.Scopes[scope]; !ok {
			writeErr(w, http.StatusForbidden, "insufficient_scope")
			return
		}
		next(w, r)
	})
}

func (s *server) authenticateControllerRequest(r *http.Request, kind string, now time.Time) (controllerPrincipal, error) {
	token := bearerToken(r)
	tokenID, tokenSecret, ok := strings.Cut(token, ".")
	if !ok || tokenID == "" || tokenSecret == "" || len(token) > 256 {
		return controllerPrincipal{}, errors.New("invalid bearer token")
	}
	wantPrefix := "cat_"
	if kind == "refresh" {
		wantPrefix = "crt_"
	}
	if !strings.HasPrefix(tokenID, wantPrefix) {
		return controllerPrincipal{}, errors.New("wrong token kind")
	}

	nowUnix := now.Unix()
	var principal controllerPrincipal
	var secretHash, storedKind, scopesJSON, status string
	var publicKeyDER []byte
	var expiresAt int64
	var lastSeenAt sql.NullInt64
	selectStmt, err := s.cachedStmt(s.readerDB(), stmtControllerAuthSelect, `
SELECT t.secret_hash,t.kind,t.expires_at,t.generation,c.id,c.name,c.platform,c.public_key_der,c.scopes_json,c.status,c.authorization_revision,c.last_seen_at
FROM controller_tokens t JOIN controllers c ON c.id=t.controller_id
WHERE t.id=? AND t.revoked_at IS NULL AND c.status='active'`)
	if err != nil {
		return controllerPrincipal{}, errors.New("invalid token")
	}
	err = selectStmt.QueryRowContext(r.Context(), tokenID).Scan(
		&secretHash, &storedKind, &expiresAt, &principal.Generation, &principal.ControllerID,
		&principal.Name, &principal.Platform, &publicKeyDER, &scopesJSON, &status, &principal.AuthorizationRevision, &lastSeenAt)
	if err != nil || storedKind != kind || status != "active" || expiresAt < nowUnix ||
		!hmacTokenMatch(secretHash, s.cfg.SessionSecret, token) {
		return controllerPrincipal{}, errors.New("invalid token")
	}
	principal.TokenID = tokenID
	principal.TokenExpires = expiresAt

	tsHeader := r.Header.Get("X-RCTL-Timestamp")
	timestamp, err := strconv.ParseInt(tsHeader, 10, 64)
	if err != nil || absDuration(now.Sub(time.Unix(timestamp, 0))) > controllerClockSkew {
		return controllerPrincipal{}, errors.New("invalid timestamp")
	}
	nonce := r.Header.Get("X-RCTL-Nonce")
	if len(nonce) == 0 || len(nonce) > 64 {
		return controllerPrincipal{}, errors.New("invalid nonce")
	}
	var nonceRaw [64]byte
	var nonceBuf [48]byte
	nonceLen, err := base64.RawURLEncoding.Decode(nonceBuf[:], nonceRaw[:copy(nonceRaw[:], nonce)])
	if err != nil || nonceLen < 16 || nonceLen > 32 {
		return controllerPrincipal{}, errors.New("invalid nonce")
	}
	sigHeader := r.Header.Get("X-RCTL-Signature")
	if len(sigHeader) == 0 || len(sigHeader) > 192 {
		return controllerPrincipal{}, errors.New("invalid signature")
	}
	var sigRaw [192]byte
	var sigBuf [144]byte
	sigLen, err := base64.RawURLEncoding.Decode(sigBuf[:], sigRaw[:copy(sigRaw[:], sigHeader)])
	if err != nil || sigLen == 0 || sigLen > 128 {
		return controllerPrincipal{}, errors.New("invalid signature")
	}
	signature := sigBuf[:sigLen]

	bodyHashB64 := emptyBodySHA256B64
	if r.Body != nil && r.Body != http.NoBody {
		body, err := readControllerProofBody(r)
		if err != nil {
			return controllerPrincipal{}, err
		}
		if len(body) > 0 {
			bodyHash := sha256.Sum256(body)
			var b64Buf [43]byte
			base64.RawURLEncoding.Encode(b64Buf[:], bodyHash[:])
			bodyHashB64 = string(b64Buf[:])
		}
	}

	canonicalQuery := ""
	if r.URL.RawQuery != "" {
		queryValues, err := url.ParseQuery(r.URL.RawQuery)
		if err != nil {
			return controllerPrincipal{}, err
		}
		canonicalQuery, err = canonicalControllerQuery(queryValues)
		if err != nil {
			return controllerPrincipal{}, err
		}
	}

	publicKey, scopeSet, err := s.controllerKeys.lookupOrParse(principal.ControllerID, publicKeyDER, scopesJSON)
	if err != nil {
		return controllerPrincipal{}, err
	}

	digest := controllerRequestProofDigest(
		tokenID, timestamp, nonce, r.Method, r.URL.EscapedPath(), canonicalQuery, bodyHashB64,
	)
	if !ecdsa.VerifyASN1(publicKey, digest[:], signature) {
		return controllerPrincipal{}, errors.New("invalid proof")
	}

	// Amortize expired-nonce table sweeps across requests (at most once per 30s).
	// On a unique constraint collision, fall back to a targeted expired-row delete
	// so nonce expiry semantics remain exact to the second.
	if prev := s.lastNoncePrune.Load(); nowUnix-prev >= controllerNoncePruneSec {
		if s.lastNoncePrune.CompareAndSwap(prev, nowUnix) {
			if pruneStmt, err := s.cachedStmt(s.db, stmtControllerNoncePrune, `DELETE FROM controller_nonces WHERE expires_at<?`); err == nil {
				_, _ = pruneStmt.ExecContext(r.Context(), nowUnix)
			}
		}
	}
	insertNonceStmt, err := s.cachedStmt(s.db, stmtControllerNonceInsert, `INSERT INTO controller_nonces(controller_id,nonce,expires_at) VALUES(?,?,?)`)
	if err != nil {
		return controllerPrincipal{}, errors.New("replayed nonce")
	}
	nonceExpiry := now.Add(controllerNonceLifetime).Unix()
	if _, err := insertNonceStmt.ExecContext(r.Context(), principal.ControllerID, nonce, nonceExpiry); err != nil {
		delStmt, delErr := s.cachedStmt(s.db, stmtControllerNonceDeleteExpired, `DELETE FROM controller_nonces WHERE controller_id=? AND nonce=? AND expires_at<?`)
		if delErr != nil {
			return controllerPrincipal{}, errors.New("replayed nonce")
		}
		res, delErr := delStmt.ExecContext(r.Context(), principal.ControllerID, nonce, nowUnix)
		if delErr != nil {
			return controllerPrincipal{}, errors.New("replayed nonce")
		}
		if deleted, _ := res.RowsAffected(); deleted == 0 {
			return controllerPrincipal{}, errors.New("replayed nonce")
		}
		if _, err := insertNonceStmt.ExecContext(r.Context(), principal.ControllerID, nonce, nonceExpiry); err != nil {
			return controllerPrincipal{}, errors.New("replayed nonce")
		}
	}

	principal.Scopes = scopeSet
	if !lastSeenAt.Valid || nowUnix-lastSeenAt.Int64 >= 60 {
		if updStmt, err := s.cachedStmt(s.db, stmtControllerLastSeenUpdate, `UPDATE controllers SET last_seen_at=? WHERE id=? AND (last_seen_at IS NULL OR last_seen_at<?)`); err == nil {
			_, _ = updStmt.ExecContext(r.Context(), nowUnix, principal.ControllerID, nowUnix-60)
		}
	}
	return principal, nil
}

func controllerRequestProofDigest(tokenID string, timestamp int64, nonce, method, escapedPath, query, bodyHash string) [sha256.Size]byte {
	sc := hmacScratchPool.Get().(*hmacScratch)
	sc.h.Reset()
	sc.writeString("rctl-request-v1\n")
	sc.writeString(tokenID)
	sc.writeString("\n")
	tsBytes := strconv.AppendInt(sc.buf[:0], timestamp, 10)
	_, _ = sc.h.Write(tsBytes)
	sc.writeString("\n")
	sc.writeString(nonce)
	sc.writeString("\n")
	if isAllUpperASCII(method) {
		sc.writeString(method)
	} else {
		sc.writeString(strings.ToUpper(method))
	}
	sc.writeString("\n")
	sc.writeString(escapedPath)
	sc.writeString("\n")
	sc.writeString(query)
	sc.writeString("\n")
	sc.writeString(bodyHash)
	sc.h.Sum(sc.sum[:0])
	sum := sc.sum
	clear(sc.sum[:])
	clear(sc.buf[:])
	hmacScratchPool.Put(sc)
	return sum
}

func isAllUpperASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 'a' && s[i] <= 'z' {
			return false
		}
	}
	return true
}

func readControllerProofBody(r *http.Request) ([]byte, error) {
	if r.Body == nil {
		return nil, nil
	}
	limited := io.LimitReader(r.Body, controllerProofBodyMax+1)
	body, err := io.ReadAll(limited)
	if err != nil || len(body) > controllerProofBodyMax {
		return nil, errors.New("controller body too large")
	}
	_ = r.Body.Close()
	r.Body = io.NopCloser(bytes.NewReader(body))
	return body, nil
}

func controllerRequestProofMessage(tokenID string, timestamp int64, nonce, method, escapedPath, query, bodyHash string) []byte {
	return []byte(strings.Join([]string{
		"rctl-request-v1", tokenID, strconv.FormatInt(timestamp, 10), nonce,
		strings.ToUpper(method), escapedPath, query, bodyHash,
	}, "\n"))
}

func canonicalControllerQuery(values url.Values) (string, error) {
	type pair struct{ key, value string }
	pairs := make([]pair, 0)
	for key, list := range values {
		if strings.ContainsAny(key, "\r\n") {
			return "", errors.New("invalid query")
		}
		if len(list) == 0 {
			list = []string{""}
		}
		for _, value := range list {
			if strings.ContainsAny(value, "\r\n") {
				return "", errors.New("invalid query")
			}
			pairs = append(pairs, pair{rfc3986QueryEscape(key), rfc3986QueryEscape(value)})
		}
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].key == pairs[j].key {
			return pairs[i].value < pairs[j].value
		}
		return pairs[i].key < pairs[j].key
	})
	parts := make([]string, len(pairs))
	for i, item := range pairs {
		parts[i] = item.key + "=" + item.value
	}
	return strings.Join(parts, "&"), nil
}

func rfc3986QueryEscape(value string) string {
	return strings.ReplaceAll(url.QueryEscape(value), "+", "%20")
}

func absDuration(value time.Duration) time.Duration {
	if value < 0 {
		return -value
	}
	return value
}

func (s *server) handleControllerMe(w http.ResponseWriter, r *http.Request) {
	principal, ok := controllerFromContext(r.Context())
	if !ok {
		writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
		return
	}
	scopes := make([]string, 0, len(principal.Scopes))
	for scope := range principal.Scopes {
		scopes = append(scopes, scope)
	}
	sort.Strings(scopes)
	writeJSON(w, http.StatusOK, map[string]any{
		"controller": map[string]any{
			"id": principal.ControllerID, "name": principal.Name,
			"platform": principal.Platform, "scopes": scopes,
			"authorization_revision": principal.AuthorizationRevision,
		},
	})
}

func (s *server) handleRefreshControllerToken(w http.ResponseWriter, r *http.Request) {
	principal, ok := controllerFromContext(r.Context())
	if !ok {
		writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
		return
	}
	now := time.Now()
	tx, err := s.db.BeginTx(r.Context(), nil)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "refresh_failed")
		return
	}
	defer tx.Rollback()
	refreshExpiresAt := now.Add(controllerRefreshTTL).Unix()
	if principal.TokenExpires > refreshExpiresAt {
		refreshExpiresAt = principal.TokenExpires
	}
	res, err := tx.ExecContext(r.Context(), `
UPDATE controller_tokens SET expires_at=?
WHERE id=? AND controller_id=? AND kind='refresh' AND revoked_at IS NULL
  AND EXISTS(SELECT 1 FROM controllers WHERE id=? AND status='active')`,
		refreshExpiresAt, principal.TokenID, principal.ControllerID, principal.ControllerID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "refresh_failed")
		return
	}
	if changed, _ := res.RowsAffected(); changed != 1 {
		writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
		return
	}
	if _, err := tx.ExecContext(r.Context(), `DELETE FROM controller_tokens WHERE controller_id=? AND kind='access'`,
		principal.ControllerID); err != nil {
		writeErr(w, http.StatusInternalServerError, "refresh_failed")
		return
	}
	accessToken, accessExpiresAt, err := s.createControllerAccessToken(
		r.Context(), tx, principal.ControllerID, principal.Generation, now,
	)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "refresh_failed")
		return
	}
	if err := tx.Commit(); err != nil {
		writeErr(w, http.StatusConflict, "refresh_conflict")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	s.audit(r, "controller_access_refreshed", "controller_id", principal.ControllerID)
	writeJSON(w, http.StatusOK, map[string]any{"tokens": controllerTokenPair{
		AccessToken:      accessToken,
		AccessExpiresAt:  accessExpiresAt,
		RefreshToken:     bearerToken(r),
		RefreshExpiresAt: refreshExpiresAt,
	}})
}
