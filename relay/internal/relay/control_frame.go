package relay

import (
	"bytes"
	"encoding/binary"
	"strconv"
)

// scannedControlFrame holds zero-copy views into a top-level device control
// JSON object. Any frame with escapes, non-ASCII in control strings, duplicate
// keys, or complex fields sets fallback=true so handleControlMessage falls back
// to encoding/json with 100% RFC 8259 fidelity.
type scannedControlFrame struct {
	msgType     []byte
	id          []byte
	data        []byte
	body        []byte
	kind        []byte
	payload     []byte
	errMsg      []byte
	contentType []byte
	status      int
	hasStatus   bool
}

const (
	frameFieldType uint16 = 1 << iota
	frameFieldID
	frameFieldData
	frameFieldBody
	frameFieldKind
	frameFieldPayload
	frameFieldError
	frameFieldContentType
	frameFieldStatus
)

// isPlainASCIIJSONString reports whether s contains only printable ASCII
// characters that require no JSON unescaping (0x20..0x7e excluding '"' and '\').
// Caller has already terminated s at the closing '"'.
func isPlainASCIIJSONString(s []byte) bool {
	i := 0
	for i+8 <= len(s) {
		w := binary.LittleEndian.Uint64(s[i:])
		// 1. Any byte >= 0x80?
		if w&0x8080808080808080 != 0 {
			return false
		}
		// 2. With every byte in [0x00..0x7f], adding 0x60 sets bit 7 iff byte >= 0x20
		// without ever carrying into the next byte lane (0x7f+0x60 = 0xdf <= 0xff).
		if (w+0x6060606060606060)&0x8080808080808080 != 0x8080808080808080 {
			return false
		}
		// 3. Any byte == '\\' (0x5c)?
		x := w ^ 0x5c5c5c5c5c5c5c5c
		if (x-0x0101010101010101)&^x&0x8080808080808080 != 0 {
			return false
		}
		i += 8
	}
	for ; i < len(s); i++ {
		c := s[i]
		if c < 0x20 || c >= 0x80 || c == '\\' {
			return false
		}
	}
	return true
}

func skipJSONWS(data []byte, i int) int {
	for i < len(data) {
		switch data[i] {
		case ' ', '\t', '\r', '\n':
			i++
		default:
			return i
		}
	}
	return i
}

// scanPlainJSONString scans a JSON string starting at data[i] == '"'.
// Returns (content, nextIndex, fallback, valid).
func scanPlainJSONString(data []byte, i int) ([]byte, int, bool, bool) {
	if i >= len(data) || data[i] != '"' {
		return nil, i, false, false
	}
	start := i + 1
	endRel := bytes.IndexByte(data[start:], '"')
	if endRel < 0 {
		return nil, i, false, false
	}
	content := data[start : start+endRel]
	if isPlainASCIIJSONString(content) {
		return content, start + endRel + 1, false, true
	}
	// Contains escape, control byte, or non-ASCII: defer to encoding/json.
	return nil, i, true, false
}

func skipJSONScalar(data []byte, i int) (int, bool, bool) {
	if i >= len(data) {
		return i, false, false
	}
	switch data[i] {
	case '"':
		return skipJSONString(data, i)
	case 't':
		if i+4 <= len(data) && string(data[i:i+4]) == "true" {
			return i + 4, false, true
		}
		return i, false, false
	case 'f':
		if i+5 <= len(data) && string(data[i:i+5]) == "false" {
			return i + 5, false, true
		}
		return i, false, false
	case 'n':
		if i+4 <= len(data) && string(data[i:i+4]) == "null" {
			return i + 4, false, true
		}
		return i, false, false
	default:
		if data[i] == '-' || (data[i] >= '0' && data[i] <= '9') {
			return skipJSONNumber(data, i)
		}
		return i, false, false
	}
}

// skipJSONValue advances past one syntactically valid JSON value starting at i.
// Returns (endIndex, fallback, valid). For strings/objects/arrays with complex
// escapes, it still scans cleanly so raw payloads (like SDP with \r\n) stay on
// the fast path.
func skipJSONValue(data []byte, i int) (int, bool, bool) {
	if i >= len(data) {
		return i, false, false
	}
	if data[i] == '{' || data[i] == '[' {
		return skipJSONContainer(data, i)
	}
	return skipJSONScalar(data, i)
}

