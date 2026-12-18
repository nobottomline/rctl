package relay

import (
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	rateShardCount         = 64
	maxRateEntriesPerShard = 1024
)

type rateLimitConfig struct {
	Max    int
	Window time.Duration
}

type rateKey struct {
	bucket string
	id     string
}

type rateShard struct {
	mu      sync.Mutex
	entries map[rateKey]rateEntry
	lastGC  time.Time
	_       [64]byte // pad to separate cache lines under parallel traffic
}

type rateLimiter struct {
	shards [rateShardCount]rateShard
	ttl    time.Duration
}

type rateEntry struct {
	Count     int
	ResetAt   time.Time
	UpdatedAt time.Time
}

func newRateLimiter(ttl time.Duration) *rateLimiter {
	return &rateLimiter{ttl: ttl}
}

func loadRateLimit(prefix string, max int, window time.Duration) rateLimitConfig {
	if v := getenvInt(prefix+"_MAX", max); v > 0 {
		max = v
	}
	if v := getenvDuration(prefix+"_WINDOW", window); v > 0 {
		window = v
	}
	return rateLimitConfig{Max: max, Window: window}
}

func (s *server) withRateLimit(name string, cfg rateLimitConfig, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		allowed, retryAfter := s.limiter.allowBucket(name, s.clientIP(r), cfg, time.Now())
		if !allowed {
			writeRateLimited(w, retryAfter)
			return
		}
		next(w, r)
	}
}

func rateShardIndex(key rateKey) uint64 {
	const (
		offset64 = 14695981039346656037
		prime64  = 1099511628211
	)
	var h uint64 = offset64 ^ uint64(len(key.bucket)) ^ (uint64(len(key.id)) << 16)
	h *= prime64
	if len(key.bucket) > 0 {
		h ^= uint64(key.bucket[0]) | (uint64(key.bucket[len(key.bucket)-1]) << 8)
		h *= prime64
	}
	id := key.id
	if len(id) <= 16 {
		for i := 0; i < len(id); i++ {
			h ^= uint64(id[i])
			h *= prime64
		}
	} else {
		// Mix prefix and suffix bytes where IPs and random IDs vary most.
		for i := 0; i < 4; i++ {
			h ^= uint64(id[i])
			h *= prime64
		}
		for i := len(id) - 12; i < len(id); i++ {
			h ^= uint64(id[i])
			h *= prime64
		}
	}
	return h & (rateShardCount - 1)
}

func (l *rateLimiter) allow(key string, cfg rateLimitConfig, now time.Time) (bool, time.Duration) {
	return l.allowKey(rateKey{id: key}, cfg, now)
}

func (l *rateLimiter) allowBucket(bucket, id string, cfg rateLimitConfig, now time.Time) (bool, time.Duration) {
	return l.allowKey(rateKey{bucket: bucket, id: id}, cfg, now)
}

func (l *rateLimiter) allowKey(key rateKey, cfg rateLimitConfig, now time.Time) (bool, time.Duration) {
	if cfg.Max <= 0 {
		return true, 0
	}
	shard := &l.shards[rateShardIndex(key)]
	shard.mu.Lock()

	// Sweep each shard at most once per quarter-TTL so a flood of unique keys
	// never triggers an O(entries) scan per request. A key's own budget never
	// outlives ttl because the stale check below resets it directly.
	if shard.lastGC.IsZero() || now.Sub(shard.lastGC) >= l.ttl/4 {
		shard.gcLocked(now, l.ttl)
		shard.lastGC = now
	}

	if shard.entries == nil {
		shard.entries = make(map[rateKey]rateEntry, 16)
	}

	entry, exists := shard.entries[key]
	if !exists && len(shard.entries) >= maxRateEntriesPerShard {
		// Throttle full-shard sweeps under sustained unique-IP floods so the
		// cap never turns into an O(maxRateEntriesPerShard) scan per request.
		if now.Sub(shard.lastGC) >= time.Second {
			shard.gcLocked(now, l.ttl)
			shard.lastGC = now
		}
		if len(shard.entries) >= maxRateEntriesPerShard {
			shard.evictOneLocked(now, l.ttl)
		}
	}

	if !exists || entry.ResetAt.IsZero() || now.After(entry.ResetAt) || now.Sub(entry.UpdatedAt) > l.ttl {
		entry = rateEntry{ResetAt: now.Add(cfg.Window)}
	}
	entry.Count++
	entry.UpdatedAt = now
	shard.entries[key] = entry

	if entry.Count > cfg.Max {
		retryAfter := entry.ResetAt.Sub(now)
		shard.mu.Unlock()
		return false, retryAfter
	}
	shard.mu.Unlock()
	return true, 0
}

