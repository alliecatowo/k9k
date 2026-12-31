// Package protocol defines K9k's versioned stdin/stdout wire protocol.
package protocol

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
)

const Version = 1

const (
	redactedPlaceholder    = "[REDACTED]"
	maxSanitizeDetailDepth = 32
)

type Request struct {
	Version   int             `json:"version"`
	ID        string          `json:"id"`
	Operation string          `json:"operation"`
	StreamID  string          `json:"streamID,omitempty"`
	Params    json.RawMessage `json:"params,omitempty"`
}

type Envelope struct {
	Version  int    `json:"version"`
	ID       string `json:"id,omitempty"`
	StreamID string `json:"streamID,omitempty"`
	Type     string `json:"type"`
	Result   any    `json:"result,omitempty"`
	Error    *Error `json:"error,omitempty"`
}

type Error struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	Details any    `json:"details,omitempty"`
}

// MarshalJSON guarantees error messages and structured details serialized
// across the NDJSON protocol are always redacted even when constructed
// directly as protocol.Error values.
func (e Error) MarshalJSON() ([]byte, error) {
	type wire Error
	e.Message = normalizeErrorMessage(e.Message)
	if e.Details != nil {
		e.Details = sanitizeDetailsValue(e.Details)
	}
	return json.Marshal(wire(e))
}

func Response(id string, result any) Envelope {
	return Envelope{Version: Version, ID: id, Type: "response", Result: result}
}

func Event(streamID, name string, result any) Envelope {
	return Envelope{Version: Version, StreamID: streamID, Type: name, Result: result}
}

func Failure(id, code string, err error) Envelope {
	return FailureWithDetails(id, code, err, nil)
}

func FailureWithDetails(id, code string, err error, details any) Envelope {
	message := "unknown error"
	if err != nil {
		message = normalizeErrorMessage(err.Error())
	}
	return Envelope{
		Version: Version,
		ID:      id,
		Type:    "response",
		Error:   &Error{Code: code, Message: message, Details: details},
	}
}

func normalizeErrorMessage(raw string) string {
	message := SanitizeErrorMessage(raw)
	if strings.TrimSpace(message) == "" {
		return "unknown error"
	}
	return message
}

func sanitizeDetailsValue(details any) any {
	if sanitized, ok := sanitizeAny(details, 0); ok {
		return sanitized
	}
	raw, err := json.Marshal(details)
	if err != nil {
		return redactedPlaceholder
	}
	var generic any
	if err := json.Unmarshal(raw, &generic); err != nil {
		return redactedPlaceholder
	}
	sanitized, _ := sanitizeAny(generic, 0)
	return sanitized
}

func sanitizeAny(value any, depth int) (any, bool) {
	if depth > maxSanitizeDetailDepth {
		return redactedPlaceholder, true
	}
	switch v := value.(type) {
	case nil, bool, float64, float32, int, int8, int16, int32, int64, uint, uint8, uint16, uint32, uint64, json.Number:
		return v, true
	case string:
		return SanitizeErrorMessage(v), true
	case []any:
		out := make([]any, len(v))
		for i, item := range v {
			sanitized, ok := sanitizeAny(item, depth+1)
			if !ok {
				return nil, false
			}
			out[i] = sanitized
		}
		return out, true
	case map[string]any:
		out := make(map[string]any, len(v))
		for key, item := range v {
			sanitized, ok := sanitizeAny(item, depth+1)
			if !ok {
				return nil, false
			}
			out[SanitizeErrorMessage(key)] = sanitized
		}
		return out, true
	case map[string]string:
		out := make(map[string]string, len(v))
		for key, item := range v {
			out[SanitizeErrorMessage(key)] = SanitizeErrorMessage(item)
		}
		return out, true
	case []string:
		out := make([]string, len(v))
		for i, item := range v {
			out[i] = SanitizeErrorMessage(item)
		}
		return out, true
	default:
		return nil, false
	}
}

