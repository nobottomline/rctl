package relay

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"net/netip"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// The controller app describes itself once after pairing and again only when
// something changes (an OS or app update). The relay stores exactly the keys it
// knows, bounded in size, so a client cannot turn the controllers table into a
// blob store or smuggle markup into the admin console. Unknown keys are dropped
// rather than rejected so a newer app keeps working against an older relay.
const (
	controllerClientBodyMax       = 8 << 10
	controllerClientMaxFields     = 32
	controllerClientSchemaVersion = 2
)

type fieldKind int

const (
	kindString fieldKind = iota
	kindNumber           // non-negative integer
	kindBool             // JSON boolean ("true"/"false" strings from older clients are accepted)
	kindList             // list of short lowercase tokens, e.g. capabilities
	kindIP               // IPv4/IPv6 literal
)

type clientField struct {
	kind     fieldKind
	maxRunes int      // strings: per value; lists: per token
	maxItems int      // lists
	maximum  float64  // optional numeric upper bound
	values   []string // optional allowed string enum
}

// Identity and capabilities: what this controller is and what this build of the
// app can do. Reported after pairing and on change.
var controllerClientFields = map[string]clientField{
	"schema_version":  {kind: kindNumber}, // profile schema, for forward compatibility
	"protocol_major":  {kind: kindNumber}, // wire protocol the app speaks
	"protocol_minor":  {kind: kindNumber},
	"build_revision":  {kind: kindString, maxRunes: 64},
	"model":           {kind: kindString, maxRunes: 64}, // hardware identifier, e.g. iPhone15,2
	"model_name":      {kind: kindString, maxRunes: 80}, // marketing name, e.g. iPhone 14 Pro
	"idiom":           {kind: kindString, maxRunes: 16}, // phone | pad
	"system_name":     {kind: kindString, maxRunes: 32}, // iOS | iPadOS
	"system_version":  {kind: kindString, maxRunes: 32},
	"os_build":        {kind: kindString, maxRunes: 32},
	"app_version":     {kind: kindString, maxRunes: 32},
	"app_build":       {kind: kindString, maxRunes: 32},
	"bundle_id":       {kind: kindString, maxRunes: 128},
	"install_channel": {kind: kindString, maxRunes: 24}, // appstore | testflight | debug | adhoc | enterprise
	"device_name":     {kind: kindString, maxRunes: 80},
	"locale":          {kind: kindString, maxRunes: 32},
	"language":        {kind: kindString, maxRunes: 32},
	"timezone":        {kind: kindString, maxRunes: 64},
	"screen":          {kind: kindString, maxRunes: 48}, // e.g. 393×852 @3x
	"cpu_count":       {kind: kindNumber},
	"memory_bytes":    {kind: kindNumber},
	"capabilities":    {kind: kindList, maxRunes: 32, maxItems: 32}, // what this app build supports
}

// Condition: what is going on with the phone right now. Carried by the
// foreground heartbeat.
var controllerTelemetryFields = map[string]clientField{
	"battery_level":          {kind: kindNumber, maximum: 100},
	"battery_state":          {kind: kindString, maxRunes: 16, values: []string{"unplugged", "charging", "full", "unknown"}},
	"low_power":              {kind: kindBool},
	"thermal":                {kind: kindString, maxRunes: 16, values: []string{"nominal", "fair", "serious", "critical", "unknown"}},
	"network":                {kind: kindString, maxRunes: 16, values: []string{"wifi", "cellular", "wired", "none", "unknown"}},
	"network_expensive":      {kind: kindBool},   // NWPath.isExpensive (hotspot / cellular)
	"network_constrained":    {kind: kindBool},   // NWPath.isConstrained (Low Data Mode)
	"lan_ip":                 {kind: kindIP},     // private address on the local network
	"memory_available_bytes": {kind: kindNumber}, // memory the app may still allocate
}

func isValidListToken(s string) bool {
	if len(s) == 0 {
		return false
	}
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= '0' && c0 <= '9')) {
		return false
	}
	for i := 1; i < len(s); i++ {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.' || c == ':' || c == '-') {
			return false
		}
	}
	return true
}

type controllerClientRequest struct {
	Client map[string]any `json:"client"`
}

type controllerPresenceRequest struct {
	Telemetry map[string]any `json:"telemetry"`
}

type sanitizedField struct {
	key  string
	kind fieldKind
	str  string
	num  int64
	flag bool
	list []string
}

var clientFieldBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, 0, 512)
		return &b
	},
}

func appendJSONEncodedString(dst []byte, s string) []byte {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c < 0x20 || c >= 0x7f || c == '"' || c == '\\' || c == '<' || c == '>' || c == '&' {
			encoded, _ := json.Marshal(s)
			return append(dst, encoded...)
		}
	}
	dst = append(dst, '"')
	dst = append(dst, s...)
	dst = append(dst, '"')
	return dst
}

// sanitizeClientFields keeps known keys with valid, bounded values; returns the
// canonical JSON (sorted keys) or an error when a known key carries garbage.
func sanitizeClientFields(input map[string]any, allowed map[string]clientField) (string, error) {
	if len(input) > controllerClientMaxFields {
		return "", errors.New("too many fields")
	}
	var fields [controllerClientMaxFields]sanitizedField
	count := 0
	for key, raw := range input {
		spec, ok := allowed[key]
		if !ok || raw == nil { // unknown keys are dropped; explicit null clears
			continue
		}
		item, keep, err := sanitizeClientField(key, raw, spec)
		if err != nil {
			return "", err
		}
		if keep {
			fields[count] = item
			count++
		}
	}
	if count == 0 {
		return "", nil
	}
	// Insertion sort over at most 32 entries: zero allocations and cache-friendly.
	for i := 1; i < count; i++ {
		cur := fields[i]
		j := i - 1
		for j >= 0 && fields[j].key > cur.key {
			fields[j+1] = fields[j]
			j--
		}
		fields[j+1] = cur
	}
	bp := clientFieldBufPool.Get().(*[]byte)
	buf := (*bp)[:0]
	buf = append(buf, '{')
	for i := 0; i < count; i++ {
		if i > 0 {
			buf = append(buf, ',')
		}
		buf = appendJSONEncodedString(buf, fields[i].key)
		buf = append(buf, ':')
		switch fields[i].kind {
		case kindString, kindIP:
			buf = appendJSONEncodedString(buf, fields[i].str)
		case kindNumber:
			buf = strconv.AppendInt(buf, fields[i].num, 10)
		case kindBool:
			buf = strconv.AppendBool(buf, fields[i].flag)
		case kindList:
			buf = append(buf, '[')
			for j, tok := range fields[i].list {
				if j > 0 {
					buf = append(buf, ',')
				}
				buf = appendJSONEncodedString(buf, tok)
			}
			buf = append(buf, ']')
		}
	}
	buf = append(buf, '}')
	out := string(buf)
	if cap(buf) <= 16<<10 {
		*bp = buf[:0]
		clientFieldBufPool.Put(bp)
	}
	return out, nil
}

func sanitizeClientField(key string, raw any, spec clientField) (sanitizedField, bool, error) {
	switch spec.kind {
	case kindString:
		value, ok := raw.(string)
		if !ok {
			return sanitizedField{}, false, errors.New("expected string for " + key)
		}
		bounded, keep, err := boundedClientString(key, value, spec.maxRunes)
		if err != nil {
			return sanitizedField{}, false, err
		}
		if !keep {
			return sanitizedField{}, false, nil
		}
		if len(spec.values) > 0 && !slices.Contains(spec.values, bounded) {
			return sanitizedField{}, false, errors.New("invalid value for " + key)
		}
		return sanitizedField{key: key, kind: kindString, str: bounded}, true, nil
	case kindNumber:
		value, ok := raw.(float64)
		if !ok || math.IsNaN(value) || math.IsInf(value, 0) || value < 0 || value > 1<<53 || value != math.Trunc(value) {
			return sanitizedField{}, false, errors.New("invalid number for " + key)
		}
		if spec.maximum > 0 && value > spec.maximum {
			return sanitizedField{}, false, errors.New("number out of range for " + key)
		}
		return sanitizedField{key: key, kind: kindNumber, num: int64(value)}, true, nil
	case kindBool:
		switch value := raw.(type) {
		case bool:
			return sanitizedField{key: key, kind: kindBool, flag: value}, true, nil
		case string: // first-generation clients sent "true"/"false"
			if value == "true" || value == "false" {
				return sanitizedField{key: key, kind: kindBool, flag: value == "true"}, true, nil
			}
		}
		return sanitizedField{}, false, errors.New("expected boolean for " + key)
	case kindList:
		items, ok := raw.([]any)
		if !ok || len(items) > spec.maxItems {
			return sanitizedField{}, false, errors.New("invalid list for " + key)
		}
		if len(items) == 0 {
			return sanitizedField{}, false, nil
		}
		tokens := make([]string, 0, len(items))
		for _, item := range items {
			token, ok := item.(string)
			if !ok || len(token) > spec.maxRunes || !isValidListToken(token) {
				return sanitizedField{}, false, errors.New("invalid token in " + key)
			}
			tokens = append(tokens, token)
		}
		sort.Strings(tokens)
		tokens = slices.Compact(tokens)
		return sanitizedField{key: key, kind: kindList, list: tokens}, true, nil
	case kindIP:
		value, ok := raw.(string)
		if !ok {
			return sanitizedField{}, false, errors.New("expected string for " + key)
		}
		value = strings.TrimSpace(value)
		if value == "" {
			return sanitizedField{}, false, nil
		}
		addr, err := netip.ParseAddr(value)
		if err != nil || addr.Zone() != "" {
			return sanitizedField{}, false, errors.New("invalid ip for " + key)
		}
		unmapped := addr.Unmap()
		if !unmapped.IsPrivate() {
			return sanitizedField{}, false, errors.New("invalid ip for " + key)
		}
		return sanitizedField{key: key, kind: kindIP, str: unmapped.String()}, true, nil
	}
	return sanitizedField{}, false, errors.New("unsupported field " + key)
}

