package relay

import (
	"context"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

const streamBinaryChunkSize = 64 << 10

var streamChunkBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, streamBinaryChunkSize)
		return &b
	},
}

type streamOpenRequest struct {
	Type      string `json:"type"`
	ID        string `json:"id"`
	Path      string `json:"path"`
	StreamURL string `json:"stream_url,omitempty"`
}

type streamCancelRequest struct {
	Type string `json:"type"`
	ID   string `json:"id"`
}

type streamTunnelEvent struct {
	Type               string  `json:"type"`
	ID                 string  `json:"id"`
	Status             int     `json:"status,omitempty"`
	ContentType        string  `json:"content_type,omitempty"`
	ContentDisposition string  `json:"content_disposition,omitempty"`
	ContentLength      *int64  `json:"content_length,omitempty"`
	Body               string  `json:"body,omitempty"`
	BodyBytes          []byte  `json:"-"`
	poolBuf            *[]byte `json:"-"`
	Error              string  `json:"error,omitempty"`
}

func (e *streamTunnelEvent) release() {
	if e.poolBuf != nil {
		streamChunkBufPool.Put(e.poolBuf)
		e.poolBuf = nil
		e.BodyBytes = nil
	}
}

func safeStreamHeader(value string) bool {
	if len(value) == 0 || len(value) > 1024 {
		return false
	}
	for i := 0; i < len(value); i++ {
		if value[i] < 0x20 || value[i] == 0x7f {
			return false
		}
	}
	return true
}

func applyStreamMetadata(header http.Header, event streamTunnelEvent) {
	if safeStreamHeader(event.ContentType) {
		header.Set("Content-Type", event.ContentType)
	}
	if safeStreamHeader(event.ContentDisposition) {
		header.Set("Content-Disposition", event.ContentDisposition)
	}
	if event.ContentLength != nil && *event.ContentLength >= 0 {
		header.Set("Content-Length", strconv.FormatInt(*event.ContentLength, 10))
	}
}

func (s *server) handleTunnelStream(w http.ResponseWriter, r *http.Request) {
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

	path := "/" + strings.TrimPrefix(r.PathValue("path"), "/")
	if r.URL.RawQuery != "" {
		path += "?" + r.URL.RawQuery
	}

	streamID := randomPrefixedID("stream_", 12)
	eventCh := make(chan streamTunnelEvent, 32)
	if !dc.registerStream(streamID, eventCh) {
		writeErr(w, http.StatusNotFound, "device_offline")
		return
	}
	opened := false
	defer func() {
		dc.unregisterStream(streamID)
		// Drain any unread pooled chunks so buffers return promptly to the pool.
		for {
			select {
			case ev, ok := <-eventCh:
				if !ok {
					goto drained
				}
				ev.release()
			default:
				goto drained
			}
		}
	drained:
		if opened {
			cancelCtx, cancel := context.WithTimeout(context.Background(), s.writeTimeout())
			_ = dc.writeJSON(cancelCtx, streamCancelRequest{Type: "stream_cancel", ID: streamID})
			cancel()
		}
	}()

	ctx, cancel := context.WithTimeout(r.Context(), s.writeTimeout())
	err := dc.writeJSON(ctx, streamOpenRequest{Type: "stream_open", ID: streamID, Path: path, StreamURL: s.deviceStreamWebSocketURL(streamID)})
	cancel()
	if err != nil {
		writeErr(w, http.StatusBadGateway, "device_write_failed")
		return
	}
	opened = true

	var started bool
	var flusher http.Flusher
	if f, ok := w.(http.Flusher); ok {
		flusher = f
	}
	rc := http.NewResponseController(w)
	chunkWriteTimeout := max(s.tunnelTimeout(), 30*time.Second)

	startTimer := acquireTimer(s.streamStartTimeout())
	defer releaseTimer(startTimer)
	startTimerCh := startTimer.C

	for {
		select {
		case event, ok := <-eventCh:
			if !ok {
				return
			}
			switch event.Type {
			case "stream_start":
				if event.Error != "" {
					writeErr(w, http.StatusBadGateway, event.Error)
					return
				}
				status := event.Status
				if status < 100 || status > 599 {
					status = http.StatusOK
				}
				applyStreamMetadata(w.Header(), event)
				w.Header().Set("Cache-Control", "no-store")
				w.WriteHeader(status)
				if flusher != nil {
					flusher.Flush()
				}
				started = true
				startTimer.Stop()
				startTimerCh = nil
			case "stream_chunk":
				if !started {
					event.release()
					continue
				}
				payload := event.BodyBytes
				var bp *b64DecodeScratch
				if payload == nil {
					var err error
					payload, bp, err = decodeBase64Pooled(event.Body)
					if err != nil {
						event.release()
						return
					}
				}
				_ = rc.SetWriteDeadline(time.Now().Add(chunkWriteTimeout))
				_, writeErr := w.Write(payload)
				releaseB64Buf(bp)
				event.release()
				if writeErr != nil {
					return
				}
				if flusher != nil {
					flusher.Flush()
				}
			case "stream_end":
				return
			default:
				event.release()
			}
		case <-startTimerCh:
			writeErr(w, http.StatusGatewayTimeout, "stream_start_timeout")
			return
		case <-r.Context().Done():
			return
		}
	}
}
