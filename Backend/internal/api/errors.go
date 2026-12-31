package api

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/url"
	"strings"
	"syscall"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// ErrorDetails attaches structured, credential-free classification metadata to
// protocol errors so the native UI can present precise permission, auth,
// connectivity, or kubeconfig recovery actions without parsing prose.
type ErrorDetails struct {
	Category    string `json:"category"`
	StatusCode  int    `json:"statusCode,omitempty"`
	Reason      string `json:"reason,omitempty"`
	Verb        string `json:"verb,omitempty"`
	Group       string `json:"group,omitempty"`
	Version     string `json:"version,omitempty"`
	Resource    string `json:"resource,omitempty"`
	Subresource string `json:"subresource,omitempty"`
	Namespace   string `json:"namespace,omitempty"`
	Name        string `json:"name,omitempty"`
	Scope       string `json:"scope,omitempty"`
	Retryable   bool   `json:"retryable,omitempty"`
}

type errorContext struct {
	Verb                        string
	Group                       string
	Version                     string
	Resource                    string
	Subresource                 string
	Namespace                   string
	Name                        string
	Namespaced                  *bool
	AllowStatusResourceOverride bool
}

func (c errorContext) scope() string {
	if c.Namespaced != nil {
		if !*c.Namespaced || strings.TrimSpace(c.Namespace) == "" {
			return "cluster"
		}
		return "namespace"
	}
	if strings.TrimSpace(c.Namespace) != "" {
		return "namespace"
	}
	if c.Resource != "" {
		return "cluster"
	}
	return ""
}

func classifyKubeError(err error, meta ...errorContext) *ErrorDetails {
	if err == nil {
		return nil
	}
	details := &ErrorDetails{Category: protocol.ErrCategoryKubernetesError}
	if len(meta) > 0 {
		m := meta[0]
		details.Verb = m.Verb
		details.Group = m.Group
		details.Version = m.Version
		details.Resource = m.Resource
		details.Subresource = m.Subresource
		details.Namespace = m.Namespace
		details.Name = m.Name
		details.Scope = m.scope()
	}

	switch {
	case errors.Is(err, ErrKubeconfigMissing):
		details.Category = protocol.ErrCategoryKubeconfigMissing
		return sanitizeErrorDetails(details)
	case errors.Is(err, ErrKubeconfigInvalid):
		details.Category = protocol.ErrCategoryKubeconfigInvalid
		return sanitizeErrorDetails(details)
	case errors.Is(err, ErrContextInvalid):
		details.Category = protocol.ErrCategoryContextInvalid
		return sanitizeErrorDetails(details)
	case errors.Is(err, ErrNoActiveContext):
		details.Category = protocol.ErrCategoryContextNotSelected
		return sanitizeErrorDetails(details)
	case errors.Is(err, context.Canceled):
		// Protocol v1 has no cancellation category; stay "kubernetes_error"
		// rather than reporting the cluster as unreachable.
		details.Reason = "Canceled"
		details.Retryable = false
		return sanitizeErrorDetails(details)
	}

	var statusErr apierrors.APIStatus
	if errors.As(err, &statusErr) {
		status := statusErr.Status()
		details.StatusCode = int(status.Code)
		details.Reason = string(status.Reason)
		if status.Details != nil {
			allowOverride := len(meta) > 0 && meta[0].AllowStatusResourceOverride
			if status.Details.Group != "" && (details.Group == "" || allowOverride) {
				details.Group = status.Details.Group
			}
			if status.Details.Kind != "" && (details.Resource == "" || allowOverride) {
				details.Resource = status.Details.Kind
			}
			if status.Details.Name != "" && (details.Name == "" || allowOverride) {
				details.Name = status.Details.Name
			}
		}
		switch {
		case apierrors.IsForbidden(err) || status.Code == 403 || status.Reason == metav1.StatusReasonForbidden:
			details.Category = protocol.ErrCategoryForbidden
		case apierrors.IsUnauthorized(err) || status.Code == 401 || status.Reason == metav1.StatusReasonUnauthorized:
			details.Category = protocol.ErrCategoryUnauthorized
		case apierrors.IsNotFound(err) || status.Code == 404 || status.Reason == metav1.StatusReasonNotFound:
			details.Category = protocol.ErrCategoryNotFound
		case apierrors.IsResourceExpired(err) || apierrors.IsGone(err) || status.Code == 410 || status.Reason == metav1.StatusReasonExpired || status.Reason == metav1.StatusReasonGone:
			details.Category = protocol.ErrCategoryConflict
			details.Retryable = true
			details.Reason = string(metav1.StatusReasonExpired)
		case apierrors.IsConflict(err) || apierrors.IsAlreadyExists(err) || status.Code == 409 || status.Reason == metav1.StatusReasonConflict || status.Reason == metav1.StatusReasonAlreadyExists:
			details.Category = protocol.ErrCategoryConflict
		case apierrors.IsBadRequest(err) || apierrors.IsInvalid(err) || apierrors.IsMethodNotSupported(err) || apierrors.IsUnsupportedMediaType(err) ||
			status.Code == 400 || status.Code == 405 || status.Code == 415 || status.Code == 422 ||
			status.Reason == metav1.StatusReasonBadRequest || status.Reason == metav1.StatusReasonInvalid ||
			status.Reason == metav1.StatusReasonMethodNotAllowed || status.Reason == metav1.StatusReasonUnsupportedMediaType:
			details.Category = protocol.ErrCategoryBadRequest
		case apierrors.IsTimeout(err) || apierrors.IsServerTimeout(err) || apierrors.IsServiceUnavailable(err) || apierrors.IsTooManyRequests(err) || apierrors.IsInternalError(err) ||
			status.Code == 408 || status.Code == 429 || status.Code == 500 || status.Code == 502 || status.Code == 503 || status.Code == 504:
			details.Category = protocol.ErrCategoryUnavailable
			details.Retryable = true
		}
		return sanitizeErrorDetails(details)
	}

	if isTLSError(err) {
		// The server could not be verified. The category stays within the
		// protocol v1 set the app understands; retrying cannot help.
		details.Category = protocol.ErrCategoryUnreachable
		details.Reason = "TLSError"
		details.Retryable = false
		return sanitizeErrorDetails(details)
	}

	if category, statusCode, reason, ok := classifyTransportAuthError(err); ok {
		details.Category = category
		details.StatusCode = statusCode
		details.Reason = reason
		details.Retryable = false
		return sanitizeErrorDetails(details)
	}

	if isTransportReachabilityError(err) {
		details.Category = protocol.ErrCategoryUnreachable
		details.Retryable = true
		return sanitizeErrorDetails(details)
	}

	return sanitizeErrorDetails(details)
}

