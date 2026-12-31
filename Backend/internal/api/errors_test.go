package api

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"syscall"
	"testing"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

func TestClassifyKubeErrorHTTPStatusCodes(t *testing.T) {
	t.Parallel()

	podsGR := schema.GroupResource{Resource: "pods"}
	cases := []struct {
		name          string
		err           error
		wantCategory  string
		wantStatus    int
		wantReason    string
		wantRetryable bool
	}{
		{
			name:          "400 bad request",
			err:           apierrors.NewBadRequest("invalid label selector"),
			wantCategory:  "bad_request",
			wantStatus:    400,
			wantReason:    string(metav1.StatusReasonBadRequest),
			wantRetryable: false,
		},
		{
			name:          "401 unauthorized",
			err:           apierrors.NewUnauthorized("token expired"),
			wantCategory:  "unauthorized",
			wantStatus:    401,
			wantReason:    string(metav1.StatusReasonUnauthorized),
			wantRetryable: false,
		},
		{
			name:          "403 forbidden",
			err:           apierrors.NewForbidden(podsGR, "api-0", errors.New("denied")),
			wantCategory:  "forbidden",
			wantStatus:    403,
			wantReason:    string(metav1.StatusReasonForbidden),
			wantRetryable: false,
		},
		{
			name:          "404 not found",
			err:           apierrors.NewNotFound(podsGR, "api-0"),
			wantCategory:  "not_found",
			wantStatus:    404,
			wantReason:    string(metav1.StatusReasonNotFound),
			wantRetryable: false,
		},
		{
			name:          "405 method not allowed",
			err:           apierrors.NewMethodNotSupported(podsGR, "patch"),
			wantCategory:  "bad_request",
			wantStatus:    405,
			wantReason:    string(metav1.StatusReasonMethodNotAllowed),
			wantRetryable: false,
		},
		{
			name:          "408 request timeout",
			err:           &apierrors.StatusError{ErrStatus: metav1.Status{Code: 408, Message: "request timeout"}},
			wantCategory:  "unavailable",
			wantStatus:    408,
			wantRetryable: true,
		},
		{
			name:          "409 conflict",
			err:           apierrors.NewConflict(podsGR, "api-0", errors.New("modified")),
			wantCategory:  "conflict",
			wantStatus:    409,
			wantReason:    string(metav1.StatusReasonConflict),
			wantRetryable: false,
		},
		{
			name:          "409 already exists",
			err:           apierrors.NewAlreadyExists(podsGR, "api-0"),
			wantCategory:  "conflict",
			wantStatus:    409,
			wantReason:    string(metav1.StatusReasonAlreadyExists),
			wantRetryable: false,
		},
		{
			name:          "410 resource expired",
			err:           apierrors.NewResourceExpired("too old resource version"),
			wantCategory:  "conflict",
			wantStatus:    410,
			wantReason:    string(metav1.StatusReasonExpired),
			wantRetryable: true,
		},
		{
			name:          "410 gone",
			err:           apierrors.NewGone("watch stream expired"),
			wantCategory:  "conflict",
			wantStatus:    410,
			wantReason:    string(metav1.StatusReasonExpired),
			wantRetryable: true,
		},
		{
			name:          "415 unsupported media type",
			err:           &apierrors.StatusError{ErrStatus: metav1.Status{Code: 415, Reason: metav1.StatusReasonUnsupportedMediaType, Message: "unsupported media type"}},
			wantCategory:  "bad_request",
			wantStatus:    415,
			wantReason:    string(metav1.StatusReasonUnsupportedMediaType),
			wantRetryable: false,
		},
		{
			name:          "422 invalid",
			err:           &apierrors.StatusError{ErrStatus: metav1.Status{Code: 422, Reason: metav1.StatusReasonInvalid, Message: "spec invalid"}},
			wantCategory:  "bad_request",
			wantStatus:    422,
			wantReason:    string(metav1.StatusReasonInvalid),
			wantRetryable: false,
		},
		{
			name:          "429 too many requests",
			err:           apierrors.NewTooManyRequests("rate limited", 2),
			wantCategory:  "unavailable",
			wantStatus:    429,
			wantReason:    string(metav1.StatusReasonTooManyRequests),
			wantRetryable: true,
		},
		{
			name:          "500 internal server error",
			err:           apierrors.NewInternalError(errors.New("etcd timeout")),
			wantCategory:  "unavailable",
			wantStatus:    500,
			wantReason:    string(metav1.StatusReasonInternalError),
			wantRetryable: true,
		},
		{
			name:          "502 bad gateway",
			err:           &apierrors.StatusError{ErrStatus: metav1.Status{Code: 502, Message: "bad gateway"}},
			wantCategory:  "unavailable",
			wantStatus:    502,
			wantRetryable: true,
		},
		{
			name:          "503 service unavailable",
			err:           apierrors.NewServiceUnavailable("apiserver starting"),
			wantCategory:  "unavailable",
			wantStatus:    503,
			wantReason:    string(metav1.StatusReasonServiceUnavailable),
			wantRetryable: true,
		},
		{
			name:          "504 gateway timeout",
			err:           apierrors.NewTimeoutError("server timed out", 1),
			wantCategory:  "unavailable",
			wantStatus:    504,
			wantReason:    string(metav1.StatusReasonTimeout),
			wantRetryable: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			details := classifyKubeError(tc.err)
			if details == nil {
				t.Fatal("classifyKubeError() = nil")
			}
			if details.Category != tc.wantCategory {
				t.Errorf("Category = %q, want %q", details.Category, tc.wantCategory)
			}
			if details.StatusCode != tc.wantStatus {
				t.Errorf("StatusCode = %d, want %d", details.StatusCode, tc.wantStatus)
			}
			if tc.wantReason != "" && details.Reason != tc.wantReason {
				t.Errorf("Reason = %q, want %q", details.Reason, tc.wantReason)
			}
			if details.Retryable != tc.wantRetryable {
				t.Errorf("Retryable = %t, want %t", details.Retryable, tc.wantRetryable)
			}
		})
	}
}