var (
	// Matches Authorization headers across plain text, JSON, Go-escaped JSON,
	// and Go map[Authorization:[...]] representations, including quoted values,
	// Digest/AWS4-HMAC-SHA256 parameter lists, and unknown auth schemes.
	authorizationHeaderPattern = regexp.MustCompile(
		`(?i)\b(authorization)(\\?["']?[ \t]*[:=][ \t]*)(?:(\[REDACTED\][^\s"',;}\])]*)|\[?[ \t]*(?:(bearer|basic|token|negotiate)[ \t]+(\[REDACTED\][^\s"',;}\])]*|(?:\\?"(?:[^\\]|\\[^"])*\\?"|\\?'[^'\\\r\n]*(?:\\.[^'\\\r\n]*)*\\?'|[^\s"',;}\])]+))|((?:digest|aws4-hmac-sha256)[ \t]+[^\r\n\]}]+)|(\[REDACTED\][^\s"',;}\])]*|"(?:\\.|[^"\\\r\n])*(?:"|$)|\\"(?:[^\\]|\\[^"])*(?:\\"|$)|'(?:\\.|[^'\\\r\n])*(?:'|$)|[^\s"',;}\])]+)))`,
	)
	cookieHeaderPattern = regexp.MustCompile(
		`(?i)\b(set-cookie|cookie)(\\?["']?[ \t]*[:=][ \t]*)(?:(\[REDACTED\][^\r\n\]}]*)|\[?[ \t]*(\[REDACTED\][^\r\n\]}]*|"(?:\\.|[^"\\\r\n])*(?:"|$)|\\"(?:[^\\]|\\[^"])*(?:\\"|$)|'(?:\\.|[^'\\\r\n])*(?:'|$)|[^\r\n\]}]+))`,
	)
	bearerTokenPattern = regexp.MustCompile(
		`(?i)\b(bearer)([ \t]+)(\[REDACTED\][^\s"',;}\])]*|\\"(?:[^\\]|\\[^"])*(?:\\"|$)|"(?:\\.|[^"\\\r\n])*(?:"|$)|'(?:\\.|[^'\\\r\n])*(?:'|$)|[^\s"',;}\])]+)`,
	)
	basicTokenPattern = regexp.MustCompile(
		`(?i)\b(basic)([ \t]+)(\[REDACTED\][^\s"',;}\])]*|\\"(?:[^\\]|\\[^"])*(?:\\"|$)|"(?:\\.|[^"\\\r\n])*(?:"|$)|'(?:\\.|[^'\\\r\n])*(?:'|$)|[^\s"',;}\])]+)`,
	)
	// Matches 3-segment JWS and 5-segment JWE tokens (including empty encrypted
	// key segments for alg=dir) even when preceded by "_" (such as "jwt_eyJ...")
	// or starting with whitespace JSON headers ("eyAi", "ewog").
	jwtPattern = regexp.MustCompile(
		`(?:^|[^A-Za-z0-9-])((?:ey|ew)[A-Za-z0-9_-]{3,}\.(?:[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{3,}(?:\.[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+)?|[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+))`,
	)
	// Matches inline credential keys (including compound snake_case/camelCase
	// names like db_password, userPassword, x-api-key, session_token) and
	// handles plain values, escaped/unescaped quotes, multiline/truncated quotes,
	// and JSON array values (including already-redacted arrays).
	inlineCredentialPattern = regexp.MustCompile(
		`(?i)(?:^|[^A-Za-z0-9_-])([A-Za-z0-9_-]*(?:client[-_]?key(?:[-_]?data)?|client[-_]?secret|access[-_]?token|refresh[-_]?token|id[-_]?token|auth[-_]?token|bearer[-_]?token|session[-_]?token|aws[-_]?secret[-_]?access[-_]?key|private[-_]?key|x[-_]?api[-_]?key|api[-_]?key|passphrase|password|passwd|secret|token))(\\?["']?[ \t]*[:=][ \t]*)(\[REDACTED\][^\s"',;}\])&]*|\[(?:(?:\[REDACTED\]|[^\]\r\n])*)\]|\\"(?:[^\\]|\\[^"])*(?:\\"|$)|"(?:\\.|[^"\\])*(?:"|$)|'(?:\\.|[^'\\])*(?:'|$)|[^\s"',;}\])&]+)`,
	)
	pemHeaderLinePattern = regexp.MustCompile(
		`(?i)^(?:proc-type|dek-info):[^\r\n\\]*`,
	)
)

