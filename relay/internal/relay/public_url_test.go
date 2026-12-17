package relay

import (
	"strings"
	"testing"
)

func TestCanonicalPublicURL(t *testing.T) {
	for _, tc := range []struct{ raw, want string }{
		{"https://rctl.example.com", "https://rctl.example.com"},
		{"https://rctl.example.com/", "https://rctl.example.com"},
		{"HTTPS://RCTL.Example.COM:443/", "https://rctl.example.com"},
		{"https://rctl.example.com:0443", "https://rctl.example.com"},
		{"https://rctl.example.com:8443/", "https://rctl.example.com:8443"},
		{"http://localhost:80", "http://localhost"},
		{"http://localhost:8080", "http://localhost:8080"},
		{"http://localhost:443", "http://localhost:443"},
		{"https://[::1]:443", "https://[::1]"},
		{"https://[2001:db8::1]:443/", "https://[2001:db8::1]"},
		{"https://[::1]:8443", "https://[::1]:8443"},
		{"https://[2001:DB8:0:0::1]", "https://[2001:db8::1]"},
		{"http://[::1]:80/", "http://[::1]"},
		{"https://192.0.2.10:443", "https://192.0.2.10"},
	} {
		if got := canonicalPublicURL(tc.raw); got != tc.want {
			t.Errorf("canonicalPublicURL(%q) = %q, want %q", tc.raw, got, tc.want)
		}
	}
}

func setRelaySecrets(t *testing.T) {
	t.Helper()
	t.Setenv("RCTL_RELAY_ADMIN_SECRET", strings.Repeat("a", 32))
	t.Setenv("RCTL_RELAY_SESSION_SECRET", strings.Repeat("s", 32))
}

// The canonical public URL feeds both the Origin comparison and the relay URL
// written into device packages, so an IPv6 literal must keep its brackets in
// both places.
func TestLoadConfigCanonicalizesIPv6PublicURL(t *testing.T) {
	setRelaySecrets(t)
	for _, tc := range []struct{ raw, origin, device string }{
		{"https://[::1]:443", "https://[::1]", "wss://[::1]/device"},
		{"https://[2001:db8::1]:443/", "https://[2001:db8::1]", "wss://[2001:db8::1]/device"},
		{"https://[::1]:8443", "https://[::1]:8443", "wss://[::1]:8443/device"},
		{"https://rctl.example.com:443/", "https://rctl.example.com", "wss://rctl.example.com/device"},
	} {
		t.Setenv("RCTL_RELAY_PUBLIC_URL", tc.raw)
		cfg, err := loadConfig()
		if err != nil {
			t.Fatalf("%q: %v", tc.raw, err)
		}
		if cfg.PublicURL != tc.origin {
			t.Errorf("%q: PublicURL = %q, want %q", tc.raw, cfg.PublicURL, tc.origin)
		}
		s := &server{cfg: cfg}
		if got := s.deviceWebSocketURL(); got != tc.device {
			t.Errorf("%q: deviceWebSocketURL = %q, want %q", tc.raw, got, tc.device)
		}
		if !s.publicOriginMatches(tc.origin) {
			t.Errorf("%q: browser origin %q rejected", tc.raw, tc.origin)
		}
	}
}

// A public URL with a path, query, fragment, or credentials cannot be a
// browser origin; loadConfig refuses it instead of stripping the extra parts
// and serving a URL the operator did not write.
func TestLoadConfigRejectsNonOriginPublicURL(t *testing.T) {
	setRelaySecrets(t)
	for _, raw := range []string{
		"https://rctl.example.com/relay",
		"https://rctl.example.com/relay/",
		"https://rctl.example.com/?",
		"https://rctl.example.com/?next=1",
		"https://rctl.example.com#admin",
		"https://rctl.example.com/#",
		"https://admin:secret@rctl.example.com",
		"https://admin@rctl.example.com",
		"https://[::1]:443/admin",
		"https://[fe80::1%25en0]",
		"https://[::ffff:1.2.3.4]",
		"https://rctl.example.com:99999",
		"ftp://rctl.example.com",
		"rctl.example.com",
		"https://",
	} {
		t.Setenv("RCTL_RELAY_PUBLIC_URL", raw)
		if _, err := loadConfig(); err == nil || !strings.Contains(err.Error(), "RCTL_RELAY_PUBLIC_URL") {
			t.Errorf("loadConfig accepted public URL %q (err=%v)", raw, err)
		}
	}
	for _, raw := range []string{"https://rctl.example.com", "https://rctl.example.com/", "https://[::1]"} {
		t.Setenv("RCTL_RELAY_PUBLIC_URL", raw)
		if _, err := loadConfig(); err != nil {
			t.Errorf("loadConfig rejected origin-only public URL %q: %v", raw, err)
		}
	}
}