func boundedClientString(key, value string, maxRunes int) (string, bool, error) {
	value = strings.TrimSpace(value)
	if !utf8.ValidString(value) || strings.ContainsAny(value, "\x00\r\n\t") {
		return "", false, errors.New("invalid string for " + key)
	}
	if len(value) > maxRunes && utf8.RuneCountInString(value) > maxRunes {
		return "", false, errors.New("value too long for " + key)
	}
	if value == "" {
		return "", false, nil
	}
	return value, true, nil
}

func (s *server) handleUpdateControllerClient(w http.ResponseWriter, r *http.Request) {
	principal, ok := controllerFromContext(r.Context())
	if !ok {
		writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
		return
	}
	var req controllerClientRequest
	body, err := io.ReadAll(io.LimitReader(r.Body, controllerClientBodyMax+1))
	if err != nil || len(body) > controllerClientBodyMax || json.Unmarshal(body, &req) != nil || req.Client == nil {
		writeErr(w, http.StatusBadRequest, "invalid_json")
		return
	}
	clientJSON, err := sanitizeClientFields(req.Client, controllerClientFields)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_client")
		return
	}
	now := time.Now()
	res, err := s.db.ExecContext(r.Context(), `
UPDATE controllers SET client_json=?, client_updated_at=?, last_ip=?, user_agent=?
WHERE id=? AND status='active'`, nullIfEmpty(clientJSON), now.Unix(), s.clientIP(r), boundedUserAgent(r), principal.ControllerID)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "client_update_failed")
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		writeErr(w, http.StatusUnauthorized, "controller_unauthorized")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	s.audit(r, "controller_client_updated", "controller_id", principal.ControllerID)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "accepted_schema_version": controllerClientSchemaVersion})
}

// readControllerTelemetry parses the optional presence body. Returns nil JSON for
// an absent/empty body (legacy heartbeat) and an error for a malformed one.
func readControllerTelemetry(r *http.Request) (any, error) {
	if r.Body == nil || r.Body == http.NoBody {
		return nil, nil
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, controllerClientBodyMax+1))
	if err != nil {
		return nil, err
	}
	if len(body) > controllerClientBodyMax {
		return nil, errors.New("telemetry too large")
	}
	if len(bytes.TrimSpace(body)) == 0 {
		return nil, nil
	}
	var req controllerPresenceRequest
	if err := json.Unmarshal(body, &req); err != nil {
		return nil, err
	}
	if req.Telemetry == nil {
		return nil, nil
	}
	telemetryJSON, err := sanitizeClientFields(req.Telemetry, controllerTelemetryFields)
	if err != nil {
		return nil, err
	}
	return nullIfEmpty(telemetryJSON), nil
}

// boundedUserAgent is the request User-Agent capped like the session one.
func boundedUserAgent(r *http.Request) string {
	ua := r.UserAgent()
	if len(ua) > 200 {
		ua = ua[:200]
	}
	return ua
}
