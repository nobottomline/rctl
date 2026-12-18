package relay

import (
	"context"
	"encoding/base64"
	"net/http"
	"strconv"

	"nhooyr.io/websocket"
)

type termOpenRequest struct {
	Type string `json:"type"`
	ID   string `json:"id"`
	Cols int    `json:"cols,omitempty"`
	Rows int    `json:"rows,omitempty"`
}

type termInputRequest struct {
	Type string `json:"type"`
	ID   string `json:"id"`
	Body string `json:"body,omitempty"`
}

type termCancelRequest struct {
	Type string `json:"type"`
	ID   string `json:"id"`
}

type termTunnelEvent struct {
	Type  string `json:"type"`
	ID    string `json:"id"`
	Body  string `json:"body,omitempty"`
	Error string `json:"error,omitempty"`
}

func (s *server) handleTunnelTermWS(w http.ResponseWriter, r *http.Request) {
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

	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: s.cfg.AllowInsecure})
	if err != nil {
		return
	}
	ws.SetReadLimit(s.cfg.ReadLimitBytes)
	defer ws.Close(websocket.StatusNormalClosure, "")

	termID := randomPrefixedID("term_", 12)
	eventCh := make(chan termTunnelEvent, 64)
	if !dc.registerTerm(termID, eventCh) {
		_ = ws.Close(websocket.StatusGoingAway, "device offline")
		return
	}
	opened := false
	defer func() {
		dc.unregisterTerm(termID)
		if opened {
			cancelCtx, cancel := context.WithTimeout(context.Background(), s.writeTimeout())
			_ = dc.writeJSON(cancelCtx, termCancelRequest{Type: "term_cancel", ID: termID})
			cancel()
		}
	}()

	cols, _ := strconv.Atoi(r.URL.Query().Get("cols"))
	rows, _ := strconv.Atoi(r.URL.Query().Get("rows"))
	ctx, cancel := context.WithTimeout(r.Context(), s.writeTimeout())
	err = dc.writeJSON(ctx, termOpenRequest{Type: "term_open", ID: termID, Cols: cols, Rows: rows})
	cancel()
	if err != nil {
		return
	}
	opened = true

	readCtx, stopRead := context.WithCancel(r.Context())
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		for {
			msgType, payload, err := ws.Read(readCtx)
			if err != nil {
				return
			}
			if msgType != websocket.MessageBinary && msgType != websocket.MessageText {
				continue
			}
			msg := termInputRequest{
				Type: "term_input",
				ID:   termID,
				Body: base64.StdEncoding.EncodeToString(payload),
			}
			writeCtx, cancel := context.WithTimeout(readCtx, s.writeTimeout())
			err = dc.writeJSON(writeCtx, msg)
			cancel()
			if err != nil {
				return
			}
		}
	}()
	defer func() {
		stopRead()
		_ = ws.Close(websocket.StatusNormalClosure, "")
		<-readDone
	}()

	for {
		select {
		case event, ok := <-eventCh:
			if !ok {
				return
			}
			switch event.Type {
			case "term_data":
				payload, bp, err := decodeBase64Pooled(event.Body)
				if err != nil {
					return
				}
				writeCtx, cancel := context.WithTimeout(r.Context(), s.writeTimeout())
				err = ws.Write(writeCtx, websocket.MessageBinary, payload)
				cancel()
				releaseB64Buf(bp)
				if err != nil {
					return
				}
			case "term_error":
				if event.Error != "" {
					writeCtx, cancel := context.WithTimeout(r.Context(), s.writeTimeout())
					_ = ws.Write(writeCtx, websocket.MessageText, []byte(event.Error))
					cancel()
				}
				return
			case "term_close":
				return
			}
		case <-readDone:
			return
		case <-r.Context().Done():
			return
		}
	}
}
