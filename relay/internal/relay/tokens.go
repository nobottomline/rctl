package relay

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"hash"
	"sync"

	"golang.org/x/crypto/argon2"
)

func newTokenPair(prefix string) (string, string, error) {
	var raw [44]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", "", err
	}
	var idEnc [16]byte
	base64.RawURLEncoding.Encode(idEnc[:], raw[:12])
	var secEnc [43]byte
	base64.RawURLEncoding.Encode(secEnc[:], raw[12:])

	if len(prefix)+1+len(idEnc) <= 64 {
		var idBuf [64]byte
		n := copy(idBuf[:], prefix)
		idBuf[n] = '_'
		n++
		n += copy(idBuf[n:], idEnc[:])
		return string(idBuf[:n]), string(secEnc[:]), nil
	}
	return prefix + "_" + string(idEnc[:]), string(secEnc[:]), nil
}

// argonGate caps how many memory-hard hashes run at once. Each argon2.IDKey below
// pins 64 MB and runs on every device/enrollment handshake; without a bound, a
// burst of (even wrong) tokens stacks 64 MB allocations and OOMs the relay. A small
// gate keeps peak hash memory bounded (here 2 -> ~128 MB); real device handshakes
// are rare, so legitimate logins don't meaningfully queue.
var argonGate = make(chan struct{}, 2)

func hashToken(token string) string {
	// Cheap pre-reject before the expensive hash: real tokens are short, so anything
	// empty or absurdly long is garbage that can never match a stored hash -- skip it
	// without paying the 64 MB Argon2 cost.
	if len(token) == 0 || len(token) > 256 {
		return ""
	}
	argonGate <- struct{}{}
	defer func() { <-argonGate }()
	sum := argon2.IDKey([]byte(token), []byte("rctl-relay-v1"), 1, 64*1024, 4, 32)
	return hex.EncodeToString(sum)
}

type hmacScratch struct {
	h   hash.Hash
	pad [sha256.BlockSize]byte
	sum [sha256.Size]byte
	buf [256]byte
	hex [sha256.Size * 2]byte
	cmp [sha256.Size * 2]byte
}

var hmacScratchPool = sync.Pool{
	New: func() any {
		return &hmacScratch{h: sha256.New()}
	},
}

func (sc *hmacScratch) writeString(s string) {
	for len(s) > 0 {
		n := copy(sc.buf[:], s)
		_, _ = sc.h.Write(sc.buf[:n])
		s = s[n:]
	}
}

func (sc *hmacScratch) computeHMAC(key string, parts ...string) {
	clear(sc.pad[:])
	if len(key) > sha256.BlockSize {
		sc.h.Reset()
		sc.writeString(key)
		sc.h.Sum(sc.pad[:0])
	} else {
		copy(sc.pad[:], key)
	}
	for i := range sc.pad {
		sc.pad[i] ^= 0x36
	}
	sc.h.Reset()
	_, _ = sc.h.Write(sc.pad[:])
	for _, p := range parts {
		sc.writeString(p)
	}
	sc.h.Sum(sc.sum[:0])

	for i := range sc.pad {
		sc.pad[i] ^= 0x36 ^ 0x5c
	}
	sc.h.Reset()
	_, _ = sc.h.Write(sc.pad[:])
	_, _ = sc.h.Write(sc.sum[:])
	sc.h.Sum(sc.sum[:0])
	hex.Encode(sc.hex[:], sc.sum[:])
}

func (sc *hmacScratch) release() {
	clear(sc.pad[:])
	clear(sc.sum[:])
	clear(sc.buf[:])
	clear(sc.hex[:])
	clear(sc.cmp[:])
	hmacScratchPool.Put(sc)
}