func skipJSONString(data []byte, i int) (int, bool, bool) {
	if i >= len(data) || data[i] != '"' {
		return i, false, false
	}
	i++
	if endRel := bytes.IndexByte(data[i:], '"'); endRel >= 0 {
		if isPlainASCIIJSONString(data[i : i+endRel]) {
			return i + endRel + 1, false, true
		}
	}
	for i < len(data) {
		c := data[i]
		if c == '"' {
			return i + 1, false, true
		}
		if c < 0x20 {
			return i, false, false
		}
		if c == '\\' {
			i++
			if i >= len(data) {
				return i, false, false
			}
			switch data[i] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				i++
			case 'u':
				// Defer unicode escape validation to encoding/json.
				return i, true, false
			default:
				return i, false, false
			}
			continue
		}
		i++
	}
	return i, false, false
}

func skipJSONNumber(data []byte, i int) (int, bool, bool) {
	if i < len(data) && data[i] == '-' {
		i++
	}
	if i >= len(data) {
		return i, false, false
	}
	if data[i] == '0' {
		i++
	} else if data[i] >= '1' && data[i] <= '9' {
		for i < len(data) && data[i] >= '0' && data[i] <= '9' {
			i++
		}
	} else {
		return i, false, false
	}
	if i < len(data) && data[i] == '.' {
		i++
		if i >= len(data) || data[i] < '0' || data[i] > '9' {
			return i, false, false
		}
		for i < len(data) && data[i] >= '0' && data[i] <= '9' {
			i++
		}
	}
	if i < len(data) && (data[i] == 'e' || data[i] == 'E') {
		i++
		if i < len(data) && (data[i] == '+' || data[i] == '-') {
			i++
		}
		if i >= len(data) || data[i] < '0' || data[i] > '9' {
			return i, false, false
		}
		for i < len(data) && data[i] >= '0' && data[i] <= '9' {
			i++
		}
	}
	return i, false, true
}

func skipJSONContainer(data []byte, i int) (int, bool, bool) {
	// Iterative stack up to depth 32; deeper nesting falls back to encoding/json.
	var stack [32]byte
	depth := 0
	for i < len(data) {
		i = skipJSONWS(data, i)
		if i >= len(data) {
			return i, false, false
		}
		// Inside an object, the element position MUST begin with a JSON string key
		// followed by ':'. Rejecting containers/scalars here prevents accepting
		// malformed objects like {{"a":1}:2}.
		if depth > 0 && stack[depth-1] == '}' {
			var fb, ok bool
			i, fb, ok = skipJSONString(data, i)
			if !ok {
				return i, fb, false
			}
			i = skipJSONWS(data, i)
			if i >= len(data) || data[i] != ':' {
				return i, false, false
			}
			i = skipJSONWS(data, i+1)
			if i >= len(data) {
				return i, false, false
			}
		}

		// Now positioned strictly at a value (root, array element, or object value).
		if data[i] == '{' {
			if depth >= len(stack) {
				return i, true, false
			}
			stack[depth] = '}'
			depth++
			i = skipJSONWS(data, i+1)
			if i < len(data) && data[i] == '}' {
				depth--
				i++
				if depth == 0 {
					return i, false, true
				}
				goto afterValue
			}
			continue
		}
		if data[i] == '[' {
			if depth >= len(stack) {
				return i, true, false
			}
			stack[depth] = ']'
			depth++
			i = skipJSONWS(data, i+1)
			if i < len(data) && data[i] == ']' {
				depth--
				i++
				if depth == 0 {
					return i, false, true
				}
				goto afterValue
			}
			continue
		}

		{
			var fb, ok bool
			i, fb, ok = skipJSONScalar(data, i)
			if !ok {
				return i, fb, false
			}
		}

	afterValue:
		for depth > 0 {
			i = skipJSONWS(data, i)
			if i >= len(data) {
				return i, false, false
			}
			if data[i] == ',' {
				i++
				break
			}
			if data[i] == stack[depth-1] {
				depth--
				i++
				if depth == 0 {
					return i, false, true
				}
				continue
			}
			return i, false, false
		}
	}
	return i, false, false
}

