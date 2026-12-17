package api

import (
	"context"
	"errors"
	"net"
	"net/url"
	"strings"
	"syscall"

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
	details := &ErrorDetails{Category: "kubernetes_error"}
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
		details.Category = "kubeconfig_missing"
		return details
	case errors.Is(err, ErrKubeconfigInvalid):
		details.Category = "kubeconfig_invalid"
		return details
	case errors.Is(err, ErrContextInvalid):
		details.Category = "context_invalid"
		return details
	case errors.Is(err, ErrNoActiveContext):
		details.Category = "context_not_selected"
		return details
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
			details.Category = "forbidden"
		case apierrors.IsUnauthorized(err) || status.Code == 401 || status.Reason == metav1.StatusReasonUnauthorized:
			details.Category = "unauthorized"
		case apierrors.IsNotFound(err) || status.Code == 404 || status.Reason == metav1.StatusReasonNotFound:
			details.Category = "not_found"
		case apierrors.IsConflict(err) || status.Code == 409 || status.Reason == metav1.StatusReasonConflict:
			details.Category = "conflict"
		case apierrors.IsBadRequest(err) || apierrors.IsInvalid(err) || status.Code == 400 || status.Code == 422:
			details.Category = "bad_request"
		case apierrors.IsTimeout(err) || apierrors.IsServerTimeout(err) || apierrors.IsServiceUnavailable(err) || apierrors.IsTooManyRequests(err) || status.Code == 429 || status.Code == 503 || status.Code == 504:
			details.Category = "unavailable"
			details.Retryable = true
		}
		return details
	}

	if isTransportReachabilityError(err) {
		details.Category = "unreachable"
		details.Retryable = true
		return details
	}

	return details
}

func isTransportReachabilityError(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		return true
	}
	message := strings.ToLower(err.Error())
	for _, needle := range []string{"connection refused", "no such host", "i/o timeout", "tls handshake", "dial tcp", "eof"} {
		if strings.Contains(message, needle) {
			return true
		}
	}
	return false
}

func kubeErrorWithContext(err error, meta errorContext) *operationError {
	return &operationError{code: "kubernetes_error", err: err, details: classifyKubeError(err, meta)}
}

func boolPtr(v bool) *bool { return &v }