// SanitizeErrorMessage strips credential material and host home directory
// prefixes from error text before it crosses K9k's NDJSON wire boundary while
// preserving Kubernetes RBAC messages, resource names, and status descriptions.
// It is linear-time, deterministic, and idempotent.
func SanitizeErrorMessage(message string) string {
	if message == "" {
		return ""
	}
	out := redactPEMPrivateKeys(message)
	out = redactURLCredentials(out)
	out = redactAuthTokens(out)
	out = redactJWTs(out)
	out = redactInlineCredentials(out)
	out = redactHomePaths(out)
	return out
}

func redactPEMPrivateKeys(s string) string {
	const beginPrefix = "-----BEGIN "
	lower := asciiLowerString(s)
	var out strings.Builder
	i := 0
	noMoreEndMarkers := false
	for i < len(s) {
		rel := strings.Index(lower[i:], "-----begin ")
		if rel < 0 {
			if out.Len() == 0 {
				return s
			}
			out.WriteString(s[i:])
			return out.String()
		}
		start := i + rel
		afterBegin := start + len(beginPrefix)
		headerEndRel := strings.Index(s[afterBegin:], "-----")
		if headerEndRel < 0 || headerEndRel > 64 {
			out.WriteString(s[i:afterBegin])
			i = afterBegin
			continue
		}
		label := lower[afterBegin : afterBegin+headerEndRel]
		if !strings.Contains(label, "private key") {
			endOfHeader := afterBegin + headerEndRel + len("-----")
			out.WriteString(s[i:endOfHeader])
			i = endOfHeader
			continue
		}
		out.WriteString(s[i:start])
		bodyStart := afterBegin + headerEndRel + len("-----")
		if !noMoreEndMarkers {
			if endPos := findPEMEndMarker(s, lower, bodyStart); endPos >= 0 {
				out.WriteString(redactedPlaceholder)
				i = endPos
				continue
			}
			noMoreEndMarkers = true
		}
		out.WriteString(redactedPlaceholder)
		i = consumeTruncatedPEMBody(s, bodyStart)
	}
	if out.Len() == 0 {
		return s
	}
	return out.String()
}

func findPEMEndMarker(s, lower string, from int) int {
	const endPrefix = "-----end "
	cursor := from
	for cursor < len(s) {
		rel := strings.Index(lower[cursor:], endPrefix)
		if rel < 0 {
			return -1
		}
		afterEnd := cursor + rel + len(endPrefix)
		closeRel := strings.Index(s[afterEnd:], "-----")
		if closeRel < 0 {
			return -1
		}
		if closeRel <= 64 && strings.Contains(lower[afterEnd:afterEnd+closeRel], "private key") {
			return afterEnd + closeRel + len("-----")
		}
		cursor = afterEnd
	}
	return -1
}

func consumePEMSeparator(s string, pos int) int {
	for pos < len(s) {
		if s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\r' || s[pos] == '\n' {
			pos++
			continue
		}
		if s[pos] == '\\' && pos+1 < len(s) {
			if s[pos+1] == 'n' || s[pos+1] == 'r' || s[pos+1] == 't' {
				pos += 2
				continue
			}
			if s[pos+1] == '\\' && pos+2 < len(s) && (s[pos+2] == 'n' || s[pos+2] == 'r' || s[pos+2] == 't') {
				pos += 3
				continue
			}
			if s[pos+1] == 'u' && pos+5 < len(s) {
				esc := strings.ToLower(s[pos : pos+6])
				if esc == `\u000a` || esc == `\u000d` || esc == `\u0009` {
					pos += 6
					continue
				}
			}
		}
		break
	}
	return pos
}

