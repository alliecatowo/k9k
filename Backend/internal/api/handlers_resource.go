package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

const (
	defaultResourcePageLimit int64 = 250
	maxResourcePageLimit     int64 = 500
	maxScaleReplicas         int32 = 10_000
)

func (s *Server) handleResourceOps(ctx context.Context, request protocol.Request) (any, *operationError) {
	switch request.Operation {
	case protocol.OpNamespaceList:
		result, err := s.cluster.Namespaces(ctx)
		if err != nil {
			return nil, kubeErrorWithContext(err, errorContext{Verb: "list", Version: "v1", Resource: "namespaces", Namespaced: boolPtr(false)})
		}
		return result, nil
	case protocol.OpDiscoveryList:
		var params struct {
			IncludeWarnings bool `json:"includeWarnings"`
		}
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		if params.IncludeWarnings {
			result, err := s.cluster.DiscoveryWithWarnings(ctx)
			if err != nil {
				return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Resource: "discovery", Namespaced: boolPtr(false)})
			}
			return result, nil
		}
		result, err := s.cluster.Discovery(ctx)
		if err != nil {
			return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Resource: "discovery", Namespaced: boolPtr(false)})
		}
		return result, nil
	case protocol.OpResourceList:
		params, err := decodeResourceParams(request.Params, false)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, listErr := s.cluster.List(ctx, params.gvr(), params.Namespace, params.isNamespaced(), params.Selector, params.FieldSelector)
		if listErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(listErr, errorContext{Verb: "list", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Namespaced: &namespaced})
		}
		return result, nil
	case protocol.OpResourceListPage:
		params, err := decodeResourceListPageParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, listErr := s.cluster.ListPage(ctx, params.gvr(), params.Namespace, params.isNamespaced(), params.listQuery())
		if listErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(listErr, errorContext{Verb: "list", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Namespaced: &namespaced})
		}
		return result, nil
	case protocol.OpResourceGet:
		params, err := decodeResourceParams(request.Params, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, getErr := s.cluster.Get(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
		if getErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(getErr, errorContext{Verb: "get", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced})
		}
		return result.Object, nil
	case protocol.OpRelationshipsGet:
		params, err := decodeResourceParams(request.Params, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, relationshipErr := s.relationships(ctx, params)
		if relationshipErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(relationshipErr, errorContext{Verb: "get", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced})
		}
		return result, nil
	case protocol.OpResourceEvents:
		var params struct {
			Namespace string `json:"namespace"`
			UID       string `json:"uid"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace = strings.TrimSpace(params.Namespace)
		params.UID = strings.TrimSpace(params.UID)
		if params.Namespace == "" && params.UID == "" {
			return nil, invalidParams(errors.New("namespace or uid is required for event lookup"))
		}
		result, eventsErr := s.cluster.Events(ctx, params.Namespace, params.UID)
		if eventsErr != nil {
			return nil, kubeErrorWithContext(eventsErr, errorContext{Verb: "list", Version: "v1", Resource: "events", Namespace: params.Namespace, Namespaced: boolPtr(params.Namespace != "")})
		}
		return result, nil
	case protocol.OpMetricsList:
		params, err := decodeMetricsQuery(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, metricsErr := s.cluster.Metrics(ctx, params)
		if metricsErr != nil {
			var unavailable *MetricsUnavailableError
			if errors.As(metricsErr, &unavailable) {
				return nil, &operationError{code: protocol.ErrCodeMetricsUnavailable, err: metricsErr}
			}
			verb := "list"
			if params.Name != "" {
				verb = "get"
			}
			return nil, kubeErrorWithContext(metricsErr, errorContext{
				Verb: verb, Group: "metrics.k8s.io", Version: params.Version, Resource: params.Resource,
				Namespace: params.Namespace, Name: params.Name, Namespaced: boolPtr(params.Resource == "pods"),
			})
		}
		return map[string]any{
			"apiVersion": "metrics.k8s.io/" + params.Version,
			"resource":   params.Resource,
			"items":      result,
		}, nil
	case protocol.OpRBACCheck:
		params, err := decodeAccessCheckParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, reviewErr := s.cluster.CheckAccess(ctx, params.accessCheck())
		if reviewErr != nil {
			return nil, kubeErrorWithContext(reviewErr, errorContext{
				Verb: "create", Group: "authorization.k8s.io", Version: "v1", Resource: "selfsubjectaccessreviews", Namespaced: boolPtr(false),
			})
		}
		return result, nil
	case protocol.OpRBACEffective:
		var params EffectiveRBACRequest
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := validateEffectiveRBACRequest(&params); err != nil {
			return nil, invalidParams(err)
		}
		result, analysisErr := s.cluster.EffectiveRBAC(ctx, params)
		if analysisErr != nil {
			return nil, kubeErrorWithContext(analysisErr, errorContext{
				Verb: "list", Group: "rbac.authorization.k8s.io", Version: "v1",
				Resource: "rolebindings", Namespace: params.BindingNamespace, Namespaced: boolPtr(params.BindingNamespace != ""),
			})
		}
		return result, nil
	case protocol.OpPortForwardResolveSvc:
		var params struct {
			Namespace   string `json:"namespace"`
			Service     string `json:"service"`
			ServicePort int    `json:"servicePort"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace = strings.TrimSpace(params.Namespace)
		params.Service = strings.TrimSpace(params.Service)
		if params.Namespace == "" || params.Service == "" {
			return nil, invalidParams(errors.New("namespace and service are required"))
		}
		if params.ServicePort < 1 || params.ServicePort > 65535 {
			return nil, invalidParams(errors.New("servicePort must be between 1 and 65535"))
		}
		target, resolveErr := s.cluster.ResolveServiceForward(ctx, params.Namespace, params.Service, params.ServicePort)
		if resolveErr != nil {
			meta := errorContext{Verb: "get", Version: "v1", Resource: "services", Namespace: params.Namespace, Name: params.Service, Namespaced: boolPtr(true)}
			var actionErr *ResourceActionError
			if errors.As(resolveErr, &actionErr) {
				meta.Verb = actionErr.Verb
				meta.Group = actionErr.Group
				meta.Version = actionErr.Version
				meta.Resource = actionErr.Resource
				meta.Namespace = actionErr.Namespace
				meta.Name = actionErr.Name
			}
			return nil, kubeErrorWithContext(resolveErr, meta)
		}
		return target, nil
	case protocol.OpResourcePatch:
		var params patchParams
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := params.validate(); err != nil {
			return nil, invalidParams(err)
		}
		namespaced := params.isNamespaced()
		meta := errorContext{Verb: "patch", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced}
		if opErr := s.checkResourcePreconditions(ctx, params.resourceParams, params.ResourcePreconditions, meta); opErr != nil {
			return nil, opErr
		}
		result, patchErr := s.cluster.Patch(ctx, params.gvr(), params.Namespace, params.Name, namespaced, params.Patch)
		if patchErr != nil {
			return nil, kubeErrorWithContext(patchErr, meta)
		}
		return result.Object, nil
	case protocol.OpResourceDelete:
		var params struct {
			resourceParams
			ResourcePreconditions
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := params.validateResource(); err != nil || params.Name == "" || (params.isNamespaced() && params.Namespace == "") {
			if err != nil {
				return nil, invalidParams(err)
			}
			return nil, invalidParams(errors.New("name and namespaced resource namespace are required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: protocol.ErrCodeConfirmationRequired, err: errors.New("resource deletion requires confirm: true")}
		}
		namespaced := params.isNamespaced()
		meta := errorContext{Verb: "delete", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced}
		if opErr := s.checkResourcePreconditions(ctx, params.resourceParams, params.ResourcePreconditions, meta); opErr != nil {
			return nil, opErr
		}
		if deleteErr := s.cluster.Delete(ctx, params.gvr(), params.Namespace, params.Name, namespaced); deleteErr != nil {
			return nil, kubeErrorWithContext(deleteErr, meta)
		}
		return map[string]any{"deleted": true, "name": params.Name}, nil
	case protocol.OpResourceScale:
		var params scaleParams
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := params.validate(); err != nil {
			return nil, invalidParams(err)
		}
		namespaced := params.isNamespaced()
		meta := errorContext{Verb: "patch", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced}
		if opErr := s.checkResourcePreconditions(ctx, params.resourceParams, params.ResourcePreconditions, meta); opErr != nil {
			return nil, opErr
		}
		patch, _ := json.Marshal(map[string]any{"spec": map[string]int32{"replicas": params.Replicas}})
		result, patchErr := s.cluster.Patch(ctx, params.gvr(), params.Namespace, params.Name, namespaced, patch)
		if patchErr != nil {
			return nil, kubeErrorWithContext(patchErr, meta)
		}
		return result.Object, nil
	default:
		return nil, &operationError{code: protocol.ErrCodeUnknownOperation, err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
}

func (s *Server) checkResourcePreconditions(ctx context.Context, rp resourceParams, pre ResourcePreconditions, meta errorContext) *operationError {
	expectedUID := strings.TrimSpace(pre.UID)
	expectedRV := strings.TrimSpace(pre.ResourceVersion)
	if expectedUID == "" && expectedRV == "" {
		return nil
	}
	live, err := s.cluster.Get(ctx, rp.gvr(), rp.Namespace, rp.Name, rp.isNamespaced())
	if err != nil {
		getMeta := meta
		getMeta.Verb = "get"
		return kubeErrorWithContext(err, getMeta)
	}
	if expectedUID != "" && string(live.GetUID()) != expectedUID {
		return &operationError{code: protocol.ErrCodeIdentityMismatch, err: ErrManifestIdentityMismatch}
	}
	if expectedRV != "" && live.GetResourceVersion() != expectedRV {
		return &operationError{code: protocol.ErrCodeManifestConflict, err: fmt.Errorf("resource %s/%s changed since it was reviewed (resourceVersion mismatch)", rp.Namespace, rp.Name)}
	}
	return nil
}

type resourceParams struct {
	Group           string   `json:"group"`
	Version         string   `json:"version"`
	Resource        string   `json:"resource"`
	GVR             string   `json:"gvr"`
	Namespace       string   `json:"namespace"`
	Namespaced      *bool    `json:"namespaced"`
	Selector        string   `json:"selector"`
	FieldSelector   string   `json:"fieldSelector"`
	Name            string   `json:"name"`
	StreamID        string   `json:"streamID"`
	ResourceVersion string   `json:"resourceVersion"`
	Limit           int64    `json:"limit"`
	Continue        string   `json:"continue"`
	Columns         []string `json:"columns"`
	Compact         bool     `json:"compact"`
}

func decodeResourceListPageParams(raw json.RawMessage) (resourceParams, error) {
	params, err := decodeResourceParams(raw, false)
	if err != nil {
		return params, err
	}
	if params.Limit == 0 {
		params.Limit = defaultResourcePageLimit
	}
	if params.Limit < 1 || params.Limit > maxResourcePageLimit {
		return params, fmt.Errorf("limit must be between 1 and %d", maxResourcePageLimit)
	}
	if len(params.Continue) > 4096 {
		return params, errors.New("continue token is too long")
	}
	if len(params.Columns) > 32 {
		return params, errors.New("at most 32 projected columns are supported")
	}
	for _, column := range params.Columns {
		if err := validateProjectionPath(column); err != nil {
			return params, err
		}
	}
	return params, nil
}

func (p resourceParams) listQuery() ResourceListQuery {
	return ResourceListQuery{Selector: p.Selector, FieldSelector: p.FieldSelector, Limit: p.Limit, Continue: p.Continue, Columns: p.Columns}
}

func decodeResourceParams(raw json.RawMessage, nameRequired bool) (resourceParams, error) {
	var params resourceParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validateResource(); err != nil {
		return params, err
	}
	if nameRequired && params.Name == "" {
		return params, errors.New("name is required")
	}
	if nameRequired && params.isNamespaced() && params.Namespace == "" {
		return params, errors.New("namespace is required for a namespaced resource")
	}
	return params, nil
}

func isValidGVRSegment(value string) bool {
	if value == "" || value == "." || value == ".." || len(value) > 253 {
		return false
	}
	for i := 0; i < len(value); i++ {
		c := value[i]
		if c <= 0x20 || c >= 0x7f || c == '/' || c == '\\' {
			return false
		}
	}
	return true
}

func (p *resourceParams) validateResource() error {
	p.Group = strings.TrimSpace(p.Group)
	p.Version = strings.TrimSpace(p.Version)
	p.Resource = strings.TrimSpace(p.Resource)
	p.GVR = strings.TrimSpace(p.GVR)
	p.Namespace = strings.TrimSpace(p.Namespace)
	p.Name = strings.TrimSpace(p.Name)

	if p.GVR != "" {
		parts := strings.Split(p.GVR, "/")
		switch len(parts) {
		case 2:
			p.Group, p.Version, p.Resource = "", parts[0], parts[1]
		case 3:
			p.Group, p.Version, p.Resource = parts[0], parts[1], parts[2]
		default:
			return fmt.Errorf("invalid gvr %q; expected version/resource or group/version/resource", p.GVR)
		}
	}
	if p.Version == "" {
		p.Version = "v1"
	}
	if p.Resource == "" {
		return errors.New("resource is required (or provide gvr)")
	}
	if p.Group != "" && !isValidGVRSegment(p.Group) {
		return fmt.Errorf("invalid API group %q", p.Group)
	}
	if !isValidGVRSegment(p.Version) {
		return fmt.Errorf("invalid API version %q", p.Version)
	}
	if !isValidGVRSegment(p.Resource) {
		return fmt.Errorf("invalid resource name %q", p.Resource)
	}
	return nil
}

func (p resourceParams) isNamespaced() bool { return p.Namespaced == nil || *p.Namespaced }
func (p resourceParams) gvr() schema.GroupVersionResource {
	return schema.GroupVersionResource{Group: p.Group, Version: p.Version, Resource: p.Resource}
}
func (p resourceParams) gvrString() string {
	if p.Group == "" {
		return p.Version + "/" + p.Resource
	}
	return p.Group + "/" + p.Version + "/" + p.Resource
}

type patchParams struct {
	resourceParams
	ResourcePreconditions
	Patch json.RawMessage `json:"patch"`
}

func (p *patchParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	if p.Name == "" {
		return errors.New("name is required")
	}
	if p.isNamespaced() && p.Namespace == "" {
		return errors.New("namespace is required for a namespaced resource")
	}
	if !json.Valid(p.Patch) || len(p.Patch) == 0 {
		return errors.New("patch must be a JSON object")
	}
	var object map[string]any
	if err := json.Unmarshal(p.Patch, &object); err != nil || object == nil {
		return errors.New("patch must be a JSON object")
	}
	return nil
}

type scaleParams struct {
	resourceParams
	ResourcePreconditions
	Replicas int32 `json:"replicas"`
}

func (p *scaleParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	if p.Name == "" {
		return errors.New("name is required")
	}
	if p.isNamespaced() && p.Namespace == "" {
		return errors.New("namespace is required for a namespaced resource")
	}
	if p.Replicas < 0 || p.Replicas > maxScaleReplicas {
		return fmt.Errorf("replicas must be between 0 and %d", maxScaleReplicas)
	}
	return nil
}

type metricsParams struct {
	Version   string `json:"version"`
	Resource  string `json:"resource"`
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
}

func decodeMetricsQuery(raw json.RawMessage) (MetricsQuery, error) {
	var params metricsParams
	if err := decodeParams(raw, &params); err != nil {
		return MetricsQuery{}, err
	}
	params.Version = strings.TrimSpace(params.Version)
	if params.Version == "" {
		params.Version = "v1beta1"
	}
	if params.Version != "v1beta1" {
		return MetricsQuery{}, fmt.Errorf("unsupported metrics version %q (supported: v1beta1)", params.Version)
	}
	params.Resource = strings.TrimSpace(strings.ToLower(params.Resource))
	switch params.Resource {
	case "pods":
	case "nodes":
		if strings.TrimSpace(params.Namespace) != "" {
			return MetricsQuery{}, errors.New("namespace is not valid for node metrics")
		}
	default:
		return MetricsQuery{}, errors.New("resource must be pods or nodes")
	}
	return MetricsQuery{
		Version: params.Version, Resource: params.Resource,
		Namespace: strings.TrimSpace(params.Namespace), Name: strings.TrimSpace(params.Name),
	}, nil
}

type accessCheckParams struct {
	resourceParams
	Verb        string `json:"verb"`
	Subresource string `json:"subresource"`
}

func decodeAccessCheckParams(raw json.RawMessage) (accessCheckParams, error) {
	var params accessCheckParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validateResource(); err != nil {
		return params, err
	}
	params.Verb = strings.TrimSpace(params.Verb)
	if params.Verb == "" {
		return params, errors.New("verb is required")
	}
	return params, nil
}

func (p accessCheckParams) accessCheck() AccessCheck {
	return AccessCheck{
		Verb:        p.Verb,
		Group:       p.Group,
		Version:     p.Version,
		Resource:    p.Resource,
		Subresource: p.Subresource,
		Namespace:   p.Namespace,
		Name:        p.Name,
	}
}

func validateEffectiveRBACRequest(request *EffectiveRBACRequest) error {
	if request == nil {
		return errors.New("RBAC subject is required")
	}
	request.SubjectKind = strings.TrimSpace(request.SubjectKind)
	request.SubjectName = strings.TrimSpace(request.SubjectName)
	request.SubjectNamespace = strings.TrimSpace(request.SubjectNamespace)
	request.BindingNamespace = strings.TrimSpace(request.BindingNamespace)
	if request.SubjectName == "" {
		return errors.New("subjectName is required")
	}
	switch request.SubjectKind {
	case "User", "Group":
		if request.SubjectNamespace != "" {
			return errors.New("subjectNamespace is valid only for ServiceAccount")
		}
	case "ServiceAccount":
		if request.SubjectNamespace == "" {
			return errors.New("subjectNamespace is required for ServiceAccount")
		}
		if request.BindingNamespace != "" && request.BindingNamespace != request.SubjectNamespace {
			return errors.New("bindingNamespace must match the ServiceAccount namespace")
		}
	default:
		return errors.New("subjectKind must be User, Group, or ServiceAccount")
	}
	return nil
}

func validateProjectionPath(path string) error {
	path = strings.TrimSpace(path)
	if path == "" || len(path) > 256 {
		return errors.New("column path must be between 1 and 256 characters")
	}
	components := strings.Split(path, ".")
	if len(components) > 12 {
		return errors.New("column path is too deep")
	}
	for _, component := range components {
		if component == "" || len(component) > 128 {
			return errors.New("column path contains an invalid component")
		}
	}
	return nil
}
