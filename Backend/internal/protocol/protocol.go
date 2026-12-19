// Package protocol defines K9k's versioned stdin/stdout wire protocol.
package protocol

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
)

const Version = 1

const redactedPlaceholder = "[REDACTED]"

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

// MarshalJSON guarantees error messages serialized across the NDJSON protocol
// are always redacted even when constructed directly as protocol.Error values.
func (e Error) MarshalJSON() ([]byte, error) {
	type wire Error
	e.Message = SanitizeErrorMessage(e.Message)
	return json.Marshal(wire(e))
}

func Response(id string, result any) Envelope {
	return Envelope{Version: Version, ID: id, Type: "response", Result: result}
}

func Event(streamID, name string, result any) Envelope {
	return Envelope{Version: Version, StreamID: streamID, Type: name, Result: result}
}

func Failure(id, code string, err error) Envelope {
	message := "unknown error"
	if err != nil {
		message = SanitizeErrorMessage(err.Error())
		if strings.TrimSpace(message) == "" {
			message = "unknown error"
		}
	}
	return Envelope{Version: Version, ID: id, Type: "response", Error: &Error{Code: code, Message: message}}
}

var (
	authorizationHeaderPattern = regexp.MustCompile(
		`(?i)\b(authorization)(["']?[ \t]*[:=][ \t]*\[??["']?)(?:(bearer|basic|token|digest|negotiate)[ \t]+)?(\[REDACTED\]|[^\s"',;}\])\[][^\s"',;}\])]*)`,
	)
	bearerTokenPattern = regexp.MustCompile(
		`(?i)\b(bearer)([ \t]+)(\[REDACTED\]|[^\s"',;}\])]+)`,
	)
	basicTokenPattern = regexp.MustCompile(
		`(?i)\b(basic)([ \t]+)(\[REDACTED\]|[^\s"',;}\])]+)`,
	)
	jwtPattern = regexp.MustCompile(
		`\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{3,}`,
	)
	inlineCredentialPattern = regexp.MustCompile(
		`(?i)\b(client[-_]?key[-_]?data|client[-_]?secret|access[-_]?token|refresh[-_]?token|id[-_]?token|auth[-_]?token|bearer[-_]?token|private[-_]?key|api[-_]?key|token|password|passwd|secret)\b(["']?[ \t]*[:=][ \t]*)(\[REDACTED\]|"(?:\\.|[^"\\\r\n])+"|'(?:\\.|[^'\\\r\n])+'|[^\s"',;}\])&]+)`,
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
	var out strings.Builder
	i := 0
	for i < len(s) {
		rel := asciiIndexFold(s[i:], beginPrefix)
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
		label := s[afterBegin : afterBegin+headerEndRel]
		if asciiIndexFold(label, "PRIVATE KEY") < 0 {
			endOfHeader := afterBegin + headerEndRel + len("-----")
			out.WriteString(s[i:endOfHeader])
			i = endOfHeader
			continue
		}
		out.WriteString(s[i:start])
		bodyStart := afterBegin + headerEndRel + len("-----")
		if endPos := findPEMEndMarker(s, bodyStart); endPos >= 0 {
			out.WriteString(redactedPlaceholder)
			i = endPos
			continue
		}
		out.WriteString(redactedPlaceholder)
		i = consumeTruncatedPEMBody(s, bodyStart)
	}
	if out.Len() == 0 {
		return s
	}
	return out.String()
}

func findPEMEndMarker(s string, from int) int {
	const endPrefix = "-----END "
	cursor := from
	for cursor < len(s) {
		rel := asciiIndexFold(s[cursor:], endPrefix)
		if rel < 0 {
			return -1
		}
		afterEnd := cursor + rel + len(endPrefix)
		closeRel := strings.Index(s[afterEnd:], "-----")
		if closeRel < 0 {
			return -1
		}
		if closeRel <= 64 && asciiIndexFold(s[afterEnd:afterEnd+closeRel], "PRIVATE KEY") >= 0 {
			return afterEnd + closeRel + len("-----")
		}
		cursor = afterEnd
	}
	return -1
}

func consumeTruncatedPEMBody(s string, from int) int {
	pos := from
	lastEnd := from
	firstToken := true
	for pos < len(s) {
		beforeWS := pos
		for pos < len(s) {
			if s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\r' || s[pos] == '\n' {
				pos++
				continue
			}
			if s[pos] == '\\' && pos+1 < len(s) && (s[pos+1] == 'n' || s[pos+1] == 'r') {
				pos += 2
				continue
			}
			break
		}
		tokStart := pos
		for pos < len(s) {
			c := s[pos]
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '"' || c == '\'' || c == ',' || c == ';' || c == ')' || c == '}' || c == ']' {
				break
			}
			if c == '\\' && pos+1 < len(s) && (s[pos+1] == 'n' || s[pos+1] == 'r') {
				break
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
	if len(trimmed) < 4 {
		return false
	}
	hasUpper, hasLower, hasDigit, hasSymbol := false, false, false, false
	for i := 0; i < len(trimmed); i++ {
		c := trimmed[i]
		switch {
		case c >= 'A' && c <= 'Z':
			hasUpper = true
		case c >= 'a' && c <= 'z':
			hasLower = true
		case c >= '0' && c <= '9':
			hasDigit = true
		case c == '+' || c == '/' || c == '=':
			hasSymbol = true
		default:
			return false
		}
	}
	if hasSymbol || (hasDigit && (hasUpper || hasLower)) {
		return true
	}
	if hasUpper && hasLower && !isTitleCaseASCII(trimmed) {
		return true
	}
	if firstToken && len(trimmed) >= 8 {
		return true
	}
	return len(trimmed) >= 16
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
		schemeStart := sep
		for schemeStart > i && isURLSchemeChar(s[schemeStart-1]) {
			schemeStart--
		}
		if schemeStart == sep || !isASCIIAlpha(s[schemeStart]) {
			out.WriteString(s[i : sep+3])
			i = sep + 3
			continue
		}
		authStart := sep + 3
		authEnd := authStart
		lastAt := -1
		for authEnd < len(s) {
			c := s[authEnd]
			if c == '/' || c == '?' || c == '#' || c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
				c == '"' || c == '\'' || c == '<' || c == '>' || c == '(' || c == ')' || c == ',' || c == ';' {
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
	out := replaceSubmatchGroup(s, authorizationHeaderPattern, 4, func(match, value string) string {
		if value == redactedPlaceholder {
			return value
		}
		return redactedPlaceholder
	})
	out = replaceSubmatchGroup(out, bearerTokenPattern, 3, func(match, value string) string {
		if value == redactedPlaceholder || isBearerProseWord(value) {
			return value
		}
		return redactedPlaceholder
	})
	out = replaceSubmatchGroup(out, basicTokenPattern, 3, func(match, value string) string {
		core := value
		suffix := ""
		if strings.HasSuffix(core, ".") {
			core = core[:len(core)-1]
			suffix = "."
		}
		if core == redactedPlaceholder {
			return value
		}
		if !looksLikeBasicCredential(core) {
			return value
		}
		return redactedPlaceholder + suffix
	})
	return out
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
	if hasUpper && hasLower {
		return !isTitleCaseASCII(value)
	}
	return hasUpper && !hasLower && len(value) >= 8
}

func redactJWTs(s string) string {
	return jwtPattern.ReplaceAllString(s, redactedPlaceholder)
}

func redactInlineCredentials(s string) string {
	return replaceSubmatchGroup(s, inlineCredentialPattern, 3, func(match, value string) string {
		if value == redactedPlaceholder || isValidationProseWord(value) {
			return value
		}
		if len(value) >= 2 && value[0] == '"' && value[len(value)-1] == '"' {
			if value[1:len(value)-1] == redactedPlaceholder {
				return value
			}
			return `"` + redactedPlaceholder + `"`
		}
		if len(value) >= 2 && value[0] == '\'' && value[len(value)-1] == '\'' {
			if value[1:len(value)-1] == redactedPlaceholder {
				return value
			}
			return `'` + redactedPlaceholder + `'`
		}
		return redactedPlaceholder
	})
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
	for _, homePrefix := range dynamicHomePrefixes() {
		out = replaceHomePrefix(out, homePrefix, runtime.GOOS == "darwin")
	}
	out = replaceStaticUserHomePaths(out)
	return out
}

func dynamicHomePrefixes() []string {
	rawHome := strings.TrimSpace(os.Getenv("HOME"))
	if rawHome == "" || !filepath.IsAbs(rawHome) {
		return nil
	}
	cleaned := filepath.Clean(rawHome)
	if cleaned == "/" || cleaned == string(filepath.Separator) {
		return nil
	}
	seen := map[string]struct{}{cleaned: {}}
	candidates := []string{cleaned}
	if strings.HasPrefix(cleaned, "/private/") {
		alt := strings.TrimPrefix(cleaned, "/private")
		if alt != "" && alt != "/" {
			if _, ok := seen[alt]; !ok {
				seen[alt] = struct{}{}
				candidates = append(candidates, alt)
			}
		}
	} else if strings.HasPrefix(cleaned, "/Users/") || strings.HasPrefix(cleaned, "/var/") || strings.HasPrefix(cleaned, "/tmp/") {
		alt := "/private" + cleaned
		if _, ok := seen[alt]; !ok {
			seen[alt] = struct{}{}
			candidates = append(candidates, alt)
		}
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
	var out strings.Builder
	i := 0
	for i < len(s) {
		var rel int
		if fold {
			rel = asciiIndexFold(s[i:], prefix)
		} else {
			rel = strings.Index(s[i:], prefix)
		}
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

func replaceStaticUserHomePaths(s string) string {
	staticPrefixes := []string{"/private/Users/", "/Users/", "/home/"}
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
			for _, prefix := range staticPrefixes {
				if strings.HasPrefix(s[i:], prefix) {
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
	if strings.HasSuffix(s[:pos], "file://") {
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
	case '/', '\\', ' ', '\t', '\r', '\n', '"', '\'', ':', ',', ';', ')', ']', '}', '>', '?', '#':
		return true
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

func asciiIndexFold(s, needle string) int {
	n := len(needle)
	if n == 0 {
		return 0
	}
	if n > len(s) {
		return -1
	}
	for i := 0; i <= len(s)-n; i++ {
		matched := true
		for j := 0; j < n; j++ {
			a, b := s[i+j], needle[j]
			if a >= 'A' && a <= 'Z' {
				a += 'a' - 'A'
			}
			if b >= 'A' && b <= 'Z' {
				b += 'a' - 'A'
			}
			if a != b {
				matched = false
				break
			}
		}
		if matched {
			return i
		}
	}
	return -1
}