func consumeTruncatedPEMBody(s string, from int) int {
	pos := from
	lastEnd := from
	firstToken := true
	afterBeginHeader := true
	for pos < len(s) {
		beforeWS := pos
		pos = consumePEMSeparator(s, pos)
		if afterBeginHeader {
			// Consume RFC 1421 encrypted PEM headers (Proc-Type / DEK-Info).
			if loc := pemHeaderLinePattern.FindStringIndex(s[pos:]); loc != nil && loc[0] == 0 {
				pos += loc[1]
				lastEnd = pos
				continue
			}
			afterBeginHeader = false
		}
		tokStart := pos
		for pos < len(s) {
			c := s[pos]
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '"' || c == '\'' || c == ',' || c == ';' || c == ')' || c == '}' || c == ']' {
				break
			}
			if c == '\\' && pos+1 < len(s) {
				if s[pos+1] == 'n' || s[pos+1] == 'r' || s[pos+1] == 't' || s[pos+1] == '"' {
					break
				}
				if s[pos+1] == '\\' && pos+2 < len(s) && (s[pos+2] == 'n' || s[pos+2] == 'r' || s[pos+2] == 't') {
					break
				}
				if s[pos+1] == 'u' && pos+5 < len(s) {
					esc := strings.ToLower(s[pos : pos+6])
					if esc == `\u000a` || esc == `\u000d` || esc == `\u0009` {
						break
					}
				}
			}
			pos++
		}
		if pos == tokStart {
			return lastEnd
		}
		token := s[tokStart:pos]
		if !looksLikePEMBodyToken(token, firstToken) {
			return beforeWS
		}
		firstToken = false
		lastEnd = pos
	}
	return lastEnd
}

func looksLikePEMBodyToken(token string, firstToken bool) bool {
	trimmed := strings.TrimSuffix(strings.TrimSuffix(token, "..."), "…")
	if len(trimmed) < 4 || strings.HasPrefix(trimmed, "/") {
		return false
	}
	eqCount := 0
	hasUpper, hasLower, hasDigit, hasSlashOrPlus := false, false, false, false
	for i := 0; i < len(trimmed); i++ {
		c := trimmed[i]
		switch {
		case c >= 'A' && c <= 'Z':
			if eqCount > 0 {
				return false
			}
			hasUpper = true
		case c >= 'a' && c <= 'z':
			if eqCount > 0 {
				return false
			}
			hasLower = true
		case c >= '0' && c <= '9':
			if eqCount > 0 {
				return false
			}
			hasDigit = true
		case c == '+' || c == '/':
			if eqCount > 0 {
				return false
			}
			hasSlashOrPlus = true
		case c == '=':
			eqCount++
			if eqCount > 2 {
				return false
			}
		default:
			return false
		}
	}
	// Reject prose-like tokens containing '=' mid-word (already rejected above)
	// and require valid trailing base64 padding.
	if eqCount > 0 && len(trimmed) < 8 && !firstToken {
		return false
	}
	if hasSlashOrPlus || eqCount > 0 || (hasDigit && (hasUpper || hasLower)) {
		return true
	}
	if hasUpper && hasLower && !isTitleCaseASCII(trimmed) {
		return true
	}
	if firstToken && len(trimmed) >= 4 && !isLowercaseASCIIWord(trimmed) && !isTitleCaseASCII(trimmed) {
		return true
	}
	if firstToken && len(trimmed) >= 8 {
		return true
	}
	return len(trimmed) >= 16
}

func isLowercaseASCIIWord(s string) bool {
	if len(s) == 0 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < 'a' || s[i] > 'z' {
			return false
		}
	}
	return true
}