// hmacToken keys a fast HMAC-SHA256 with the server session secret. Used for
// session lookups, which run on every authenticated request: the session secret
// is already high-entropy random, so a memory-hard hash (hashToken) adds no
// security here while costing 64 MB and real CPU per request — under interactive
// load that starved the relay (OOM) and made session checks fail spuriously.
func hmacToken(key, token string) string {
	sc := hmacScratchPool.Get().(*hmacScratch)
	sc.computeHMAC(key, token)
	out := string(sc.hex[:])
	sc.release()
	return out
}

func hmacTokenParts(key string, parts ...string) string {
	sc := hmacScratchPool.Get().(*hmacScratch)
	sc.computeHMAC(key, parts...)
	out := string(sc.hex[:])
	sc.release()
	return out
}

func hmacTokenMatch(expectedHex, key string, parts ...string) bool {
	if len(expectedHex) != sha256.Size*2 {
		return false
	}
	sc := hmacScratchPool.Get().(*hmacScratch)
	sc.computeHMAC(key, parts...)
	copy(sc.cmp[:], expectedHex)
	ok := subtle.ConstantTimeCompare(sc.cmp[:], sc.hex[:]) == 1
	sc.release()
	return ok
}

func randomHex(n int) string {
	if n <= 32 {
		var raw [32]byte
		var out [64]byte
		if _, err := rand.Read(raw[:n]); err != nil {
			panic(err)
		}
		hex.Encode(out[:n*2], raw[:n])
		return string(out[:n*2])
	}
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

func randomPrefixedID(prefix string, n int) string {
	if n <= 32 && len(prefix)+n*2 <= 80 {
		var raw [32]byte
		var out [80]byte
		if _, err := rand.Read(raw[:n]); err != nil {
			panic(err)
		}
		p := copy(out[:], prefix)
		hex.Encode(out[p:p+n*2], raw[:n])
		return string(out[:p+n*2])
	}
	return prefix + randomHex(n)
}

// deviceSecretCache caches the deterministic Argon2id hex digest for device
// secrets already verified against an approved device in SQLite. Plaintext
// secrets are never stored (keys are SHA-256 digests), cache size is strictly
// bounded, and every lookup still queries SQLite for status='approved' so
// revocation takes effect immediately.
const maxDeviceSecretCache = 256

type deviceSecretCacheEntry struct {
	deviceID   string
	argon2Hash string
}

type deviceSecretCache struct {
	mu      sync.RWMutex
	entries map[[sha256.Size]byte]deviceSecretCacheEntry
}

func (c *deviceSecretCache) key(secret string) [sha256.Size]byte {
	sc := hmacScratchPool.Get().(*hmacScratch)
	sc.h.Reset()
	sc.writeString(secret)
	var sum [sha256.Size]byte
	sc.h.Sum(sum[:0])
	clear(sc.buf[:])
	hmacScratchPool.Put(sc)
	return sum
}

func (c *deviceSecretCache) get(k [sha256.Size]byte) (string, bool) {
	c.mu.RLock()
	e, ok := c.entries[k]
	c.mu.RUnlock()
	return e.argon2Hash, ok
}

func (c *deviceSecretCache) put(k [sha256.Size]byte, deviceID, argon2Hash string) {
	c.mu.Lock()
	if c.entries == nil {
		c.entries = make(map[[sha256.Size]byte]deviceSecretCacheEntry, 16)
	} else if len(c.entries) >= maxDeviceSecretCache {
		if _, exists := c.entries[k]; !exists {
			for evictKey := range c.entries {
				delete(c.entries, evictKey)
				break
			}
		}
	}
	c.entries[k] = deviceSecretCacheEntry{deviceID: deviceID, argon2Hash: argon2Hash}
	c.mu.Unlock()
}

func (c *deviceSecretCache) deleteKey(k [sha256.Size]byte) {
	c.mu.Lock()
	delete(c.entries, k)
	c.mu.Unlock()
}

func (c *deviceSecretCache) deleteDevice(deviceID string) {
	c.mu.Lock()
	for k, e := range c.entries {
		if e.deviceID == deviceID {
			delete(c.entries, k)
		}
	}
	c.mu.Unlock()
}
