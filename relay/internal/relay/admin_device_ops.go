package relay

import (
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
)

// Typed device operations give a relay administrator a fixed set of daemon
// paths instead of a generic tunnel (protocol/controller-admin-v1.md). Device
// output reaches the client only as bounded JSON or a short error code.

const deviceOperationReplyMax = 1 << 20

var deviceErrorCode = regexp.MustCompile(`^[a-z][a-z0-9_]{0,63}$`)

// operationDevice resolves the target device, checking presence before
// approval in the same order as the browser tunnel.
func (s *server) operationDevice(w http.ResponseWriter, r *http.Request) (*deviceConn, bool) {
	id := r.PathValue("id")
	dc := s.getDevice(id)
	if dc == nil {
		writeErr(w, http.StatusNotFound, "device_offline")
		return nil, false
	}
	if !s.deviceApproved(r.Context(), id) {
		writeErr(w, http.StatusForbidden, "device_not_approved")
		return nil, false
	}
	return dc, true
}

func (s *server) deviceReadOperation(path string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		dc, ok := s.operationDevice(w, r)
		if !ok {
			return
		}
		reply, err := s.deviceHTTPRaw(r.Context(), dc, http.MethodGet, path, nil)
		if err != nil {
			writeDeviceTransportError(w, err)
			return
		}
		writeDeviceReply(w, reply)
	}
}

func (s *server) handleDeviceLocalAccess(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Enabled *bool `json:"enabled"`
	}
	if readStrictJSON(r, &req) != nil || req.Enabled == nil {
		writeErr(w, http.StatusBadRequest, "invalid_local_access_request")
		return
	}
	dc, ok := s.operationDevice(w, r)
	if !ok {
		return
	}
	if !hasFeature(dc.features, "network.local_access_policy") {
		writeErr(w, http.StatusConflict, "device_local_access_not_supported")
		return
	}
	mode := "relay-only"
	if *req.Enabled {
		mode = "lan"
	}
	reply, ok := s.confirmedDeviceMutation(w, r, dc, "local_access", mode, "/v1/local_access", map[string]any{"enabled": *req.Enabled})
	if !ok {
		return
	}
	if successStatus(reply.Status) {
		s.audit(r, "admin_device_local_access_changed", "device_id", r.PathValue("id"), "mode", mode)
	}
	writeDeviceReply(w, reply)
}

func (s *server) handleDeviceRespring(w http.ResponseWriter, r *http.Request) {
	// Decoding JSON null into a struct is a no-op, so an empty map is what
	// proves the body is exactly {}.
	var req map[string]json.RawMessage
	if readStrictJSON(r, &req) != nil || req == nil || len(req) != 0 {
		writeErr(w, http.StatusBadRequest, "invalid_respring_request")
		return
	}
	dc, ok := s.operationDevice(w, r)
	if !ok {
		return
	}
	reply, ok := s.confirmedDeviceMutation(w, r, dc, "respring", "SpringBoard", "/v1/respring", map[string]any{})
	if !ok {
		return
	}
	if successStatus(reply.Status) {
		s.audit(r, "admin_device_respring_requested", "device_id", r.PathValue("id"))
	}
	writeDeviceReply(w, reply)
}

// confirmedDeviceMutation obtains a single-use daemon confirmation for
// action/target and spends it at once on the fixed mutation path. The token
// never leaves the relay and is never logged. It reports false after writing
// a failure response.
func (s *server) confirmedDeviceMutation(w http.ResponseWriter, r *http.Request, dc *deviceConn, action, target, path string, fields map[string]any) (deviceReply, bool) {
	request, _ := json.Marshal(map[string]string{"action": action, "target": target})
	reply, err := s.deviceHTTPRaw(r.Context(), dc, http.MethodPost, "/v1/confirmation", request)
	if err != nil {
		writeDeviceTransportError(w, err)
		return deviceReply{}, false
	}
	if !successStatus(reply.Status) {
		writeDeviceReply(w, reply)
		return deviceReply{}, false
	}
	var confirmation struct {
		Token string `json:"token"`
	}
	if len(reply.Body) > deviceOperationReplyMax || json.Unmarshal(reply.Body, &confirmation) != nil ||
		confirmation.Token == "" || len(confirmation.Token) > 128 {
		writeErr(w, http.StatusBadGateway, "device_confirmation_failed")
		return deviceReply{}, false
	}
	fields["token"] = confirmation.Token
	request, _ = json.Marshal(fields)
	reply, err = s.deviceHTTPRaw(r.Context(), dc, http.MethodPost, path, request)
	if err != nil {
		writeDeviceTransportError(w, err)
		return deviceReply{}, false
	}
	return reply, true
}

func writeDeviceTransportError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, errDeviceTimeout):
		writeErr(w, http.StatusGatewayTimeout, "device_timeout")
	case errors.Is(err, errDeviceBusy):
		w.Header().Set("Retry-After", "1")
		writeErr(w, http.StatusServiceUnavailable, "device_busy")
	case errors.Is(err, errDeviceResponseTooLarge):
		writeErr(w, http.StatusBadGateway, "device_response_too_large")
	case errors.Is(err, errDeviceResponseInvalid):
		writeErr(w, http.StatusBadGateway, "invalid_device_response")
	default:
		writeErr(w, http.StatusBadGateway, "device_unreachable")
	}
}

// writeDeviceReply applies the typed-operation reply rules. A device 401 is
// reported as a gateway failure because on this API it would be
// indistinguishable from the controller's own credential being rejected.
func writeDeviceReply(w http.ResponseWriter, reply deviceReply) {
	switch {
	case successStatus(reply.Status):
		if len(reply.Body) > deviceOperationReplyMax {
			writeErr(w, http.StatusBadGateway, "device_response_too_large")
			return
		}
		if !json.Valid(reply.Body) {
			writeErr(w, http.StatusBadGateway, "invalid_device_response")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(reply.Status)
		_, _ = w.Write(reply.Body)
	case reply.Status == http.StatusUnauthorized:
		writeErr(w, http.StatusBadGateway, deviceErrorCodeOf(reply.Body, "device_rejected_request"))
	case reply.Status >= 400 && reply.Status < 500:
		writeErr(w, reply.Status, deviceErrorCodeOf(reply.Body, "device_rejected_request"))
	case reply.Status == http.StatusGatewayTimeout:
		writeErr(w, http.StatusGatewayTimeout, "device_timeout")
	case reply.Status >= 500 && reply.Status < 600:
		writeErr(w, http.StatusBadGateway, deviceErrorCodeOf(reply.Body, "device_failed"))
	default:
		writeErr(w, http.StatusBadGateway, "invalid_device_response")
	}
}

// deviceErrorCodeOf passes through a device's {"error": "..."} only when it is
// a short snake_case code; free-form device text stays inside the relay.
func deviceErrorCodeOf(body []byte, fallback string) string {
	if len(body) > deviceOperationReplyMax {
		return fallback
	}
	var reply struct {
		Error string `json:"error"`
	}
	if json.Unmarshal(body, &reply) != nil || !deviceErrorCode.MatchString(reply.Error) {
		return fallback
	}
	return reply.Error
}

func successStatus(status int) bool {
	return status >= 200 && status < 300
}