func TestClassifyKubeErrorSentinelsAndNil(t *testing.T) {
	t.Parallel()

	if got := classifyKubeError(nil); got != nil {
		t.Fatalf("classifyKubeError(nil) = %#v, want nil", got)
	}

	sentinels := []struct {
		err  error
		want string
	}{
		{ErrKubeconfigMissing, "kubeconfig_missing"},
		{ErrKubeconfigInvalid, "kubeconfig_invalid"},
		{ErrContextInvalid, "context_invalid"},
		{ErrNoActiveContext, "context_not_selected"},
	}
	for _, tc := range sentinels {
		details := classifyKubeError(fmt.Errorf("wrapped: %w", tc.err))
		if details == nil || details.Category != tc.want || details.Retryable {
			t.Errorf("classifyKubeError(%v) = %#v, want category %q non-retryable", tc.err, details, tc.want)
		}
	}
}

func TestClassifyKubeErrorContextCanceledIsNotUnreachable(t *testing.T) {
	t.Parallel()

	wrappedURL := &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/api/v1/pods", Err: context.Canceled}
	nested := fmt.Errorf("list pods: %w", wrappedURL)

	for _, err := range []error{context.Canceled, wrappedURL, nested} {
		if isTransportReachabilityError(err) {
			t.Errorf("isTransportReachabilityError(%v) = true, want false", err)
		}
		details := classifyKubeError(err)
		if details == nil {
			t.Fatalf("classifyKubeError(%v) = nil", err)
		}
		if details.Category != "kubernetes_error" || details.Retryable {
			t.Errorf("classifyKubeError(%v) = %#v, want category=kubernetes_error retryable=false", err, details)
		}
	}

	// Deadlines remain retryable reachability failures.
	deadlineURL := &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/api/v1/pods", Err: context.DeadlineExceeded}
	if !isTransportReachabilityError(deadlineURL) {
		t.Error("isTransportReachabilityError(DeadlineExceeded) = false, want true")
	}
	deadlineDetails := classifyKubeError(deadlineURL)
	if deadlineDetails == nil || deadlineDetails.Category != "unreachable" || !deadlineDetails.Retryable {
		t.Errorf("classifyKubeError(DeadlineExceeded) = %#v, want unreachable/retryable", deadlineDetails)
	}
}