func redactURLCredentials(s string) string {
	var out strings.Builder
	i := 0
	for i < len(s) {
		rel := strings.Index(s[i:], "://")
		if rel < 0 {
			if out.Len() == 0 {
				return s
			}
			out.WriteString(s[i:])
			return out.String()
		}
		sep := i + rel
		// Walk backward over valid scheme characters and locate the rightmost
		// valid scheme starting with an ASCII letter (handles "-https://",
		// "err.https://", "1https://").
		schemeWalk := sep
		schemeStart := -1
		for schemeWalk > i && isURLSchemeChar(s[schemeWalk-1]) {
			schemeWalk--
			if isASCIIAlpha(s[schemeWalk]) {
				schemeStart = schemeWalk
			} else if s[schemeWalk] == '-' || s[schemeWalk] == '.' || (s[schemeWalk] >= '0' && s[schemeWalk] <= '9') {
				if schemeStart != -1 {
					break
				}
			}
		}
		if schemeStart < 0 || schemeStart == sep || !isASCIIAlpha(s[schemeStart]) {
			out.WriteString(s[i : sep+3])
			i = sep + 3
			continue
		}
		authStart := sep + 3
		authEnd := authStart
		lastAt := -1
		bracketDepth := 0
		for authEnd < len(s) {
			c := s[authEnd]
			if c == '[' {
				bracketDepth++
				authEnd++
				continue
			}
			if c == ']' {
				if bracketDepth == 0 {
					break
				}
				bracketDepth--
				authEnd++
				continue
			}
			if c == '/' || c == '?' || c == '#' || c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
				c == '"' || c == '\'' || c == '<' || c == '>' || c == '}' {
				break
			}
			if c == '@' {
				lastAt = authEnd
			}
			authEnd++
		}
		if lastAt <= authStart {
			out.WriteString(s[i:authEnd])
			i = authEnd
			continue
		}
		out.WriteString(s[i:authStart])
		out.WriteString(redactedPlaceholder)
		out.WriteByte('@')
		i = lastAt + 1
	}
	if out.Len() == 0 {
		return s
	}
	return out.String()
}

func redactAuthTokens(s string) string {
	// Authorization header: supports Bearer/Basic/Token/Negotiate with optional
	// quotes, Digest/AWS4-HMAC-SHA256 parameter lists, and raw/unknown schemes.
	out := replaceAuthHeader(s)
	out = replaceFirstMatchedGroup(out, cookieHeaderPattern, []int{3, 4}, redactQuotedOrRawValue)
	out = replaceSubmatchGroup(out, bearerTokenPattern, 3, func(match, value string) string {
		unquoted, _, _ := unwrapQuotes(value)
		if unquoted == redactedPlaceholder || isBearerProseWord(unquoted) {
			return value
		}
		return redactQuotedOrRawValue(value)
	})
	out = replaceSubmatchGroup(out, basicTokenPattern, 3, func(match, value string) string {
		unquoted, openQ, closeQ := unwrapQuotes(value)
		core := unquoted
		suffix := ""
		if openQ == "" && strings.HasSuffix(core, ".") {
			core = core[:len(core)-1]
			suffix = "."
		}
		if core == redactedPlaceholder {
			return value
		}
		if !looksLikeBasicCredential(core) {
			return value
		}
		return openQ + redactedPlaceholder + closeQ + suffix
	})
	return out
}

func replaceAuthHeader(s string) string {
	// Group 3: standalone [REDACTED]... before optional "["
	// Group 5: value after bearer/basic/token/negotiate
	// Group 6: digest/aws4-hmac-sha256 scheme + params
	// Group 7: raw/unknown value
	return replaceFirstMatchedGroup(s, authorizationHeaderPattern, []int{3, 5, 6, 7}, redactQuotedOrRawValue)
}

func replaceFirstMatchedGroup(s string, re *regexp.Regexp, groups []int, transform func(value string) string) string {
	indices := re.FindAllStringSubmatchIndex(s, -1)
	if len(indices) == 0 {
		return s
	}
	var out strings.Builder
	last := 0
	for _, loc := range indices {
		groupStart, groupEnd := -1, -1
		for _, g := range groups {
			if 2*g+1 < len(loc) && loc[2*g] >= 0 && loc[2*g+1] >= 0 {
				groupStart, groupEnd = loc[2*g], loc[2*g+1]
				break
			}
		}
		if groupStart < 0 {
			continue
		}
		out.WriteString(s[last:groupStart])
		out.WriteString(transform(s[groupStart:groupEnd]))
		last = groupEnd
	}
	out.WriteString(s[last:])
	return out.String()
}