func scanControlFrame(data []byte) (scannedControlFrame, bool, bool) {
	var f scannedControlFrame
	var seen uint16

	i := skipJSONWS(data, 0)
	if i >= len(data) || data[i] != '{' {
		return f, false, false
	}
	i = skipJSONWS(data, i+1)
	if i >= len(data) {
		return f, false, false
	}
	if data[i] == '}' {
		i = skipJSONWS(data, i+1)
		return f, false, i == len(data)
	}

	for {
		key, next, fb, ok := scanPlainJSONString(data, i)
		if !ok {
			return f, fb, false
		}
		// Any uppercase letter in a key could match a struct field case-insensitively
		// under encoding/json; defer to fallback.
		for k := 0; k < len(key); k++ {
			if key[k] >= 'A' && key[k] <= 'Z' {
				return f, true, false
			}
		}
		i = skipJSONWS(data, next)
		if i >= len(data) || data[i] != ':' {
			return f, false, false
		}
		i = skipJSONWS(data, i+1)
		if i >= len(data) {
			return f, false, false
		}

		switch string(key) {
		case "type":
			if seen&frameFieldType != 0 {
				return f, true, false
			}
			seen |= frameFieldType
			val, n, fb, ok := scanPlainJSONString(data, i)
			if !ok {
				if fb {
					return f, true, false
				}
				return f, true, false
			}
			f.msgType = val
			i = n
		case "id":
			if seen&frameFieldID != 0 {
				return f, true, false
			}
			seen |= frameFieldID
			val, n, _, ok := scanPlainJSONString(data, i)
			if !ok {
				return f, true, false
			}
			f.id = val
			i = n
		case "data":
			if seen&frameFieldData != 0 {
				return f, true, false
			}
			seen |= frameFieldData
			val, n, _, ok := scanPlainJSONString(data, i)
			if !ok {
				return f, true, false
			}
			f.data = val
			i = n
		case "body":
			if seen&frameFieldBody != 0 {
				return f, true, false
			}
			seen |= frameFieldBody
			val, n, _, ok := scanPlainJSONString(data, i)
			if !ok {
				return f, true, false
			}
			f.body = val
			i = n
		case "kind":
			if seen&frameFieldKind != 0 {
				return f, true, false
			}
			seen |= frameFieldKind
			val, n, _, ok := scanPlainJSONString(data, i)
			if !ok {
				return f, true, false
			}
			f.kind = val
			i = n
		case "error":
			if seen&frameFieldError != 0 {
				return f, true, false
			}
			seen |= frameFieldError
			val, n, _, ok := scanPlainJSONString(data, i)
			if !ok {
				return f, true, false
			}
			f.errMsg = val
			i = n
		case "content_type":
			if seen&frameFieldContentType != 0 {
				return f, true, false
			}
			seen |= frameFieldContentType
			val, n, _, ok := scanPlainJSONString(data, i)
			if !ok {
				return f, true, false
			}
			f.contentType = val
			i = n
		case "status":
			if seen&frameFieldStatus != 0 {
				return f, true, false
			}
			seen |= frameFieldStatus
			start := i
			if data[i] == '-' {
				i++
			}
			numStart := i
			if i >= len(data) || data[i] < '0' || data[i] > '9' {
				return f, true, false
			}
			for i < len(data) && data[i] >= '0' && data[i] <= '9' {
				i++
			}
			if data[numStart] == '0' && i > numStart+1 {
				return f, false, false // RFC 8259 forbids leading zeros
			}
			if i < len(data) && (data[i] == '.' || data[i] == 'e' || data[i] == 'E') {
				return f, true, false
			}
			v, err := strconv.Atoi(string(data[start:i]))
			if err != nil {
				return f, true, false
			}
			f.status = v
			f.hasStatus = true
		case "payload":
			if seen&frameFieldPayload != 0 {
				return f, true, false
			}
			seen |= frameFieldPayload
			start := i
			n, fb, ok := skipJSONValue(data, i)
			if !ok {
				return f, fb, false
			}
			f.payload = data[start:n]
			i = n
		case "content_disposition", "content_length":
			// Only present on rare stream_start messages; let encoding/json decode them.
			return f, true, false
		default:
			n, fb, ok := skipJSONValue(data, i)
			if !ok {
				return f, fb, false
			}
			i = n
		}

		i = skipJSONWS(data, i)
		if i >= len(data) {
			return f, false, false
		}
		if data[i] == ',' {
			i = skipJSONWS(data, i+1)
			continue
		}
		if data[i] == '}' {
			i = skipJSONWS(data, i+1)
			return f, false, i == len(data)
		}
		return f, false, false
	}
}