func TestClassifyKubeErrorTLSAndX509AreNotRetryableReachability(t *testing.T) {
	t.Parallel()

	tlsCases := []struct {
		name string
		err  error
	}{
		{
			name: "UnknownAuthorityError wrapped in url.Error",
			err:  &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/version", Err: x509.UnknownAuthorityError{}},
		},
		{
			name: "CertificateInvalidError wrapped in url.Error",
			err:  &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/version", Err: x509.CertificateInvalidError{Reason: x509.Expired}},
		},
		{
			name: "HostnameError wrapped in url.Error",
			err:  &url.Error{Op: "Get", URL: "https://api.example.com:6443/version", Err: x509.HostnameError{Host: "api.example.com", Certificate: &x509.Certificate{}}},
		},
		{
			name: "tls.CertificateVerificationError wrapped in url.Error",
			err:  &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/version", Err: &tls.CertificateVerificationError{Err: x509.UnknownAuthorityError{}}},
		},
		{
			name: "tls.RecordHeaderError",
			err:  &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/version", Err: tls.RecordHeaderError{Msg: "first record does not look like a TLS handshake"}},
		},
		{
			name: "raw x509 string error",
			err:  errors.New("Get \"https://127.0.0.1:6443\": x509: certificate signed by unknown authority"),
		},
		{
			name: "raw tls string error",
			err:  errors.New("remote error: tls: bad certificate"),
		},
	}

	for _, tc := range tlsCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if isTransportReachabilityError(tc.err) {
				t.Errorf("isTransportReachabilityError(%v) = true, want false", tc.err)
			}
			details := classifyKubeError(tc.err)
			if details == nil {
				t.Fatal("classifyKubeError() = nil")
			}
			if details.Category != "unreachable" || details.Reason != "TLSError" || details.Retryable {
				t.Errorf("classifyKubeError() = %#v, want category=unreachable reason=TLSError retryable=false", details)
			}
		})
	}

	// A genuine TLS handshake timeout is a transient network reachability issue.
	handshakeTimeout := &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/version", Err: errors.New("net/http: TLS handshake timeout")}
	timeoutDetails := classifyKubeError(handshakeTimeout)
	if timeoutDetails == nil || timeoutDetails.Category != "unreachable" || !timeoutDetails.Retryable {
		t.Errorf("TLS handshake timeout = %#v, want unreachable/retryable", timeoutDetails)
	}
}

func TestClassifyKubeErrorNonAPIStatusTransportAuthErrors(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name         string
		err          error
		wantCategory string
		wantStatus   int
		wantRetry    bool
	}{
		{
			name:         "url.Error wrapping oauth2 401",
			err:          &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/api", Err: errors.New("oauth2: cannot fetch token: 401 Unauthorized")},
			wantCategory: "unauthorized",
			wantStatus:   401,
			wantRetry:    false,
		},
		{
			name:         "plain text provide credentials",
			err:          errors.New("the server has asked for the client to provide credentials"),
			wantCategory: "unauthorized",
			wantStatus:   401,
			wantRetry:    false,
		},
		{
			name:         "url.Error wrapping proxy 403 Forbidden",
			err:          &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/api", Err: errors.New("server returned HTTP status 403 Forbidden")},
			wantCategory: "forbidden",
			wantStatus:   403,
			wantRetry:    false,
		},
		{
			name:         "spdy upgrade 403",
			err:          errors.New("error upgrading connection: proxy returned 403"),
			wantCategory: "forbidden",
			wantStatus:   403,
			wantRetry:    false,
		},
		{
			name:         "resource named unauthorized stays unreachable",
			err:          &url.Error{Op: "Get", URL: "https://127.0.0.1:6443/api/v1/pods/unauthorized-proxy", Err: syscall.ECONNREFUSED},
			wantCategory: "unreachable",
			wantRetry:    true,
		},
		{
			name:         "connection refused on port 4030 and pod-401 stays unreachable",
			err:          &url.Error{Op: "Get", URL: "https://127.0.0.1:4030/api/v1/pods/pod-401", Err: syscall.ECONNREFUSED},
			wantCategory: "unreachable",
			wantStatus:   0,
			wantRetry:    true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			details := classifyKubeError(tc.err)
			if details == nil {
				t.Fatal("classifyKubeError() = nil")
			}
			if details.Category != tc.wantCategory || details.StatusCode != tc.wantStatus || details.Retryable != tc.wantRetry {
				t.Errorf("classifyKubeError() = %#v, want category=%q status=%d retryable=%t", details, tc.wantCategory, tc.wantStatus, tc.wantRetry)
			}
		})
	}
}

