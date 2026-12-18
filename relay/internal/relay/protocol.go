package relay

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"nhooyr.io/websocket"
)

type apiError struct {
	Error string `json:"error"`
}

const (
	maxPooledJSONBufBytes = 64 << 10
	maxPooledB64BufBytes  = 512 << 10
)

type pooledJSONEncoder struct {
	buf bytes.Buffer
	enc *json.Encoder
}

var jsonBufPool = sync.Pool{
	New: func() any {
		p := &pooledJSONEncoder{}
		p.buf.Grow(512)
		p.enc = json.NewEncoder(&p.buf)
		return p
	},
}

func acquireJSONEncoder() *pooledJSONEncoder {
	p := jsonBufPool.Get().(*pooledJSONEncoder)
	p.buf.Reset()
	return p
}

func releaseJSONEncoder(p *pooledJSONEncoder) {
	if p.buf.Cap() <= maxPooledJSONBufBytes {
		p.buf.Reset()
		jsonBufPool.Put(p)
	}
}

var timerPool = sync.Pool{}

func acquireTimer(d time.Duration) *time.Timer {
	if t, ok := timerPool.Get().(*time.Timer); ok {
		t.Reset(d)
		return t
	}
	return time.NewTimer(d)
}

func releaseTimer(t *time.Timer) {
	if !t.Stop() {
		select {
		case <-t.C:
		default:
		}
	}
	timerPool.Put(t)
}

type b64DecodeScratch struct {
	dst   []byte
	chunk [4096]byte
}

var b64DecodeBufPool = sync.Pool{
	New: func() any {
		return &b64DecodeScratch{dst: make([]byte, 0, 4096)}
	},
}

func releaseB64Buf(sc *b64DecodeScratch) {
	if sc == nil {
		return
	}
	if cap(sc.dst) <= maxPooledB64BufBytes {
		sc.dst = sc.dst[:0]
		b64DecodeBufPool.Put(sc)
	}
}

// decodeBase64Pooled decodes standard base64 into a pooled byte slice without
// allocating an intermediate []byte(s) copy or zeroing a stack scratch array.
// Callers must call releaseB64Buf(sc) after consuming the returned slice.
func decodeBase64Pooled(s string) ([]byte, *b64DecodeScratch, error) {
	if len(s) == 0 {
		return nil, nil, nil
	}
	if len(s) > 4096 && len(s)%4 != 0 {
		out, err := base64.StdEncoding.DecodeString(s)
		return out, nil, err
	}
	decodedCap := base64.StdEncoding.DecodedLen(len(s))
	sc := b64DecodeBufPool.Get().(*b64DecodeScratch)
	var dst []byte
	if decodedCap <= maxPooledB64BufBytes {
		if cap(sc.dst) < decodedCap {
			sc.dst = make([]byte, decodedCap)
		}
		dst = sc.dst[:decodedCap]
	} else {
		dst = make([]byte, decodedCap)
	}

	orig := s
	outPos := 0
	for len(s) > len(sc.chunk) {
		copy(sc.chunk[:], s[:len(sc.chunk)])
		n, err := base64.StdEncoding.Decode(dst[outPos:], sc.chunk[:])
		if err != nil || n != 3072 {
			releaseB64Buf(sc)
			out, fbErr := base64.StdEncoding.DecodeString(orig)
			return out, nil, fbErr
		}
		outPos += n
		s = s[len(sc.chunk):]
	}
	nIn := copy(sc.chunk[:], s)
	n, err := base64.StdEncoding.Decode(dst[outPos:], sc.chunk[:nIn])
	if err != nil {
		releaseB64Buf(sc)
		return nil, nil, err
	}
	if decodedCap > maxPooledB64BufBytes {
		releaseB64Buf(sc)
		return dst[:outPos+n], nil, nil
	}
	return dst[:outPos+n], sc, nil
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	p := acquireJSONEncoder()
	_ = p.enc.Encode(v)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(p.buf.Bytes())
	releaseJSONEncoder(p)
}

func writeErr(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, apiError{Error: msg})
}

func writeText(w http.ResponseWriter, status int, contentType string, body string) {
	w.Header().Set("Content-Type", contentType)
	w.WriteHeader(status)
	_, _ = io.WriteString(w, body)
}

func readJSON(r *http.Request, v any) error {
	defer r.Body.Close()
	return json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(v)
}

func readStrictJSON(r *http.Request, v any) error {
	defer r.Body.Close()
	decoder := json.NewDecoder(io.LimitReader(r.Body, 1<<20))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(v); err != nil {
		return err
	}
	var trailing any
	if err := decoder.Decode(&trailing); err != io.EOF {
		if err == nil {
			return io.ErrUnexpectedEOF
		}
		return err
	}
	return nil
}

func wsjsonRead(ctx context.Context, ws *websocket.Conn, v any) error {
	_, payload, err := ws.Read(ctx)
	if err != nil {
		return err
	}
	return json.Unmarshal(payload, v)
}

func wsjsonWrite(ctx context.Context, ws *websocket.Conn, v any) error {
	p := acquireJSONEncoder()
	err := p.enc.Encode(v)
	if err != nil {
		releaseJSONEncoder(p)
		return err
	}
	payload := p.buf.Bytes()
	if len(payload) > 0 && payload[len(payload)-1] == '\n' {
		payload = payload[:len(payload)-1]
	}
	err = ws.Write(ctx, websocket.MessageText, payload)
	releaseJSONEncoder(p)
	return err
}

func bearerToken(r *http.Request) string {
	h := r.Header.Get("Authorization")
	if !strings.HasPrefix(h, "Bearer ") {
		return ""
	}
	return strings.TrimSpace(strings.TrimPrefix(h, "Bearer "))
}