func isTLSError(err error) bool {
	if err == nil {
		return false
	}
	var unknownAuthority x509.UnknownAuthorityError
	if errors.As(err, &unknownAuthority) {
		return true
	}
	var certInvalid x509.CertificateInvalidError
	if errors.As(err, &certInvalid) {
		return true
	}
	var hostnameErr x509.HostnameError
	if errors.As(err, &hostnameErr) {
		return true
	}
	var systemRootsErr x509.SystemRootsError
	if errors.As(err, &systemRootsErr) {
		return true
	}
	var certVerifyErr *tls.CertificateVerificationError
	if errors.As(err, &certVerifyErr) {
		return true
	}
	var recordHeaderErr tls.RecordHeaderError
	if errors.As(err, &recordHeaderErr) {
		return true
	}
	message := strings.ToLower(err.Error())
	if strings.Contains(message, "x509:") {
		return true
	}
	if strings.Contains(message, "tls:") && !strings.Contains(message, "timeout") {
		return true
	}
	return false
}

func classifyTransportAuthError(err error) (category string, statusCode int, reason string, ok bool) {
	if err == nil {
		return "", 0, "", false
	}
	// A url.Error's text includes the request URL, whose resource names must not
	// be mistaken for an authentication failure.
	var urlErr *url.Error
	if errors.As(err, &urlErr) && urlErr.Err != nil {
		err = urlErr.Err
	}
	message := strings.ToLower(err.Error())
	switch {
	case containsHTTPStatusPhrase(message, "403", "forbidden"):
		return protocol.ErrCategoryForbidden, 403, string(metav1.StatusReasonForbidden), true
	case containsHTTPStatusPhrase(message, "401", "unauthorized"):
		return protocol.ErrCategoryUnauthorized, 401, string(metav1.StatusReasonUnauthorized), true
	case strings.Contains(message, "unauthorized"),
		strings.Contains(message, "provide credentials"),
		strings.Contains(message, "authentication required"),
		strings.Contains(message, "token expired"),
		strings.Contains(message, "token has expired"),
		strings.Contains(message, "invalid_token"),
		strings.Contains(message, "invalid_grant"):
		return protocol.ErrCategoryUnauthorized, 401, string(metav1.StatusReasonUnauthorized), true
	case strings.Contains(message, "forbidden"):
		return protocol.ErrCategoryForbidden, 403, string(metav1.StatusReasonForbidden), true
	default:
		return "", 0, "", false
	}
}