func isBearerProseWord(value string) bool {
	cleaned := strings.ToLower(strings.TrimRight(value, ".:?!"))
	switch cleaned {
	case "token", "tokens", "auth", "authentication", "authorization",
		"header", "headers", "credential", "credentials", "scheme", "prefix",
		"is", "was", "must", "cannot", "not", "missing", "invalid", "expired",
		"required", "failed":
		return true
	default:
		return false
	}
}

func looksLikeBasicCredential(value string) bool {
	if len(value) < 4 {
		return false
	}
	hasUpper, hasLower, hasDigit, hasSymbol := false, false, false, false
	for i := 0; i < len(value); i++ {
		c := value[i]
		switch {
		case c >= 'A' && c <= 'Z':
			hasUpper = true
		case c >= 'a' && c <= 'z':
			hasLower = true
		case c >= '0' && c <= '9':
			hasDigit = true
		case c == '+' || c == '/' || c == '=' || c == '_' || c == '-':
			hasSymbol = true
		default:
			return false
		}
	}
	if hasDigit || hasSymbol {
		return true
	}
	if hasUpper && hasLower && !isTitleCaseASCII(value) {
		return true
	}
	if hasUpper && !hasLower && len(value) >= 8 {
		return true
	}
	// Accept valid unpadded base64 encoding of "user:pass" even if all lowercase
	// or TitleCase (e.g. base64("k:kk:k")).
	if decoded, err := base64.RawStdEncoding.DecodeString(value); err == nil && len(decoded) >= 3 {
		if strings.ContainsRune(string(decoded), ':') && isPrintableASCII(decoded) {
			return true
		}
	}
	return false
}

func isPrintableASCII(b []byte) bool {
	for _, c := range b {
		if c < 0x20 || c > 0x7e {
			return false
		}
	}
	return true
}

func redactJWTs(s string) string {
	return replaceSubmatchGroup(s, jwtPattern, 1, func(match, value string) string {
		dot := strings.IndexByte(value, '.')
		if dot <= 0 {
			return value
		}
		header := value[:dot]
		if !strings.HasPrefix(header, "eyJ") {
			decoded, err := base64.RawURLEncoding.DecodeString(header)
			if err != nil || len(decoded) == 0 || decoded[0] != '{' {
				return value
			}
		}
		return redactedPlaceholder
	})
}

func redactInlineCredentials(s string) string {
	return replaceSubmatchGroup(s, inlineCredentialPattern, 3, func(match, value string) string {
		unquoted, _, _ := unwrapQuotes(value)
		if value == redactedPlaceholder || unquoted == redactedPlaceholder || isValidationProseWord(value) {
			return value
		}
		// JSON array values: {"token": ["secret-123"]} -> {"token": ["[REDACTED]"]}
		if len(value) >= 2 && value[0] == '[' && value[len(value)-1] == ']' {
			inner := strings.TrimSpace(value[1 : len(value)-1])
			if inner == "" || inner == redactedPlaceholder || inner == `"`+redactedPlaceholder+`"` {
				return value
			}
			if strings.HasPrefix(inner, `"`) {
				return `["` + redactedPlaceholder + `"]`
			}
			return `[` + redactedPlaceholder + `]`
		}
		return redactQuotedOrRawValue(value)
	})
}

func unwrapQuotes(value string) (unquoted, openQ, closeQ string) {
	if len(value) >= 4 && strings.HasPrefix(value, `\"`) && strings.HasSuffix(value, `\"`) {
		return value[2 : len(value)-2], `\"`, `\"`
	}
	if len(value) >= 2 && strings.HasPrefix(value, `\"`) {
		return value[2:], `\"`, ""
	}
	if len(value) >= 2 && value[0] == '"' && value[len(value)-1] == '"' {
		return value[1 : len(value)-1], `"`, `"`
	}
	if len(value) >= 1 && value[0] == '"' {
		return value[1:], `"`, ""
	}
	if len(value) >= 2 && value[0] == '\'' && value[len(value)-1] == '\'' {
		return value[1 : len(value)-1], `'`, `'`
	}
	if len(value) >= 1 && value[0] == '\'' {
		return value[1:], `'`, ""
	}
	return value, "", ""
}