func (s *rateShard) gcLocked(now time.Time, ttl time.Duration) {
	for key, entry := range s.entries {
		if now.Sub(entry.UpdatedAt) > ttl {
			delete(s.entries, key)
		}
	}
}

// evictOneLocked keeps memory strictly bounded under an adversarial flood of
// unique keys within one TTL window by evicting a sampled expired or oldest entry.
func (s *rateShard) evictOneLocked(now time.Time, ttl time.Duration) {
	var victim rateKey
	var victimTime time.Time
	picked := false
	checked := 0
	for k, e := range s.entries {
		if now.After(e.ResetAt) || now.Sub(e.UpdatedAt) > ttl {
			delete(s.entries, k)
			return
		}
		if !picked || e.UpdatedAt.Before(victimTime) {
			victim = k
			victimTime = e.UpdatedAt
			picked = true
		}
		checked++
		if checked >= 4 {
			break
		}
	}
	if picked {
		delete(s.entries, victim)
	}
}

func (l *rateLimiter) getEntry(key string) (rateEntry, bool) {
	k := rateKey{id: key}
	shard := &l.shards[rateShardIndex(k)]
	shard.mu.Lock()
	e, ok := shard.entries[k]
	shard.mu.Unlock()
	return e, ok
}

func (l *rateLimiter) setEntry(key string, entry rateEntry) {
	k := rateKey{id: key}
	shard := &l.shards[rateShardIndex(k)]
	shard.mu.Lock()
	if shard.entries == nil {
		shard.entries = make(map[rateKey]rateEntry, 16)
	}
	shard.entries[k] = entry
	shard.mu.Unlock()
}

func (l *rateLimiter) totalEntries() int {
	total := 0
	for i := range l.shards {
		l.shards[i].mu.Lock()
		total += len(l.shards[i].entries)
		l.shards[i].mu.Unlock()
	}
	return total
}

func (s *server) clientIP(r *http.Request) string {
	if s.cfg.TrustProxyHeaders {
		if ip := forwardedClientIP(r, s.cfg.TrustedProxyDepth); ip != "" {
			return ip
		}
	}
	if host, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		return host
	}
	return r.RemoteAddr
}

func isValidPlainIP(s string) bool {
	if s == "" {
		return false
	}
	addr, err := netip.ParseAddr(s)
	return err == nil && addr.Zone() == ""
}

// forwardedClientIP resolves the real client IP from the proxy headers. It reads
// X-Forwarded-For from the RIGHT: with `depth` trusted proxies in front, the real
// client is the depth-th entry from the end (the rightmost was appended by our own
// edge proxy and can't be spoofed). Taking the leftmost entry instead — the naive
// reading — lets a client forge its own source IP and bypass the per-IP limiter.
func forwardedClientIP(r *http.Request, depth int) string {
	if depth < 1 {
		depth = 1
	}
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		// Scan right-to-left without splitting or allocating a slice.
		// Only trust the chain if it contains at least `depth` valid IPs; a
		// shorter chain fails closed to X-Real-IP / RemoteAddr.
		valid := 0
		end := len(xff)
		for end > 0 {
			comma := strings.LastIndexByte(xff[:end], ',')
			part := strings.TrimSpace(xff[comma+1 : end])
			if isValidPlainIP(part) {
				valid++
				if valid == depth {
					return part
				}
			}
			if comma < 0 {
				break
			}
			end = comma
		}
	}
	if xrip := strings.TrimSpace(r.Header.Get("X-Real-IP")); isValidPlainIP(xrip) {
		return xrip
	}
	return ""
}

func getenvInt(key string, fallback int) int {
	v := getenv(key, "")
	if v == "" {
		return fallback
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return fallback
	}
	return n
}
