package protocol

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestRequestJSONRoundTrip(t *testing.T) {
	t.Parallel()

	want := Request{
		Version:   Version,
		ID:        "request-42",
		Operation: "resource.list",
		StreamID:  "stream-7",
		Params:    json.RawMessage(`{"group":"apps","version":"v1","resource":"deployments"}`),
	}
	encoded, err := json.Marshal(want)
	if err != nil {
		t.Fatalf("marshal request: %v", err)
	}

	var got Request
	if err := json.Unmarshal(encoded, &got); err != nil {
		t.Fatalf("unmarshal request: %v", err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("round trip = %#v, want %#v", got, want)
	}
}

func TestResponseProducesVersionedResponse(t *testing.T) {
	t.Parallel()

	got := Response("request-1", map[string]any{"contexts": 2})
	if got.Version != Version || got.ID != "request-1" || got.Type != "response" {
		t.Errorf("response envelope = %#v", got)
	}
	if got.Error != nil {
		t.Errorf("successful response has error: %#v", got.Error)
	}
}

func TestEventUsesStreamIDInsteadOfRequestID(t *testing.T) {
	t.Parallel()

	got := Event("watch-pods", "resource.changed", map[string]string{"name": "api-0"})
	if got.Version != Version || got.StreamID != "watch-pods" || got.Type != "resource.changed" {
		t.Errorf("event envelope = %#v", got)
	}
	if got.ID != "" {
		t.Errorf("event ID = %q, want empty", got.ID)
	}
}

func TestFailurePreservesErrorContract(t *testing.T) {
	t.Parallel()

	got := Failure("request-3", "not_found", errors.New("pod api-0 was not found"))
	if got.Version != Version || got.ID != "request-3" || got.Type != "response" {
		t.Errorf("failure envelope = %#v", got)
	}
	if got.Error == nil {
		t.Fatal("failure did not include error")
	}
	if got.Error.Code != "not_found" || got.Error.Message != "pod api-0 was not found" {
		t.Errorf("error = %#v", got.Error)
	}
}

func TestOptionalProtocolFieldsAreOmitted(t *testing.T) {
	t.Parallel()

	encoded, err := json.Marshal(Request{Version: Version, ID: "request-4", Operation: "context.list"})
	if err != nil {
		t.Fatalf("marshal request: %v", err)
	}

	var fields map[string]json.RawMessage
	if err := json.Unmarshal(encoded, &fields); err != nil {
		t.Fatalf("decode request fields: %v", err)
	}
	if _, exists := fields["streamID"]; exists {
		t.Error("empty streamID was serialized")
	}
	if _, exists := fields["params"]; exists {
		t.Error("empty params was serialized")
	}
}

func TestFailureGuardsNilErrorAndEmptyMessage(t *testing.T) {
	t.Parallel()

	nilEnv := Failure("request-nil", "internal_error", nil)
	if nilEnv.Version != Version || nilEnv.ID != "request-nil" || nilEnv.Type != "response" {
		t.Fatalf("nil failure envelope = %#v", nilEnv)
	}
	if nilEnv.Error == nil || nilEnv.Error.Code != "internal_error" || nilEnv.Error.Message == "" {
		t.Fatalf("nil failure error = %#v, want non-empty message", nilEnv.Error)
	}

	emptyEnv := Failure("request-empty", "internal_error", errors.New("   "))
	if emptyEnv.Error == nil || emptyEnv.Error.Message != "unknown error" {
		t.Fatalf("empty failure error = %#v, want unknown error", emptyEnv.Error)
	}
}

func TestFailureAndMarshalJSONSanitizeSecretsAndPaths(t *testing.T) {
	t.Parallel()

	raw := `Post "https://admin:s3cr3t@10.0.0.5:6443/api?token=urltok123": Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhZG1pbiJ9.sig-12345 failed reading /Users/alice/.kube/config with key -----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn`

	env := Failure("request-5", "kubernetes_error", errors.New(raw))
	if env.Error == nil {
		t.Fatal("Failure() returned nil Error")
	}
	for _, secret := range []string{"admin:s3cr3t", "s3cr3t", "urltok123", "eyJhbGciOiJIUzI1NiJ9", "sig-12345", "/Users/alice", "BEGIN RSA PRIVATE KEY", "MIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn"} {
		if strings.Contains(env.Error.Message, secret) {
			t.Errorf("Failure() leaked %q in %q", secret, env.Error.Message)
		}
	}
	if !strings.Contains(env.Error.Message, "~/.kube/config") {
		t.Errorf("Failure() did not normalize home path to ~: %q", env.Error.Message)
	}

	// Directly constructed protocol.Error values (e.g. Server.writeFailure) must
	// also be sanitized on JSON serialization.
	direct := Envelope{
		Version: Version,
		ID:      "request-6",
		Type:    "response",
		Error:   &Error{Code: "kubernetes_error", Message: raw},
	}
	encoded, err := json.Marshal(direct)
	if err != nil {
		t.Fatalf("marshal direct error envelope: %v", err)
	}
	wire := string(encoded)
	for _, secret := range []string{"admin:s3cr3t", "s3cr3t", "urltok123", "eyJhbGciOiJIUzI1NiJ9", "sig-12345", "/Users/alice", "BEGIN RSA PRIVATE KEY", "MIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn"} {
		if strings.Contains(wire, secret) {
			t.Errorf("JSON wire output leaked %q: %s", secret, wire)
		}
	}
}

func TestSanitizeErrorMessageRedactsSensitiveMaterialAndIsIdempotent(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name      string
		input     string
		forbidden []string
		required  []string
	}{
		{
			name:      "multiline PEM private key block",
			input:     "tls parse failed:\n-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn/ygWyF8PbnGy0\n-----END RSA PRIVATE KEY-----\nfor context prod",
			forbidden: []string{"BEGIN RSA PRIVATE KEY", "END RSA PRIVATE KEY", "MIIEpAIBAAKCAQEA0Z3VS5JJcds3xfn"},
			required:  []string{"tls parse failed:", "[REDACTED]", "for context prod"},
		},
		{
			name:      "EC and OpenSSH PEM blocks",
			input:     "keys -----BEGIN EC PRIVATE KEY-----\nMHcCAQEEIPsecret\n-----END EC PRIVATE KEY----- and -----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjE=\n-----END OPENSSH PRIVATE KEY-----",
			forbidden: []string{"EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "MHcCAQEEIPsecret", "b3BlbnNzaC1rZXktdjE="},
			required:  []string{"keys [REDACTED] and [REDACTED]"},
		},
		{
			name:      "truncated PEM private key fragment",
			input:     "failed parsing key: -----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj\nfor context prod",
			forbidden: []string{"BEGIN PRIVATE KEY", "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj"},
			required:  []string{"failed parsing key: [REDACTED]", "for context prod"},
		},
		{
			name:      "quoted escaped-newline truncated PEM fragment",
			input:     `bad key: "-----BEGIN PRIVATE KEY-----\nMIIEvAIBADANBgkq" rejected`,
			forbidden: []string{"BEGIN PRIVATE KEY", "MIIEvAIBADANBgkq"},
			required:  []string{`bad key: "[REDACTED]" rejected`},
		},
		{
			name:      "Authorization Bearer and Basic headers",
			input:     "request failed: Authorization: Bearer top-secret-bearer and Authorization: Basic dXNlcjpwYXNz and Authorization: raw-header-secret",
			forbidden: []string{"top-secret-bearer", "dXNlcjpwYXNz", "raw-header-secret"},
			required:  []string{"Authorization: Bearer [REDACTED]", "Authorization: Basic [REDACTED]", "Authorization: [REDACTED]"},
		},
		{
			name:      "Go map Authorization header",
			input:     "headers map[Authorization:[Bearer map-secret-999]]",
			forbidden: []string{"map-secret-999"},
			required:  []string{"map[Authorization:[Bearer [REDACTED]]]"},
		},
		{
			name:      "standalone Bearer and Basic tokens",
			input:     "auth failed with Bearer k8s-tok-xyz123 and Basic YWRtaW46c2VjcmV0.",
			forbidden: []string{"k8s-tok-xyz123", "YWRtaW46c2VjcmV0"},
			required:  []string{"Bearer [REDACTED]", "Basic [REDACTED]."},
		},
		{
			name:      "standalone JWT with trailing hyphen",
			input:     "cannot verify eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJzeXN0ZW06c2VydmljZWFjY291bnQifQ.sig_ABC-123- in request",
			forbidden: []string{"eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9", "eyJzdWIiOiJzeXN0ZW06c2VydmljZWFjY291bnQifQ", "sig_ABC-123-"},
			required:  []string{"cannot verify [REDACTED] in request"},
		},
		{
			name:      "URL embedded userinfo including password with at-sign",
			input:     `Get "https://ops:p@ssw0rd@10.0.0.10:6443/api/v1/pods": dial tcp, proxy http://proxy-tok@127.0.0.1:8888`,
			forbidden: []string{"ops:p@ssw0rd", "p@ssw0rd", "proxy-tok"},
			required:  []string{`https://[REDACTED]@10.0.0.10:6443/api/v1/pods`, `http://[REDACTED]@127.0.0.1:8888`},
		},
		{
			name:      "inline credential key value formats",
			input:     `token=tok123 password="my secret pass" secret: topsecret client-key-data: LS0tLS1CRUdJTiBSU0E= {"access_token":"ya29.secret","api_key":"sk_live_999"} https://127.0.0.1:6443/api?token=qtok&limit=50`,
			forbidden: []string{"tok123", "my secret pass", "topsecret", "LS0tLS1CRUdJTiBSU0E=", "ya29.secret", "sk_live_999", "qtok"},
			required:  []string{`token=[REDACTED]`, `password="[REDACTED]"`, `secret: [REDACTED]`, `client-key-data: [REDACTED]`, `"access_token":"[REDACTED]"`, `"api_key":"[REDACTED]"`, `?token=[REDACTED]&limit=50`},
		},
		{
			name:      "static host home paths macOS and Linux",
			input:     `open /Users/alice/.kube/config, stat /private/Users/alice/.config/k9s/aliases.yaml, read "/home/bob/.config/k9s/plugins.yaml", uri file:///Users/carol/.kube/config`,
			forbidden: []string{"/Users/alice", "/private/Users/alice", "/home/bob", "/Users/carol"},
			required:  []string{"open ~/.kube/config", "stat ~/.config/k9s/aliases.yaml", `read "~/.config/k9s/plugins.yaml"`, "uri file://~/.kube/config"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got := SanitizeErrorMessage(tc.input)
			for _, secret := range tc.forbidden {
				if strings.Contains(got, secret) {
					t.Errorf("SanitizeErrorMessage() leaked %q\n got: %q", secret, got)
				}
			}
			for _, want := range tc.required {
				if !strings.Contains(got, want) {
					t.Errorf("SanitizeErrorMessage() missing expected %q\n got: %q", want, got)
				}
			}
			if again := SanitizeErrorMessage(got); again != got {
				t.Errorf("SanitizeErrorMessage() is not idempotent:\nfirst:  %q\nsecond: %q", got, again)
			}
		})
	}
}

func TestSanitizeErrorMessageRedactsDynamicHomeEnv(t *testing.T) {
	customHome := filepath.Join(t.TempDir(), "custom-home")
	t.Setenv("HOME", customHome)

	input := "open " + filepath.Join(customHome, ".config", "k9s", "aliases.yaml") + ": permission denied"
	got := SanitizeErrorMessage(input)
	if strings.Contains(got, customHome) {
		t.Fatalf("SanitizeErrorMessage() leaked $HOME %q in %q", customHome, got)
	}
	want := "open ~/.config/k9s/aliases.yaml: permission denied"
	if got != want {
		t.Fatalf("SanitizeErrorMessage() = %q, want %q", got, want)
	}
	if again := SanitizeErrorMessage(got); again != got {
		t.Fatalf("SanitizeErrorMessage() not idempotent: %q vs %q", got, again)
	}
}

func TestSanitizeErrorMessagePreservesValidKubernetesMessages(t *testing.T) {
	t.Parallel()

	preserved := []string{
		`pods "api-0" is forbidden: User "alice@example.com" cannot get resource "pods/log" in API group "" in the namespace "team-a"`,
		`secrets "db-creds" is forbidden: User "system:serviceaccount:team-a:viewer" cannot get resource "secrets" in API group "" in the namespace "team-a"`,
		`secret "tls-cert" not found`,
		`Pod "web" is invalid: spec.volumes[0].secret: Forbidden: may not specify more than 1 volume type`,
		`Deployment.apps "web" is invalid: spec.template.spec.containers[0].env[0].valueFrom.secretKeyRef.name: Required value`,
		`Operation cannot be fulfilled on deployments.apps "web": the object has been modified; please apply your changes to the latest version and try again`,
		`Basic authentication failed: invalid bearer token.`,
		`Get "https://api.example.com:6443/users/alice@example.com": dial tcp 10.0.0.1:6443: connect: connection refused`,
		`Get "https://example.com/home/dashboard": context deadline exceeded`,
	}

	for _, message := range preserved {
		got := SanitizeErrorMessage(message)
		if got != message {
			t.Errorf("SanitizeErrorMessage() unexpectedly altered valid message:\nwant: %q\n got: %q", message, got)
		}
		if again := SanitizeErrorMessage(got); again != got {
			t.Errorf("SanitizeErrorMessage() not idempotent on %q: %q", message, again)
		}
	}
}

func TestFailureWithDetailsAndMarshalJSONSanitizeDetails(t *testing.T) {
	t.Parallel()

	env := FailureWithDetails("req-details", ErrCodeKubernetesError, errors.New("   "), map[string]any{
		"message": "open /Users/alice/.kube/config with token=secret-detail-1",
		"nested":  []any{"Bearer nested-tok-99", 403, true, nil},
	})
	if env.Error == nil || env.Error.Message != "unknown error" {
		t.Fatalf("expected normalized unknown error, got %#v", env.Error)
	}
	encoded, err := json.Marshal(env)
	if err != nil {
		t.Fatalf("marshal error: %v", err)
	}
	wire := string(encoded)
	for _, secret := range []string{"secret-detail-1", "nested-tok-99", "/Users/alice"} {
		if strings.Contains(wire, secret) {
			t.Errorf("wire JSON leaked %q: %s", secret, wire)
		}
	}
	if !strings.Contains(wire, "~/.kube/config") || !strings.Contains(wire, "403") || !strings.Contains(wire, "true") {
		t.Errorf("wire JSON lost expected sanitized/typed fields: %s", wire)
	}
}

func TestSanitizeErrorMessageWave1SecurityRegressions(t *testing.T) {
	t.Parallel()

	lowBasic := base64.RawStdEncoding.EncodeToString([]byte("k:kk:k"))
	jwe := "eyJhbGciOiJkaXIiLCJlbmMiOiJBMjU2R0NNIn0..aaaa_bbbb.cccc_dddd.eeee_ffff"
	wsJWT := base64.RawURLEncoding.EncodeToString([]byte(`{ "alg":"none"}`)) + ".eyJzdWIiOiJ1c2VyIn0.sig-999"

	cases := []struct {
		name      string
		input     string
		forbidden []string
		required  []string
	}{
		{
			name:      "escaped JSON quotes",
			input:     `bad body: {\"token\":\"super-secret-esc\",\"password\":\"s3cr3t-esc\"}`,
			forbidden: []string{"super-secret-esc", "s3cr3t-esc"},
			required:  []string{`\"token\":\"[REDACTED]\"`, `\"password\":\"[REDACTED]\"`},
		},
		{
			name:      "compound snake and camel keys",
			input:     `db_password=s1 session_token=s2 webhook_secret=s3 userPassword=s4 mySecret=s5 x-api-key: s6 passphrase=s7 client-key=s8 aws_secret_access_key=s9`,
			forbidden: []string{"=s1", "=s2", "=s3", "=s4", "=s5", ": s6", "=s7", "=s8", "=s9"},
		},
		{
			name:      "JSON array credential value",
			input:     `{"token": ["array-secret-123"]}`,
			forbidden: []string{"array-secret-123"},
			required:  []string{`["[REDACTED]"]`},
		},
		{
			name:      "truncated quoted secret",
			input:     "token=\"trunc-secret-1",
			forbidden: []string{"trunc-secret-1"},
		},
		{
			name:      "multiline quoted secret",
			input:     "secret=\"line1\nline2\"",
			forbidden: []string{"line1", "line2"},
		},
		{
			name:      "REDACTED prefix bypass",
			input:     `token=[REDACTED]real-secret Bearer [REDACTED]real-bearer Authorization: [REDACTED]real-auth`,
			forbidden: []string{"real-secret", "real-bearer", "real-auth"},
		},
		{
			name:      "quoted and complex Authorization headers",
			input:     `Authorization: Bearer "q-bearer-1" Authorization: Digest username="u", response="6629fae4" Authorization: AWS4-HMAC-SHA256 Credential=AKIA123, Signature=deadbeef`,
			forbidden: []string{"q-bearer-1", "6629fae4", "AKIA123", "deadbeef"},
		},
		{
			name:      "Cookie and Set-Cookie headers",
			input:     "Cookie: session=abc123; csrf=xyz\nSet-Cookie: sid=secret999; HttpOnly",
			forbidden: []string{"abc123", "xyz", "secret999"},
			required:  []string{"Cookie: [REDACTED]", "Set-Cookie: [REDACTED]"},
		},
		{
			name:      "standalone quoted Bearer and lowercase Basic",
			input:     `Bearer "quoted-b-tok" and Basic ` + lowBasic,
			forbidden: []string{"quoted-b-tok", lowBasic},
		},
		{
			name:      "JWT with underscore prefix, JWE, and whitespace header",
			input:     `jwt_eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.sig1234 ` + jwe + ` ` + wsJWT,
			forbidden: []string{"eyJhbGciOiJIUzI1NiJ9", "cccc_dddd", "eeee_ffff", "sig-999"},
		},
		{
			name:      "truncated encrypted PEM with Proc-Type and DEK-Info",
			input:     "failed key:\n-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,0123456789ABCDEF\n\nMIIE\nstatus=500 /etc/hosts",
			forbidden: []string{"Proc-Type", "DEK-Info", "0123456789ABCDEF", "MIIE"},
			required:  []string{"status=500", "/etc/hosts"},
		},
		{
			name:      "URL preceding char and sub-delim password",
			input:     `-https://user:sec1@host:6443/api err.https://admin:p(ss)w,rd@10.0.0.1:6443/api [https://api.example.com]alice@example.com`,
			forbidden: []string{"sec1", "p(ss)w,rd"},
			required:  []string{"[https://api.example.com]alice@example.com"},
		},
		{
			name:      "APFS firmlink, file localhost, and trailing boundaries",
			input:     "open /System/Volumes/Data/Users/alice/.kube/config uri file://localhost/Users/bob/.kube/config `/Users/carol` ?dir=/Users/dan&a=1 cannot access /Users/eve.",
			forbidden: []string{"/System/Volumes/Data/Users/alice", "/Users/bob", "/Users/carol", "/Users/dan", "/Users/eve"},
			required:  []string{"~/.kube/config", "file://localhost~/.kube/config", "`~`", "?dir=~&a=1", "cannot access ~."},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			got := SanitizeErrorMessage(tc.input)
			for _, secret := range tc.forbidden {
				if strings.Contains(got, secret) {
					t.Errorf("leaked %q in %q", secret, got)
				}
			}
			for _, want := range tc.required {
				if !strings.Contains(got, want) {
					t.Errorf("missing %q in %q", want, got)
				}
			}
			if again := SanitizeErrorMessage(got); again != got {
				t.Errorf("not idempotent:\nfirst:  %q\nsecond: %q", got, again)
			}
		})
	}

	if runtime.GOOS == "darwin" {
		t.Run("darwin case-variant static user path", func(t *testing.T) {
			got := SanitizeErrorMessage("open /users/Alice/.kube/config")
			if strings.Contains(got, "/users/Alice") || !strings.Contains(got, "~/.kube/config") {
				t.Fatalf("darwin case-variant leak: %q", got)
			}
		})
	}

	t.Run("linear time on repeated unclosed PEM headers", func(t *testing.T) {
		input := strings.Repeat("-----BEGIN PRIVATE KEY----- ", 5000)
		start := time.Now()
		got := SanitizeErrorMessage(input)
		if elapsed := time.Since(start); elapsed > 2*time.Second {
			t.Fatalf("SanitizeErrorMessage took too long (%v); possible quadratic regression", elapsed)
		}
		if strings.Contains(got, "BEGIN PRIVATE KEY") {
			t.Fatalf("unclosed PEM header leaked")
		}
	})
}
