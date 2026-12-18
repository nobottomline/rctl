package relay

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var semanticVersion = regexp.MustCompile(`^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`)

type config struct {
	HostUpdateSocket            string
	ListenAddr                  string
	PublicURL                   string
	DatabasePath                string
	WebDir                      string
	AdminSecret                 string
	SessionSecret               string
	AllowInsecure               bool
	CookieSecure                bool
	TrustProxyHeaders           bool
	TrustedProxyDepth           int
	EnableWebRTC                bool
	TurnSecret                  string
	TurnURLs                    []string
	StunURLs                    []string
	TurnTTL                     time.Duration
	TokenTTL                    time.Duration
	ReadLimitBytes              int64
	HeartbeatEvery              time.Duration
	WriteTimeout                time.Duration
	SessionLifetime             time.Duration
	TunnelTimeout               time.Duration
	TunnelMaxBody               int64
	StreamStartTimeout          time.Duration
	UpdateManifestURL           string
	UpdateTargetVersion         string
	RootlessUpdateManifestURL   string
	RootlessUpdateTargetVersion string
	PublicPackagePath           string
	RootlessPackagePath         string
	HistoryRetention            time.Duration // 0 disables automatic history purge
	LoginLimit                  rateLimitConfig
	AdminLimit                  rateLimitConfig
	DeviceLimit                 rateLimitConfig
	TunnelLimit                 rateLimitConfig
	ControllerLimit             rateLimitConfig
	ControllerAdminLimit        rateLimitConfig
}

