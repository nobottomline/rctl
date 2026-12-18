package relay

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"

	debversion "github.com/knqyf263/go-deb-version"
)

var (
	errDeviceBusy             = errors.New("device busy")
	errDeviceTimeout          = errors.New("device timeout")
	errDeviceResponseTooLarge = errors.New("device response too large")
	errDeviceResponseInvalid  = errors.New("device response invalid")
)

// deviceReply is a device HTTP response received over the device connection.
type deviceReply struct {
	Status int
	Body   []byte
}

// deviceHTTPRaw sends one fixed request over the authenticated device
// connection and returns the device's status and body, whatever the status.
func (s *server) deviceHTTPRaw(ctx context.Context, dc *deviceConn, method, path string, body []byte) (deviceReply, error) {
	requestID := randomPrefixedID("http_", 12)
	responseCh := make(chan httpTunnelResponse, 1)
	if !dc.registerHTTP(requestID, responseCh) {
		return deviceReply{}, errDeviceBusy
	}
	// The byte charge is held until this defer runs: the response is decoded
	// below while the handler still owns it, so the connection budget covers
	// the body for as long as it is live.
	defer dc.unregisterHTTP(requestID)
	request := httpTunnelRequest{
		Type: "http_request", ID: requestID, Method: method, Path: path,
		Headers: httpTunnelHeaders{Accept: "application/json", ContentType: "application/json"},
		Body:    base64.StdEncoding.EncodeToString(body),
	}
	writeCtx, cancel := context.WithTimeout(ctx, s.writeTimeout())
	err := dc.writeJSON(writeCtx, request)
	cancel()
	if err != nil {
		return deviceReply{}, err
	}
	timer := acquireTimer(s.tunnelTimeout())
	defer releaseTimer(timer)
	select {
	case response := <-responseCh:
		if response.Error == "device_response_too_large" {
			return deviceReply{}, errDeviceResponseTooLarge
		}
		if response.Error != "" {
			return deviceReply{}, errors.New(response.Error)
		}
		raw, err := base64.StdEncoding.DecodeString(response.Body)
		if err != nil {
			return deviceReply{}, errDeviceResponseInvalid
		}
		return deviceReply{Status: response.Status, Body: raw}, nil
	case <-timer.C:
		return deviceReply{}, errDeviceTimeout
	case <-ctx.Done():
		return deviceReply{}, ctx.Err()
	}
}

func (s *server) deviceHTTP(ctx context.Context, dc *deviceConn, method, path string, body []byte, dst any) error {
	reply, err := s.deviceHTTPRaw(ctx, dc, method, path, body)
	if err != nil {
		return err
	}
	if reply.Status < 200 || reply.Status >= 300 {
		return errors.New("device rejected request")
	}
	if dst != nil && json.Unmarshal(reply.Body, dst) != nil {
		return errors.New("device reply was not valid JSON")
	}
	return nil
}

func (s *server) handleUpdateDevice(w http.ResponseWriter, r *http.Request) {
	if s.cfg.UpdateManifestURL == "" && s.cfg.RootlessUpdateManifestURL == "" {
		writeErr(w, http.StatusServiceUnavailable, "update_manifest_not_configured")
		return
	}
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
	if !hasFeature(dc.features, "update.transactional") {
		writeErr(w, http.StatusConflict, "device_updater_not_supported")
		return
	}
	manifestURL, targetVersion := s.cfg.deviceUpdateCatalog(dc.features)
	if manifestURL == "" {
		writeErr(w, http.StatusServiceUnavailable, "update_manifest_not_configured")
		return
	}
	if targetVersion != "" && dc.updateVersion() == targetVersion {
		writeErr(w, http.StatusConflict, "device_already_current")
		return
	}
	if targetVersion != "" && !newerDeviceRelease(dc.updateVersion(), targetVersion) {
		writeErr(w, http.StatusConflict, "device_update_not_newer")
		return
	}
	var compatibilityError string
	_ = s.readerDB().QueryRowContext(r.Context(), `SELECT COALESCE(compatibility_error, '') FROM devices WHERE id=?`, deviceID).Scan(&compatibilityError)
	if compatibilityError != "" {
		writeErr(w, http.StatusConflict, compatibilityError)
		return
	}

	confirmationBody, _ := json.Marshal(map[string]string{
		"action": "device_update", "target": manifestURL,
	})
	var confirmation struct {
		Token string `json:"token"`
	}
	if err := s.deviceHTTP(r.Context(), dc, http.MethodPost, "/v1/confirmation", confirmationBody, &confirmation); err != nil || confirmation.Token == "" {
		writeErr(w, http.StatusBadGateway, "device_confirmation_failed")
		return
	}
	updateBody, _ := json.Marshal(map[string]string{
		"token": confirmation.Token, "manifest_url": manifestURL,
	})
	var result map[string]any
	if err := s.deviceHTTP(r.Context(), dc, http.MethodPost, "/v1/update", updateBody, &result); err != nil {
		writeErr(w, http.StatusBadGateway, "device_update_start_failed")
		return
	}
	s.audit(r, "admin_device_update_started", "device_id", deviceID, "job_id", result["job_id"])
	writeJSON(w, http.StatusAccepted, result)
}

// Never fall back to the rootful feed for a rootless device.
func (cfg config) deviceUpdateCatalog(features []string) (string, string) {
	if hasFeature(features, "update.transactional.rootless") {
		return cfg.RootlessUpdateManifestURL, cfg.RootlessUpdateTargetVersion
	}
	return cfg.UpdateManifestURL, cfg.UpdateTargetVersion
}

func newerDeviceRelease(current, target string) bool {
	installed, err := debversion.NewVersion(current)
	if err != nil {
		return false
	}
	candidate, err := debversion.NewVersion(target)
	return err == nil && candidate.GreaterThan(installed)
}

func (dc *deviceConn) updateVersion() string {
	if dc.packageVersion != "" {
		return dc.packageVersion
	}
	return dc.daemonVersion
}

func hasFeature(features []string, wanted string) bool {
	for _, feature := range features {
		if feature == wanted {
			return true
		}
	}
	return false
}