func TestKubeErrorRedactsSecretsAndPathsInErrorAndWireOutput(t *testing.T) {
	t.Parallel()

	rawErr := &apierrors.StatusError{
		ErrStatus: metav1.Status{
			Code:    401,
			Reason:  metav1.StatusReason("Authorization: Bearer secret-reason-tok"),
			Message: `Get "https://admin:s3cr3t@10.0.0.5:6443/api": Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.sig-999 reading /Users/alice/.kube/config key -----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkq`,
			Details: &metav1.StatusDetails{
				Name: "/Users/alice/secret-pod",
			},
		},
	}

	opErr := kubeErrorWithContext(rawErr, errorContext{Verb: "list", Version: "v1", Resource: "pods", Namespaced: boolPtr(false)})
	if opErr == nil || opErr.err == nil {
		t.Fatal("kubeErrorWithContext() returned nil")
	}
	var unwrappedStatus apierrors.APIStatus
	if !errors.As(opErr.err, &unwrappedStatus) || unwrappedStatus.Status().Code != 401 {
		t.Errorf("kubeErrorWithContext() broke error unwrapping for APIStatus: %v", opErr.err)
	}
	unauthOpErr := kubeErrorWithContext(apierrors.NewUnauthorized("Bearer secret-bearer-tok"), errorContext{Verb: "list", Version: "v1", Resource: "pods"})
	if !apierrors.IsUnauthorized(unauthOpErr.err) {
		t.Errorf("kubeErrorWithContext() broke error unwrapping for apierrors.IsUnauthorized")
	}
	if strings.Contains(unauthOpErr.err.Error(), "secret-bearer-tok") {
		t.Errorf("unauthOpErr.err.Error() leaked bearer token: %q", unauthOpErr.err.Error())
	}
	for _, secret := range []string{"admin:s3cr3t", "s3cr3t", "eyJhbGciOiJIUzI1NiJ9", "sig-999", "/Users/alice", "BEGIN PRIVATE KEY", "MIIEvQIBADANBgkq"} {
		if strings.Contains(opErr.err.Error(), secret) {
			t.Errorf("opErr.err.Error() leaked %q: %q", secret, opErr.err.Error())
		}
	}

	details, ok := opErr.details.(*ErrorDetails)
	if !ok || details == nil {
		t.Fatalf("opErr.details = %#v, want *ErrorDetails", opErr.details)
	}
	if strings.Contains(details.Reason, "secret-reason-tok") {
		t.Errorf("ErrorDetails.Reason leaked token: %q", details.Reason)
	}
	if strings.Contains(details.Name, "/Users/alice") {
		t.Errorf("ErrorDetails.Name leaked home path: %q", details.Name)
	}

	// Nil error guard on kubeErrorWithContext.
	nilOpErr := kubeErrorWithContext(nil, errorContext{})
	if nilOpErr == nil || nilOpErr.err == nil || nilOpErr.err.Error() == "" {
		t.Fatalf("kubeErrorWithContext(nil) = %#v", nilOpErr)
	}

	// End-to-end NDJSON wire verification through Server.
	responses := runRequests(t, &fakeCluster{listErr: rawErr},
		request("list-leak", "resource.list", map[string]any{"gvr": "v1/pods", "namespaced": true, "namespace": "default"}),
	)
	env := envelopeByID(t, responses, "list-leak")
	if env.Error == nil {
		t.Fatal("expected error response")
	}
	wireBytes, err := json.Marshal(env)
	if err != nil {
		t.Fatalf("marshal envelope: %v", err)
	}
	wire := string(wireBytes)
	for _, secret := range []string{"admin:s3cr3t", "s3cr3t", "secret-reason-tok", "eyJhbGciOiJIUzI1NiJ9", "sig-999", "/Users/alice", "BEGIN PRIVATE KEY", "MIIEvQIBADANBgkq"} {
		if strings.Contains(wire, secret) {
			t.Errorf("NDJSON response leaked %q: %s", secret, wire)
		}
	}
}

func TestClassifyKubeErrorAvoidsBare401403AndEOFSubstrings(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name         string
		err          error
		wantCategory string
	}{
		{"bare port 403", errors.New("connection aborted on port 403"), "kubernetes_error"},
		{"bare word with eof substring", errors.New("typedef mismatch in geoframe"), "kubernetes_error"},
		{"real unexpected EOF", errors.New("unexpected EOF"), "unreachable"},
		{"http 401 phrase", errors.New("proxy returned HTTP 401"), "unauthorized"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			details := classifyKubeError(tc.err)
			if details.Category != tc.wantCategory {
				t.Fatalf("category = %q, want %q (err=%v)", details.Category, tc.wantCategory, tc.err)
			}
		})
	}
}