func loadConfig() (config, error) {
	cfg := config{
		HostUpdateSocket:  os.Getenv("RCTL_RELAY_HOST_UPDATE_SOCKET"),
		ListenAddr:        getenv("RCTL_RELAY_LISTEN", ":8080"),
		PublicURL:         getenv("RCTL_RELAY_PUBLIC_URL", "http://localhost:8080"),
		DatabasePath:      getenv("RCTL_RELAY_DB", "./data/rctl-relay.db"),
		WebDir:            getenv("RCTL_RELAY_WEB_DIR", "../web/dist"),
		AdminSecret:       os.Getenv("RCTL_RELAY_ADMIN_SECRET"),
		SessionSecret:     os.Getenv("RCTL_RELAY_SESSION_SECRET"),
		AllowInsecure:     getenvBool("RCTL_RELAY_ALLOW_INSECURE", false),
		TrustProxyHeaders: getenvBool("RCTL_RELAY_TRUST_PROXY_HEADERS", false),
		// Number of trusted reverse proxies in front of the relay. The client IP is
		// taken this many hops from the RIGHT of X-Forwarded-For (the rightmost entry
		// is the one our own edge proxy appended); entries further left are
		// client-supplied and spoofable. Default 1 = a single trusted edge proxy.
		TrustedProxyDepth:           getenvInt("RCTL_RELAY_TRUSTED_PROXY_DEPTH", 1),
		EnableWebRTC:                getenvBool("RCTL_RELAY_ENABLE_WEBRTC", false),
		TurnSecret:                  os.Getenv("RCTL_RELAY_TURN_SECRET"),
		TurnURLs:                    getenvList("RCTL_RELAY_TURN_URLS"),
		StunURLs:                    getenvList("RCTL_RELAY_STUN_URLS"),
		TurnTTL:                     getenvDuration("RCTL_RELAY_TURN_TTL", time.Hour),
		TokenTTL:                    getenvDuration("RCTL_RELAY_ENROLL_TTL", 30*time.Minute),
		ReadLimitBytes:              getenvInt64("RCTL_RELAY_READ_LIMIT", 8<<20),
		HeartbeatEvery:              getenvDuration("RCTL_RELAY_HEARTBEAT", 25*time.Second),
		WriteTimeout:                getenvDuration("RCTL_RELAY_WRITE_TIMEOUT", 10*time.Second),
		SessionLifetime:             getenvDuration("RCTL_RELAY_SESSION_LIFETIME", 30*24*time.Hour),
		TunnelTimeout:               getenvDuration("RCTL_RELAY_TUNNEL_TIMEOUT", 45*time.Second),
		TunnelMaxBody:               getenvInt64("RCTL_RELAY_TUNNEL_MAX_BODY", 2<<20),
		StreamStartTimeout:          getenvDuration("RCTL_RELAY_STREAM_START_TIMEOUT", 20*time.Second),
		UpdateManifestURL:           os.Getenv("RCTL_RELAY_UPDATE_MANIFEST_URL"),
		UpdateTargetVersion:         os.Getenv("RCTL_RELAY_UPDATE_TARGET_VERSION"),
		RootlessUpdateManifestURL:   os.Getenv("RCTL_RELAY_ROOTLESS_UPDATE_MANIFEST_URL"),
		RootlessUpdateTargetVersion: os.Getenv("RCTL_RELAY_ROOTLESS_UPDATE_TARGET_VERSION"),
		PublicPackagePath:           os.Getenv("RCTL_RELAY_PUBLIC_PACKAGE"),
		RootlessPackagePath:         os.Getenv("RCTL_RELAY_ROOTLESS_PACKAGE"),
		// Revoked controllers and spent enrollment tokens leave the admin lists on
		// their own after this long. Audit history is never purged by this.
		HistoryRetention: getenvDuration("RCTL_RELAY_HISTORY_RETENTION", 30*24*time.Hour),
		LoginLimit:       loadRateLimit("RCTL_RELAY_LOGIN", 5, time.Minute),
		AdminLimit:       loadRateLimit("RCTL_RELAY_ADMIN", 60, time.Minute),
		DeviceLimit:      loadRateLimit("RCTL_RELAY_DEVICE", 20, time.Minute),
		TunnelLimit:      loadRateLimit("RCTL_RELAY_TUNNEL", 240, time.Minute),
		ControllerLimit:  loadRateLimit("RCTL_RELAY_CONTROLLER", 20, time.Minute),
		// Pre-authentication ingress for native relay administration; the
		// per-controller budgets after authentication do the real limiting.
		ControllerAdminLimit: loadRateLimit("RCTL_RELAY_CONTROLLER_ADMIN", 600, time.Minute),
	}
	if err := validatePublicURL(cfg.PublicURL); err != nil {
		return cfg, err
	}
	cfg.PublicURL = canonicalPublicURL(cfg.PublicURL)
	cfg.CookieSecure = strings.HasPrefix(cfg.PublicURL, "https://")
	if cfg.HostUpdateSocket != "" && !strings.HasPrefix(cfg.HostUpdateSocket, "/") {
		return cfg, errors.New("RCTL_RELAY_HOST_UPDATE_SOCKET must be absolute")
	}
	if cfg.AdminSecret == "" {
		return cfg, errors.New("RCTL_RELAY_ADMIN_SECRET is required")
	}
	if len(cfg.AdminSecret) < 24 {
		return cfg, errors.New("RCTL_RELAY_ADMIN_SECRET must be at least 24 characters")
	}
	if cfg.SessionSecret == "" {
		return cfg, errors.New("RCTL_RELAY_SESSION_SECRET is required")
	}
	if len(cfg.SessionSecret) < 32 {
		return cfg, errors.New("RCTL_RELAY_SESSION_SECRET must be at least 32 characters")
	}
	if !cfg.AllowInsecure && !strings.HasPrefix(cfg.PublicURL, "https://") {
		return cfg, errors.New("RCTL_RELAY_PUBLIC_URL must be https:// in production; set RCTL_RELAY_ALLOW_INSECURE=1 only for local testing")
	}
	for _, lane := range []struct{ prefix, manifest, target string }{
		{"RCTL_RELAY_UPDATE", cfg.UpdateManifestURL, cfg.UpdateTargetVersion},
		{"RCTL_RELAY_ROOTLESS_UPDATE", cfg.RootlessUpdateManifestURL, cfg.RootlessUpdateTargetVersion},
	} {
		if lane.manifest != "" {
			manifestURL, err := url.Parse(lane.manifest)
			if err != nil || manifestURL.Scheme != "https" || manifestURL.Host == "" ||
				manifestURL.User != nil || manifestURL.RawQuery != "" || manifestURL.Fragment != "" ||
				manifestURL.RawPath != "" || strings.ContainsAny(lane.manifest, "\r\n\t ") ||
				manifestURL.Path == "" || manifestURL.Path == "/" || strings.HasSuffix(manifestURL.Path, "/") {
				return cfg, fmt.Errorf("%s_MANIFEST_URL must identify an HTTPS file without credentials, query, fragment, encoded path, or whitespace", lane.prefix)
			}
		}
		if lane.target != "" && !semanticVersion.MatchString(lane.target) {
			return cfg, fmt.Errorf("%s_TARGET_VERSION must be MAJOR.MINOR.PATCH", lane.prefix)
		}
		if lane.target != "" && lane.manifest == "" {
			return cfg, fmt.Errorf("%s_TARGET_VERSION requires %s_MANIFEST_URL", lane.prefix, lane.prefix)
		}
	}
	if cfg.HistoryRetention < 0 {
		return cfg, errors.New("RCTL_RELAY_HISTORY_RETENTION must be 0 (disabled) or a positive duration")
	}
	if cfg.PublicPackagePath != "" && !strings.HasPrefix(cfg.PublicPackagePath, "/") {
		return cfg, errors.New("RCTL_RELAY_PUBLIC_PACKAGE must be an absolute container path")
	}
	if cfg.RootlessPackagePath != "" && !strings.HasPrefix(cfg.RootlessPackagePath, "/") {
		return cfg, errors.New("RCTL_RELAY_ROOTLESS_PACKAGE must be an absolute container path")
	}
	return cfg, nil
}