func containsHTTPStatusPhrase(message, code, label string) bool {
	prefixes := []string{
		"status " + code,
		"status: " + code,
		"status=" + code,
		"http " + code,
		"http/1.0 " + code,
		"http/1.1 " + code,
		"http/2 " + code,
		"code " + code,
		"code: " + code,
		"code=" + code,
		"returned " + code,
		"response " + code,
		"token: " + code,
	}
	for _, prefix := range prefixes {
		idx := strings.Index(message, prefix)
		for idx >= 0 {
			end := idx + len(prefix)
			if end == len(message) || !isASCIIDigit(message[end]) {
				return true
			}
			next := strings.Index(message[end:], prefix)
			if next < 0 {
				break
			}
			idx = end + next
		}
	}
	// Also accept "<code > <label>" (e.g. "401 unauthorized", "403 forbidden").
	suffix := code + " " + label
	idx := strings.Index(message, suffix)
	for idx >= 0 {
		if idx == 0 || !isASCIIDigit(message[idx-1]) {
			return true
		}
		next := strings.Index(message[idx+len(suffix):], suffix)
		if next < 0 {
			break
		}
		idx = idx + len(suffix) + next
	}
	return false
}

func isASCIIDigit(b byte) bool {
	return b >= '0' && b <= '9'
}

func isTransportReachabilityError(err error) bool {
	if err == nil || errors.Is(err, context.Canceled) || isTLSError(err) {
		return false
	}
	if _, _, _, isAuth := classifyTransportAuthError(err); isAuth {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		if urlErr.Timeout() {
			return true
		}
		if urlErr.Err != nil {
			if errors.Is(urlErr.Err, context.Canceled) || isTLSError(urlErr.Err) {
				return false
			}
			if _, _, _, isAuth := classifyTransportAuthError(urlErr.Err); isAuth {
				return false
			}
			return isTransportReachabilityError(urlErr.Err)
		}
		return false
	}
	message := strings.ToLower(err.Error())
	for _, needle := range []string{"connection refused", "no such host", "i/o timeout", "tls handshake timeout", "dial tcp", "unexpected eof"} {
		if strings.Contains(message, needle) {
			return true
		}
	}
	return hasWordBoundedEOF(message)
}

func hasWordBoundedEOF(message string) bool {
	idx := 0
	for idx < len(message) {
		rel := strings.Index(message[idx:], "eof")
		if rel < 0 {
			return false
		}
		start := idx + rel
		end := start + 3
		beforeOK := start == 0 || !isWordChar(message[start-1])
		afterOK := end == len(message) || !isWordChar(message[end])
		if beforeOK && afterOK {
			return true
		}
		idx = start + 1
	}
	return false
}

func isWordChar(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_'
}

func sanitizeErrorDetails(details *ErrorDetails) *ErrorDetails {
	if details == nil {
		return nil
	}
	details.Reason = protocol.SanitizeErrorMessage(details.Reason)
	details.Verb = protocol.SanitizeErrorMessage(details.Verb)
	details.Group = protocol.SanitizeErrorMessage(details.Group)
	details.Version = protocol.SanitizeErrorMessage(details.Version)
	details.Resource = protocol.SanitizeErrorMessage(details.Resource)
	details.Subresource = protocol.SanitizeErrorMessage(details.Subresource)
	details.Namespace = protocol.SanitizeErrorMessage(details.Namespace)
	details.Name = protocol.SanitizeErrorMessage(details.Name)
	return details
}

type sanitizedError struct {
	err error
}

func (e sanitizedError) Error() string {
	if e.err == nil {
		return "unknown error"
	}
	return protocol.SanitizeErrorMessage(e.err.Error())
}

func (e sanitizedError) Unwrap() error {
	return e.err
}

func kubeErrorWithContext(err error, meta errorContext) *operationError {
	if err == nil {
		return &operationError{code: protocol.ErrCodeKubernetesError, err: errors.New("unknown error")}
	}
	return &operationError{
		code:    protocol.ErrCodeKubernetesError,
		err:     sanitizedError{err: err},
		details: classifyKubeError(err, meta),
	}
}

func boolPtr(v bool) *bool { return &v }