func redactQuotedOrRawValue(value string) string {
	unquoted, openQ, closeQ := unwrapQuotes(value)
	if unquoted == redactedPlaceholder {
		return value
	}
	return openQ + redactedPlaceholder + closeQ
}

// isValidationProseWord keeps API server field errors such as
// "spec.volumes[0].secret: Required value" readable.
func isValidationProseWord(value string) bool {
	switch strings.TrimRight(value, ".:") {
	case "Required", "Invalid", "Forbidden", "Unsupported", "Duplicate", "Not":
		return true
	default:
		return false
	}
}

func replaceSubmatchGroup(s string, re *regexp.Regexp, group int, transform func(match, value string) string) string {
	indices := re.FindAllStringSubmatchIndex(s, -1)
	if len(indices) == 0 {
		return s
	}
	var out strings.Builder
	last := 0
	for _, loc := range indices {
		groupStart := loc[2*group]
		groupEnd := loc[2*group+1]
		if groupStart < 0 || groupEnd < 0 {
			continue
		}
		replacement := transform(s[loc[0]:loc[1]], s[groupStart:groupEnd])
		out.WriteString(s[last:groupStart])
		out.WriteString(replacement)
		last = groupEnd
	}
	out.WriteString(s[last:])
	return out.String()
}

func redactHomePaths(s string) string {
	out := s
	fold := runtime.GOOS == "darwin"
	for _, homePrefix := range dynamicHomePrefixes() {
		out = replaceHomePrefix(out, homePrefix, fold)
	}
	out = replaceStaticUserHomePaths(out, fold)
	return out
}

func dynamicHomePrefixes() []string {
	seen := map[string]struct{}{}
	var candidates []string
	add := func(raw string) {
		raw = strings.TrimSpace(raw)
		if raw == "" || !filepath.IsAbs(raw) {
			return
		}
		cleaned := filepath.Clean(raw)
		if cleaned == "/" || cleaned == string(filepath.Separator) {
			return
		}
		variants := []string{cleaned}
		if resolved, err := filepath.EvalSymlinks(cleaned); err == nil && resolved != "" && resolved != "/" {
			variants = append(variants, filepath.Clean(resolved))
		}
		for _, v := range variants {
			if strings.HasPrefix(v, "/private/") {
				if alt := strings.TrimPrefix(v, "/private"); alt != "" && alt != "/" {
					variants = append(variants, alt)
				}
			} else if strings.HasPrefix(v, "/Users/") || strings.HasPrefix(v, "/var/") || strings.HasPrefix(v, "/tmp/") {
				variants = append(variants, "/private"+v)
			}
			if runtime.GOOS == "darwin" {
				if strings.HasPrefix(v, "/System/Volumes/Data/") {
					if alt := strings.TrimPrefix(v, "/System/Volumes/Data"); alt != "" && alt != "/" {
						variants = append(variants, alt)
					}
				} else if strings.HasPrefix(v, "/Users/") || strings.HasPrefix(v, "/private/var/") || strings.HasPrefix(v, "/private/tmp/") {
					variants = append(variants, "/System/Volumes/Data"+v)
				}
			}
		}
		for _, v := range variants {
			if v == "" || v == "/" {
				continue
			}
			if _, ok := seen[v]; !ok {
				seen[v] = struct{}{}
				candidates = append(candidates, v)
			}
		}
	}
	add(os.Getenv("HOME"))
	if current, err := user.Current(); err == nil {
		add(current.HomeDir)
	}
	if len(candidates) == 0 {
		return nil
	}
	sort.Slice(candidates, func(i, j int) bool {
		if len(candidates[i]) != len(candidates[j]) {
			return len(candidates[i]) > len(candidates[j])
		}
		return candidates[i] < candidates[j]
	})
	return candidates
}

