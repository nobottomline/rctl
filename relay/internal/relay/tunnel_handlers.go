package relay

import (
	"context"
	"encoding/base64"
	"io"
	"net/http"
	"strings"
	"time"
)

type httpTunnelHeaders struct {
	Accept      string `json:"accept"`
	ContentType string `json:"content-type"`
}

type httpTunnelRequest struct {
	Type    string            `json:"type"`
	ID      string            `json:"id"`
	Method  string            `json:"method"`
	Path    string            `json:"path"`
	Headers httpTunnelHeaders `json:"headers"`
	Body    string            `json:"body,omitempty"`
}

type httpTunnelResponse struct {
	Type        string `json:"type"`
	ID          string `json:"id"`
	Status      int    `json:"status"`
	ContentType string `json:"content_type,omitempty"`
	Body        string `json:"body,omitempty"`
	Error       string `json:"error,omitempty"`
}

func (s *server) handleTunnelHTTP(w http.ResponseWriter, r *http.Request) {
	deviceID := r.PathValue("id")
	dc := s.getDevice(deviceID)
	if dc == nil {
		writeErr(w, http.StatusNotFound, "device_offline")
		return
	}
	if !s.deviceApproved(r.Context(), deviceID) {
		writeErr(w, http.StatusForbidden, "device_not_approved")
		return
	}

	var encodedBody string
	if r.Body != nil && r.Body != http.NoBody && r.ContentLength != 0 {
		body, err := io.ReadAll(io.LimitReader(r.Body, s.cfg.TunnelMaxBody+1))
		_ = r.Body.Close()
		if err != nil {
			writeErr(w, http.StatusBadRequest, "body_read_failed")
			return
		}
		if int64(len(body)) > s.cfg.TunnelMaxBody {
			writeErr(w, http.StatusRequestEntityTooLarge, "body_too_large")
			return
		}
		if len(body) > 0 {
			encodedBody = base64.StdEncoding.EncodeToString(body)
		}
	} else if r.Body != nil {
		_ = r.Body.Close()
	}

	path := "/" + strings.TrimPrefix(r.PathValue("path"), "/")
	if r.URL.RawQuery != "" {
		path += "?" + r.URL.RawQuery
	}

	requestID := randomPrefixedID("http_", 12)
	responseCh := make(chan httpTunnelResponse, 1)
	if !dc.registerHTTP(requestID, responseCh) {
		writeErr(w, http.StatusServiceUnavailable, "device_busy")
		return
	}
	defer dc.unregisterHTTP(requestID)

	msg := httpTunnelRequest{
		Type:   "http_request",
		ID:     requestID,
		Method: r.Method,
		Path:   path,
		Headers: httpTunnelHeaders{
			Accept:      r.Header.Get("Accept"),
			ContentType: r.Header.Get("Content-Type"),
		},
		Body: encodedBody,
	}

	ctx, cancel := context.WithTimeout(r.Context(), s.writeTimeout())
	err := dc.writeJSON(ctx, msg)
	cancel()
	if err != nil {
		writeErr(w, http.StatusBadGateway, "device_write_failed")
		return
	}

	timer := acquireTimer(s.tunnelTimeout())
	defer releaseTimer(timer)

	select {
	case response := <-responseCh:
		// Bound the client write before any reply leaves the handler —
		// including error replies, which a device can size in the megabytes: a
		// client that stops reading would otherwise hold its admission slot
		// and byte charge (released by the deferred unregisterHTTP)
		// indefinitely, starving the device's tunnel budget. The server's own
		// WriteTimeout stays off so WebSocket and stream tunnels keep their
		// long-lived connections.
		_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(s.tunnelTimeout()))
		if response.Error != "" {
			writeErr(w, http.StatusBadGateway, response.Error)
			return
		}
		payload, bp, err := decodeBase64Pooled(response.Body)
		if err != nil {
			writeErr(w, http.StatusBadGateway, "bad_device_response")
			return
		}
		status := response.Status
		if status < 100 || status > 599 {
			status = http.StatusBadGateway
		}
		if response.ContentType != "" {
			w.Header().Set("Content-Type", response.ContentType)
		}
		w.WriteHeader(status)
		if len(payload) > 0 {
			_, _ = w.Write(payload)
		}
		releaseB64Buf(bp)
	case <-timer.C:
		writeErr(w, http.StatusGatewayTimeout, "device_timeout")
	case <-r.Context().Done():
		return
	}
}