// validatePublicURL rejects RCTL_RELAY_PUBLIC_URL values that cannot be a
// browser origin. The relay serves from the root of its origin, and the value
// is compared with the Origin header and embedded in device packages, so a
// path, query, fragment, or credentials would otherwise be silently dropped
// and the deployment would serve a different URL than the operator wrote.
func validatePublicURL(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	switch {
	case err != nil, u.Host == "", u.Hostname() == "",
		u.Scheme != "http" && u.Scheme != "https":
		return errors.New("RCTL_RELAY_PUBLIC_URL must be an absolute http(s) URL with a host")
	case u.User != nil:
		return errors.New("RCTL_RELAY_PUBLIC_URL must not contain credentials")
	case u.Path != "" && u.Path != "/", u.RawPath != "":
		return errors.New("RCTL_RELAY_PUBLIC_URL must not contain a path; the relay serves from the origin root")
	case u.RawQuery != "", u.ForceQuery:
		return errors.New("RCTL_RELAY_PUBLIC_URL must not contain a query")
	case u.Fragment != "", strings.Contains(raw, "#"):
		return errors.New("RCTL_RELAY_PUBLIC_URL must not contain a fragment")
	case strings.Contains(u.Hostname(), "%"):
		return errors.New("RCTL_RELAY_PUBLIC_URL must not contain an IPv6 zone identifier")
	}
	if host := u.Hostname(); strings.Contains(host, ":") {
		if ip := net.ParseIP(host); ip != nil && ip.To4() != nil {
			return errors.New("RCTL_RELAY_PUBLIC_URL must not use an IPv4-mapped IPv6 literal")
		}
	}
	if p := u.Port(); p != "" {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			return errors.New("RCTL_RELAY_PUBLIC_URL has an invalid port")
		}
	}
	return nil
}

// canonicalPublicURL serializes the configured public origin the way a
// browser sends it in the Origin header: lowercase scheme and host, no path or
// trailing slash, a decimal port, and no default port (browsers omit :443 on
// https and :80 on http, so "https://rctl.example.com:443" must compare equal
// to "https://rctl.example.com" or every admin login would fail the
// same-origin check). IPv6 literals keep their brackets and use the
// compressed form browsers emit. loadConfig validates the value first; for a
// value that does not parse, the input is returned unchanged.
func canonicalPublicURL(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return raw
	}
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	if ip := net.ParseIP(host); ip != nil && ip.To4() == nil {
		host = ip.String()
	}
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if port := u.Port(); port != "" {
		// Compare the port numerically: a browser serializes ":0443" as the
		// default https port and drops it from the Origin header.
		n, err := strconv.Atoi(port)
		switch {
		case err != nil:
			host += ":" + port
		case (scheme == "https" && n == 443) || (scheme == "http" && n == 80):
		default:
			host += ":" + strconv.Itoa(n)
		}
	}
	return scheme + "://" + host
}

func getenv(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func getenvList(key string) []string {
	v := os.Getenv(key)
	if v == "" {
		return nil
	}
	var out []string
	for _, p := range strings.Split(v, ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func getenvBool(key string, fallback bool) bool {
	v := os.Getenv(key)
	if v == "" {
		return fallback
	}
	return v == "1" || strings.EqualFold(v, "true") || strings.EqualFold(v, "yes")
}

func getenvDuration(key string, fallback time.Duration) time.Duration {
	v := os.Getenv(key)
	if v == "" {
		return fallback
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return fallback
	}
	return d
}

func getenvInt64(key string, fallback int64) int64 {
	v := os.Getenv(key)
	if v == "" {
		return fallback
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return fallback
	}
	return n
}