func replaceHomePrefix(s, prefix string, fold bool) string {
	if prefix == "" || len(s) < len(prefix) {
		return s
	}
	haystack := s
	needle := prefix
	if fold {
		haystack = asciiLowerString(s)
		needle = asciiLowerString(prefix)
	}
	var out strings.Builder
	i := 0
	for i < len(s) {
		rel := strings.Index(haystack[i:], needle)
		if rel < 0 {
			if out.Len() == 0 {
				return s
			}
			out.WriteString(s[i:])
			return out.String()
		}
		start := i + rel
		end := start + len(prefix)
		if isPathStartBoundary(s, start) && isPathEndBoundary(s, end) {
			out.WriteString(s[i:start])
			out.WriteByte('~')
			i = end
			continue
		}
		out.WriteString(s[i : start+1])
		i = start + 1
	}
	if out.Len() == 0 {
		return s
	}
	return out.String()
}

func replaceStaticUserHomePaths(s string, fold bool) string {
	staticPrefixes := []string{"/System/Volumes/Data/Users/", "/private/Users/", "/Users/", "/home/"}
	checkPrefixes := staticPrefixes
	haystack := s
	if fold {
		haystack = asciiLowerString(s)
		checkPrefixes = make([]string, len(staticPrefixes))
		for i, p := range staticPrefixes {
			checkPrefixes[i] = asciiLowerString(p)
		}
	}
	var out strings.Builder
	i := 0
	for i < len(s) {
		if s[i] != '/' {
			if out.Len() > 0 {
				out.WriteByte(s[i])
			}
			i++
			continue
		}
		matchedPrefix := ""
		if isPathStartBoundary(s, i) {
			for _, prefix := range checkPrefixes {
				if strings.HasPrefix(haystack[i:], prefix) {
					matchedPrefix = prefix
					break
				}
			}
		}
		if matchedPrefix != "" {
			userStart := i + len(matchedPrefix)
			userEnd := userStart
			for userEnd < len(s) && isUsernameChar(s[userEnd]) {
				userEnd++
			}
			for userEnd > userStart && s[userEnd-1] == '.' {
				userEnd--
			}
			username := s[userStart:userEnd]
			if username != "" && username != "." && username != ".." && isPathEndBoundary(s, userEnd) {
				if out.Len() == 0 {
					out.WriteString(s[:i])
				}
				out.WriteByte('~')
				i = userEnd
				continue
			}
		}
		if out.Len() > 0 {
			out.WriteByte(s[i])
		}
		i++
	}
	if out.Len() == 0 {
		return s
	}
	return out.String()
}

func isPathStartBoundary(s string, pos int) bool {
	if pos == 0 {
		return true
	}
	if strings.HasSuffix(s[:pos], "file://") || strings.HasSuffix(s[:pos], "file://localhost") {
		return true
	}
	switch s[pos-1] {
	case ' ', '\t', '\r', '\n', '"', '\'', '(', '[', '{', '<', '=', ':', ',', ';', '`':
		return true
	default:
		return false
	}
}

func isPathEndBoundary(s string, pos int) bool {
	if pos >= len(s) {
		return true
	}
	switch s[pos] {
	case '/', '\\', ' ', '\t', '\r', '\n', '"', '\'', '`', ':', ',', ';', ')', ']', '}', '>', '?', '#', '&':
		return true
	case '.':
		if pos+1 >= len(s) {
			return true
		}
		next := s[pos+1]
		return next == ' ' || next == '\t' || next == '\r' || next == '\n' || next == '"' || next == '\'' || next == '`' || next == ',' || next == ';' || next == ')' || next == ']' || next == '}'
	default:
		return false
	}
}

func isUsernameChar(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'
}

func isURLSchemeChar(c byte) bool {
	return isASCIIAlpha(c) || (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'
}

func isASCIIAlpha(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

func isTitleCaseASCII(s string) bool {
	if len(s) == 0 || s[0] < 'A' || s[0] > 'Z' {
		return false
	}
	for i := 1; i < len(s); i++ {
		if s[i] < 'a' || s[i] > 'z' {
			return false
		}
	}
	return true
}

func asciiLowerString(s string) string {
	hasUpper := false
	for i := 0; i < len(s); i++ {
		if s[i] >= 'A' && s[i] <= 'Z' {
			hasUpper = true
			break
		}
	}
	if !hasUpper {
		return s
	}
	buf := make([]byte, len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		buf[i] = c
	}
	return string(buf)
}
