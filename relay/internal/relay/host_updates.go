package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"mime"
	"net"
	"net/http"
	"time"
)

func (s *server) getHostUpdateClient(socketPath string) *http.Client {
	s.hostUpdateMu.Lock()
	defer s.hostUpdateMu.Unlock()
	if s.hostUpdateClient != nil && s.hostUpdateSocket == socketPath {
		return s.hostUpdateClient
	}
	if s.hostUpdateClient != nil {
		if tr, ok := s.hostUpdateClient.Transport.(*http.Transport); ok {
			tr.CloseIdleConnections()
		}
	}
	transport := &http.Transport{
		MaxIdleConns:        2,
		MaxIdleConnsPerHost: 2,
		IdleConnTimeout:     30 * time.Second,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", socketPath)
		},
	}
	s.hostUpdateSocket = socketPath
	s.hostUpdateClient = &http.Client{
		Transport:     transport,
		Timeout:       5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return s.hostUpdateClient
}

// The relay forwards only the supervisor's small fixed API, never an arbitrary
// URL or command. Each route names its supervisor path when it is registered,
// so the forwarded action never depends on how the request URL was spelled.
func (s *server) handleHostUpdateStatus(w http.ResponseWriter, r *http.Request) {
	s.forwardHostUpdate(w, r, "/status")
}

func (s *server) hostUpdateAction(path string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s.forwardHostUpdate(w, r, path)
	}
}

func (s *server) forwardHostUpdate(w http.ResponseWriter, r *http.Request, path string) {
	if s.cfg.HostUpdateSocket == "" {
		writeErr(w, http.StatusServiceUnavailable, "host_updates_not_managed")
		return
	}
	if r.Method == http.MethodPost {
		// Origin and authentication run in the route middleware; this handler
		// only validates the forwarded body's type.
		mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if err != nil || mediaType != "application/json" {
			writeErr(w, http.StatusForbidden, "invalid_update_origin")
			return
		}
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1024))
	if err != nil {
		writeErr(w, http.StatusBadRequest, "invalid_request")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	client := s.getHostUpdateClient(s.cfg.HostUpdateSocket)
	req, err := http.NewRequestWithContext(ctx, r.Method, "http://updater"+path, bytes.NewReader(raw))
	if err != nil {
		writeErr(w, http.StatusInternalServerError, "invalid_request")
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+s.cfg.AdminSecret)
	resp, err := client.Do(req)
	if err != nil {
		writeErr(w, http.StatusServiceUnavailable, "host_updater_unavailable")
		return
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, (64<<10)+1))
	if err != nil || len(body) > 64<<10 || !json.Valid(body) {
		writeErr(w, http.StatusBadGateway, "invalid_updater_response")
		return
	}
	if r.Method == http.MethodPost && resp.StatusCode == http.StatusOK {
		s.audit(r, "admin_host_update_request", "action", path)
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(resp.StatusCode)
	_, _ = w.Write(body)
}