// scanDecodedStringLen scans a JSON string starting at data[i] == '"', computing
// its exact decoded byte length for standard 2-byte escapes (\r, \n, \t, \", \\,
// \/, \b, \f). Returns (decodedLen, nextIndex, fallback, valid).
func scanDecodedStringLen(data []byte, i int) (int, int, bool, bool) {
	if i >= len(data) || data[i] != '"' {
		return 0, i, false, false
	}
	i++
	start := i
	// Fast path: find next '"' and check if plain ASCII with no escapes.
	if endRel := bytes.IndexByte(data[start:], '"'); endRel >= 0 {
		seg := data[start : start+endRel]
		if isPlainASCIIJSONString(seg) {
			return endRel, start + endRel + 1, false, true
		}
	}
	decoded := 0
	for i < len(data) {
		c := data[i]
		if c == '"' {
			return decoded, i + 1, false, true
		}
		if c < 0x20 {
			return 0, i, false, false
		}
		if c >= 0x80 {
			// Non-ASCII might contain invalid UTF-8 (which encoding/json replaces).
			return 0, i, true, false
		}
		if c == '\\' {
			i++
			if i >= len(data) {
				return 0, i, false, false
			}
			switch data[i] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				decoded++
				i++
			case 'u':
				return 0, i, true, false
			default:
				return 0, i, false, false
			}
			continue
		}
		decoded++
		i++
	}
	return 0, i, false, false
}

// fastValidSignalPayload validates an answer/offer or candidate JSON payload
// without heap allocations. Returns (valid, handled); if handled is false, the
// caller falls back to json.Unmarshal.
func fastValidSignalPayload(kind string, raw []byte) (bool, bool) {
	i := skipJSONWS(raw, 0)
	if i >= len(raw) || raw[i] != '{' {
		return false, false
	}
	i = skipJSONWS(raw, i+1)
	if i >= len(raw) {
		return false, true
	}
	if raw[i] == '}' {
		return false, true
	}

	var hasSDP, hasCand, hasMID bool
	var sdpLen, candLen, midLen int

	for {
		key, next, _, ok := scanPlainJSONString(raw, i)
		if !ok {
			return false, false
		}
		for k := 0; k < len(key); k++ {
			if key[k] >= 'A' && key[k] <= 'Z' {
				return false, false
			}
		}
		i = skipJSONWS(raw, next)
		if i >= len(raw) || raw[i] != ':' {
			return false, true
		}
		i = skipJSONWS(raw, i+1)
		if i >= len(raw) {
			return false, true
		}

		switch {
		case kind == "answer" && string(key) == "sdp":
			if hasSDP {
				return false, false
			}
			if raw[i] != '"' {
				if raw[i] == 'n' {
					return false, false
				}
				return false, true
			}
			n, nextIdx, fb, ok := scanDecodedStringLen(raw, i)
			if !ok {
				if fb {
					return false, false
				}
				return false, true
			}
			hasSDP = true
			sdpLen = n
			i = nextIdx
		case kind == "candidate" && string(key) == "candidate":
			if hasCand {
				return false, false
			}
			if raw[i] != '"' {
				if raw[i] == 'n' {
					return false, false
				}
				return false, true
			}
			n, nextIdx, fb, ok := scanDecodedStringLen(raw, i)
			if !ok {
				if fb {
					return false, false
				}
				return false, true
			}
			hasCand = true
			candLen = n
			i = nextIdx
		case kind == "candidate" && string(key) == "mid":
			if hasMID {
				return false, false
			}
			if raw[i] != '"' {
				if raw[i] == 'n' {
					return false, false
				}
				return false, true
			}
			n, nextIdx, fb, ok := scanDecodedStringLen(raw, i)
			if !ok {
				if fb {
					return false, false
				}
				return false, true
			}
			hasMID = true
			midLen = n
			i = nextIdx
		default:
			nextIdx, fb, ok := skipJSONValue(raw, i)
			if !ok {
				if fb {
					return false, false
				}
				return false, true
			}
			i = nextIdx
		}

		i = skipJSONWS(raw, i)
		if i >= len(raw) {
			return false, true
		}
		if raw[i] == ',' {
			i = skipJSONWS(raw, i+1)
			continue
		}
		if raw[i] == '}' {
			i = skipJSONWS(raw, i+1)
			if i != len(raw) {
				return false, true
			}
			break
		}
		return false, true
	}

	switch kind {
	case "answer":
		return hasSDP && sdpLen > 0 && sdpLen <= signalSDPMaxBytes, true
	case "candidate":
		return hasCand && hasMID &&
			candLen > 0 && candLen <= signalCandidateMaxBytes &&
			midLen <= signalMIDMaxBytes, true
	default:
		return false, true
	}
}
