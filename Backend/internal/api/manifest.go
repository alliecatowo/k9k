package api

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"reflect"
	"sort"
	"strconv"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"sigs.k8s.io/yaml"
)

const (
	maxManifestBatchDocuments = 100
	maxManifestDiffChanges    = 1_000
	maxManifestDiffValueBytes = 64 << 10
)

func (s *Server) handleManifestOps(ctx context.Context, request protocol.Request) (any, *operationError) {
	switch request.Operation {
	case protocol.OpManifestGet:
		params, err := decodeResourceParams(request.Params, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, manifestErr := s.cluster.Manifest(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
		if manifestErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(manifestErr, errorContext{
				Verb: "get", Group: params.Group, Version: params.Version, Resource: params.Resource,
				Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced,
			})
		}
		return result, nil
	case protocol.OpManifestDiff:
		params, err := decodeManifestApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		if params.Create {
			return nil, invalidParams(errors.New("manifest diff requires an existing selected resource"))
		}
		result, diffErr := s.diffManifest(ctx, params)
		if diffErr != nil {
			return nil, diffErr
		}
		return result, nil
	case protocol.OpManifestDiffImported:
		params, err := decodeManifestImportedDiffParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, diffErr := s.diffImportedManifest(ctx, params.Manifest)
		if diffErr != nil {
			return nil, diffErr
		}
		return result, nil
	case protocol.OpManifestApply:
		params, err := decodeManifestApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		preview, applyErr := s.cluster.ApplyManifest(ctx, params.request(true))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest validation failed", params.errorMeta("patch"))
		}
		previewDocument, documentErr := NewManifestDocument(preview, params.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		if !params.Confirm {
			return map[string]any{"validated": true, "applied": false, "manifest": previewDocument}, nil
		}
		applied, applyErr := s.cluster.ApplyManifest(ctx, params.request(false))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest apply failed", params.errorMeta("patch"))
		}
		appliedDocument, documentErr := NewManifestDocument(applied, params.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		return map[string]any{"validated": true, "applied": true, "manifest": appliedDocument}, nil
	case protocol.OpManifestApplyBatch:
		params, err := decodeManifestBatchApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		return s.applyManifestBatch(ctx, params.Items, params.Confirm)
	case protocol.OpManifestApplyMixed:
		params, err := decodeManifestMixedApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		items, resolveErr := s.resolveMixedManifestItems(ctx, params.Documents)
		if resolveErr != nil {
			var discoveryErr *manifestDiscoveryError
			if errors.As(resolveErr, &discoveryErr) {
				return nil, kubeErrorWithContext(discoveryErr, errorContext{Verb: "get", Resource: "discovery", Namespaced: boolPtr(false)})
			}
			return nil, invalidParams(resolveErr)
		}
		return s.applyManifestBatch(ctx, items, params.Confirm)
	case protocol.OpManifestDeleteBatch:
		params, err := decodeManifestBatchDeleteParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		return s.deleteManifestBatch(ctx, params.Items, params.Confirm)
	default:
		return nil, &operationError{code: protocol.ErrCodeUnknownOperation, err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
}

type manifestApplyParams struct {
	resourceParams
	ExpectedUID string `json:"expectedUID"`
	Kind        string `json:"kind"`
	Manifest    string `json:"manifest"`
	Confirm     bool   `json:"confirm"`
	Create      bool   `json:"create"`
}

func (p manifestApplyParams) errorMeta(verb string) errorContext {
	namespaced := p.isNamespaced()
	return errorContext{
		Verb: verb, Group: p.Group, Version: p.Version, Resource: p.Resource,
		Namespace: p.Namespace, Name: p.Name, Namespaced: &namespaced,
	}
}

type manifestBatchApplyParams struct {
	resourceParams
	Kind     string `json:"kind"`
	Manifest string `json:"manifest"`
	Confirm  bool   `json:"confirm"`
	Items    []manifestApplyParams
}

type manifestMixedApplyParams struct {
	Manifest  string   `json:"manifest"`
	Confirm   bool     `json:"confirm"`
	Documents []string `json:"-"`
}

type manifestBatchDeleteParams struct {
	Items   []ManifestIdentity `json:"items"`
	Confirm bool               `json:"confirm"`
}

type manifestImportedDiffParams struct {
	Manifest string `json:"manifest"`
}

type manifestDiscoveryError struct{ err error }

func (e *manifestDiscoveryError) Error() string {
	return "discover manifest resource types: " + e.err.Error()
}
func (e *manifestDiscoveryError) Unwrap() error { return e.err }

func decodeManifestMixedApplyParams(raw json.RawMessage) (manifestMixedApplyParams, error) {
	var params manifestMixedApplyParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	params.Manifest = strings.TrimSpace(params.Manifest)
	if params.Manifest == "" {
		return params, errors.New("manifest is required")
	}
	documents, err := parseManifestYAMLDocuments(params.Manifest)
	if err != nil {
		return params, err
	}
	if len(documents) > maxManifestBatchDocuments {
		return params, fmt.Errorf("manifest batch contains %d documents; maximum is %d", len(documents), maxManifestBatchDocuments)
	}
	params.Documents = documents
	return params, nil
}

func decodeManifestBatchDeleteParams(raw json.RawMessage) (manifestBatchDeleteParams, error) {
	var params manifestBatchDeleteParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if len(params.Items) == 0 {
		return params, errors.New("at least one manifest identity is required")
	}
	if len(params.Items) > maxManifestBatchDocuments {
		return params, fmt.Errorf("manifest batch contains %d documents; maximum is %d", len(params.Items), maxManifestBatchDocuments)
	}
	seen := make(map[string]struct{}, len(params.Items))
	for index, identity := range params.Items {
		identity.Group, identity.Version, identity.Resource = strings.TrimSpace(identity.Group), strings.TrimSpace(identity.Version), strings.TrimSpace(identity.Resource)
		identity.Namespace, identity.Name, identity.UID, identity.Kind = strings.TrimSpace(identity.Namespace), strings.TrimSpace(identity.Name), strings.TrimSpace(identity.UID), strings.TrimSpace(identity.Kind)
		if identity.Version == "" || identity.Resource == "" || identity.Name == "" || identity.UID == "" || identity.Kind == "" {
			return params, fmt.Errorf("manifest document %d has an incomplete identity", index+1)
		}
		if identity.Namespaced && identity.Namespace == "" {
			return params, fmt.Errorf("manifest document %d requires a namespace", index+1)
		}
		if !identity.Namespaced && identity.Namespace != "" {
			return params, fmt.Errorf("manifest document %d is cluster-scoped but includes a namespace", index+1)
		}
		key := identity.Group + "/" + identity.Version + "/" + identity.Resource + "|" + identity.Namespace + "|" + identity.Name
		if _, duplicate := seen[key]; duplicate {
			return params, fmt.Errorf("manifest document %d duplicates target %s", index+1, key)
		}
		seen[key] = struct{}{}
		params.Items[index] = identity
	}
	return params, nil
}

func decodeManifestImportedDiffParams(raw json.RawMessage) (manifestImportedDiffParams, error) {
	var params manifestImportedDiffParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	params.Manifest = strings.TrimSpace(params.Manifest)
	if params.Manifest == "" {
		return params, errors.New("manifest is required")
	}
	documents, err := parseManifestYAMLDocuments(params.Manifest)
	if err != nil {
		return params, err
	}
	if len(documents) != 1 {
		return params, errors.New("manifest diff from workspace requires exactly one YAML document")
	}
	params.Manifest = documents[0]
	return params, nil
}

func decodeManifestBatchApplyParams(raw json.RawMessage) (manifestBatchApplyParams, error) {
	var params manifestBatchApplyParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validate(); err != nil {
		return params, err
	}
	return params, nil
}

func (p *manifestBatchApplyParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	p.Kind = strings.TrimSpace(p.Kind)
	p.Manifest = strings.TrimSpace(p.Manifest)
	if p.Kind == "" {
		return errors.New("kind is required")
	}
	if p.Manifest == "" {
		return errors.New("manifest is required")
	}
	documents, err := parseManifestYAMLDocuments(p.Manifest)
	if err != nil {
		return err
	}
	if len(documents) > maxManifestBatchDocuments {
		return fmt.Errorf("manifest batch contains %d documents; maximum is %d", len(documents), maxManifestBatchDocuments)
	}
	seen := make(map[string]struct{}, len(documents))
	p.Items = make([]manifestApplyParams, 0, len(documents))
	for index, document := range documents {
		item := manifestApplyParams{
			resourceParams: p.resourceParams,
			Kind:           p.Kind,
			Manifest:       document,
			Create:         true,
		}
		if err := item.validate(); err != nil {
			return fmt.Errorf("manifest document %d: %w", index+1, err)
		}
		key := item.gvrString() + "|" + item.Namespace + "|" + item.Name
		if _, duplicate := seen[key]; duplicate {
			return fmt.Errorf("manifest document %d duplicates target %s", index+1, key)
		}
		seen[key] = struct{}{}
		p.Items = append(p.Items, item)
	}
	return nil
}

func (s *Server) resolveMixedManifestItems(ctx context.Context, documents []string) ([]manifestApplyParams, error) {
	discovery, err := s.cluster.Discovery(ctx)
	if err != nil {
		return nil, &manifestDiscoveryError{err: err}
	}
	types := make(map[string]ResourceType, len(discovery))
	for _, resourceType := range discovery {
		key := resourceTypeAPIVersion(resourceType) + "|" + resourceType.Kind
		if existing, found := types[key]; found && (existing.Group != resourceType.Group || existing.Version != resourceType.Version || existing.Resource != resourceType.Resource || existing.Namespaced != resourceType.Namespaced) {
			return nil, fmt.Errorf("discovery returned ambiguous resource type %s", key)
		}
		types[key] = resourceType
	}

	seen := make(map[string]struct{}, len(documents))
	items := make([]manifestApplyParams, 0, len(documents))
	for index, document := range documents {
		object, parseErr := parseManifestYAML(document)
		if parseErr != nil {
			return nil, fmt.Errorf("manifest document %d: %w", index+1, parseErr)
		}
		resourceType, found := types[object.GetAPIVersion()+"|"+object.GetKind()]
		if !found {
			return nil, fmt.Errorf("manifest document %d declares %s %s, which is not served by the active cluster", index+1, object.GetAPIVersion(), object.GetKind())
		}
		namespaced := resourceType.Namespaced
		item := manifestApplyParams{
			resourceParams: resourceParams{Group: resourceType.Group, Version: resourceType.Version, Resource: resourceType.Resource, Namespaced: &namespaced},
			Kind:           resourceType.Kind,
			Manifest:       document,
			Create:         true,
		}
		if err := item.validate(); err != nil {
			return nil, fmt.Errorf("manifest document %d: %w", index+1, err)
		}
		key := item.gvrString() + "|" + item.Namespace + "|" + item.Name
		if _, duplicate := seen[key]; duplicate {
			return nil, fmt.Errorf("manifest document %d duplicates target %s", index+1, key)
		}
		seen[key] = struct{}{}
		items = append(items, item)
	}
	return items, nil
}

func resourceTypeAPIVersion(resourceType ResourceType) string {
	if resourceType.Group == "" {
		return resourceType.Version
	}
	return resourceType.Group + "/" + resourceType.Version
}

func (s *Server) applyManifestBatch(ctx context.Context, items []manifestApplyParams, confirm bool) (any, *operationError) {
	previewDocuments := make([]ManifestDocument, 0, len(items))
	for _, item := range items {
		preview, applyErr := s.cluster.ApplyManifest(ctx, item.request(true))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest batch validation failed", item.errorMeta("patch"))
		}
		document, documentErr := NewManifestDocument(preview, item.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		previewDocuments = append(previewDocuments, document)
	}
	if !confirm {
		return map[string]any{"validated": true, "applied": false, "items": previewDocuments}, nil
	}
	// Check existence with lightweight Get instead of serializing full YAML via Manifest.
	created := make([]bool, len(items))
	for index, item := range items {
		_, getErr := s.cluster.Get(ctx, item.gvr(), item.Namespace, item.Name, item.isNamespaced())
		switch {
		case getErr == nil:
		case apierrors.IsNotFound(getErr):
			created[index] = true
		default:
			return nil, kubeErrorWithContext(getErr, item.errorMeta("get"))
		}
	}
	appliedDocuments := make([]ManifestImportItem, 0, len(items))
	for index, item := range items {
		applied, applyErr := s.cluster.ApplyManifest(ctx, item.request(false))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest batch apply failed", item.errorMeta("patch"))
		}
		document, documentErr := NewManifestDocument(applied, item.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		appliedDocuments = append(appliedDocuments, ManifestImportItem{ManifestDocument: document, Created: created[index]})
	}
	return map[string]any{"validated": true, "applied": true, "items": appliedDocuments}, nil
}

func (s *Server) deleteManifestBatch(ctx context.Context, items []ManifestIdentity, confirm bool) (any, *operationError) {
	for _, identity := range items {
		namespaced := identity.Namespaced
		meta := errorContext{
			Verb: "delete", Group: identity.Group, Version: identity.Version, Resource: identity.Resource,
			Namespace: identity.Namespace, Name: identity.Name, Namespaced: &namespaced,
		}
		access, accessErr := s.cluster.CheckAccess(ctx, AccessCheck{
			Verb: "delete", Group: identity.Group, Version: identity.Version, Resource: identity.Resource,
			Namespace: identity.Namespace, Name: identity.Name,
		})
		if accessErr != nil {
			return nil, kubeErrorWithContext(accessErr, errorContext{
				Verb: "create", Group: "authorization.k8s.io", Version: "v1",
				Resource: "selfsubjectaccessreviews", Namespaced: boolPtr(false),
			})
		}
		if !access.Allowed {
			reason := strings.TrimSpace(access.Reason)
			if reason == "" {
				reason = "Kubernetes did not authorize delete"
			}
			return nil, &operationError{
				code: protocol.ErrCodeForbidden,
				err:  fmt.Errorf("delete %s %s: %s", identity.Kind, identity.Name, reason),
				details: &ErrorDetails{
					Category:   protocol.ErrCategoryForbidden,
					StatusCode: 403,
					Verb:       "delete",
					Group:      identity.Group,
					Version:    identity.Version,
					Resource:   identity.Resource,
					Namespace:  identity.Namespace,
					Name:       identity.Name,
					Scope:      meta.scope(),
					Reason:     protocol.SanitizeErrorMessage(reason),
				},
			}
		}
		live, manifestErr := s.cluster.Manifest(ctx, schema.GroupVersionResource{Group: identity.Group, Version: identity.Version, Resource: identity.Resource}, identity.Namespace, identity.Name, identity.Namespaced)
		if manifestErr != nil {
			getMeta := meta
			getMeta.Verb = "get"
			return nil, kubeErrorWithContext(manifestErr, getMeta)
		}
		if live.Identity.UID == "" || live.Identity.UID != identity.UID || live.Identity.Kind != identity.Kind || live.Identity.Group != identity.Group || live.Identity.Version != identity.Version || live.Identity.Resource != identity.Resource || live.Identity.Namespaced != identity.Namespaced || live.Identity.Namespace != identity.Namespace || live.Identity.Name != identity.Name {
			return nil, manifestOperationError(ErrManifestIdentityMismatch, "manifest identity changed before deletion", meta)
		}
	}
	if !confirm {
		return ManifestBatchDeleteResult{Validated: true, Deleted: false, Items: items}, nil
	}
	for _, identity := range items {
		namespaced := identity.Namespaced
		meta := errorContext{
			Verb: "delete", Group: identity.Group, Version: identity.Version, Resource: identity.Resource,
			Namespace: identity.Namespace, Name: identity.Name, Namespaced: &namespaced,
		}
		if deleteErr := s.cluster.DeleteManifest(ctx, identity); deleteErr != nil {
			return nil, manifestOperationError(deleteErr, "manifest batch deletion failed; earlier documents may already be deleted", meta)
		}
	}
	return ManifestBatchDeleteResult{Validated: true, Deleted: true, Items: items}, nil
}

func (s *Server) diffImportedManifest(ctx context.Context, source string) (ManifestDiffResult, *operationError) {
	documents, parseErr := parseManifestYAMLDocuments(source)
	if parseErr != nil {
		return ManifestDiffResult{}, invalidParams(parseErr)
	}
	items, resolveErr := s.resolveMixedManifestItems(ctx, documents)
	if resolveErr != nil {
		var discoveryErr *manifestDiscoveryError
		if errors.As(resolveErr, &discoveryErr) {
			return ManifestDiffResult{}, kubeErrorWithContext(discoveryErr, errorContext{Verb: "get", Resource: "discovery", Namespaced: boolPtr(false)})
		}
		return ManifestDiffResult{}, invalidParams(resolveErr)
	}
	if len(items) != 1 {
		return ManifestDiffResult{}, invalidParams(errors.New("manifest diff from workspace requires exactly one YAML document"))
	}
	params := items[0]
	live, manifestErr := s.cluster.Manifest(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
	if manifestErr != nil {
		return ManifestDiffResult{}, kubeErrorWithContext(manifestErr, params.errorMeta("get"))
	}
	if live.Identity.UID == "" {
		return ManifestDiffResult{}, manifestOperationError(ErrManifestIdentityMismatch, "live manifest has no UID", params.errorMeta("get"))
	}
	params.Create = false
	params.ExpectedUID = live.Identity.UID
	return s.diffManifest(ctx, params)
}

func (s *Server) diffManifest(ctx context.Context, params manifestApplyParams) (ManifestDiffResult, *operationError) {
	live, manifestErr := s.cluster.Manifest(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
	if manifestErr != nil {
		return ManifestDiffResult{}, kubeErrorWithContext(manifestErr, params.errorMeta("get"))
	}
	if live.Identity.UID == "" || live.Identity.UID != params.ExpectedUID {
		return ManifestDiffResult{}, manifestOperationError(ErrManifestIdentityMismatch, "manifest identity changed before comparison", params.errorMeta("get"))
	}
	previewObject, applyErr := s.cluster.ApplyManifest(ctx, params.request(true))
	if applyErr != nil {
		return ManifestDiffResult{}, manifestOperationError(applyErr, "manifest diff preview failed", params.errorMeta("patch"))
	}
	preview, documentErr := NewManifestDocument(previewObject, params.identity())
	if documentErr != nil {
		return ManifestDiffResult{}, kubeError(documentErr)
	}
	changes, truncated := manifestDocumentChanges(live.YAML, preview.YAML)
	return ManifestDiffResult{
		Identity: live.Identity,
		Live:     live, Preview: preview,
		Diff:    unifiedManifestDiff(live.YAML, preview.YAML),
		Changes: changes, Changed: len(changes) > 0, Truncated: truncated,
	}, nil
}

func manifestDiffPathChild(parent, key string) string {
	if strings.ContainsAny(key, ".[] \t\r\n\"") {
		return parent + "[" + strconv.Quote(key) + "]"
	}
	return parent + "." + key
}

func manifestDocumentChanges(liveYAML, previewYAML string) ([]ManifestDiffChange, bool) {
	live, liveErr := parseManifestYAML(liveYAML)
	preview, previewErr := parseManifestYAML(previewYAML)
	if liveErr != nil || previewErr != nil {
		return []ManifestDiffChange{{Path: "$", Operation: "replace", Live: boundManifestDiffText(liveYAML), Preview: boundManifestDiffText(previewYAML)}}, false
	}
	changes := make([]ManifestDiffChange, 0)
	truncated := false
	var visit func(string, any, bool, any, bool)
	appendChange := func(change ManifestDiffChange) {
		if len(changes) >= maxManifestDiffChanges {
			truncated = true
			return
		}
		changes = append(changes, change)
	}
	visit = func(path string, before any, beforeOK bool, after any, afterOK bool) {
		if truncated {
			return
		}
		if !beforeOK {
			appendChange(ManifestDiffChange{Path: path, Operation: "add", Preview: manifestDiffValue(after)})
			return
		}
		if !afterOK {
			appendChange(ManifestDiffChange{Path: path, Operation: "remove", Live: manifestDiffValue(before)})
			return
		}
		beforeMap, beforeIsMap := before.(map[string]any)
		afterMap, afterIsMap := after.(map[string]any)
		if beforeIsMap && afterIsMap {
			keys := make(map[string]struct{}, len(beforeMap)+len(afterMap))
			for key := range beforeMap {
				keys[key] = struct{}{}
			}
			for key := range afterMap {
				keys[key] = struct{}{}
			}
			ordered := make([]string, 0, len(keys))
			for key := range keys {
				ordered = append(ordered, key)
			}
			sort.Strings(ordered)
			for _, key := range ordered {
				visit(manifestDiffPathChild(path, key), beforeMap[key], mapContains(beforeMap, key), afterMap[key], mapContains(afterMap, key))
			}
			return
		}
		if !reflect.DeepEqual(before, after) {
			appendChange(ManifestDiffChange{Path: path, Operation: "replace", Live: manifestDiffValue(before), Preview: manifestDiffValue(after)})
		}
	}
	visit("$", live.Object, true, preview.Object, true)
	return changes, truncated
}

func mapContains(values map[string]any, key string) bool { _, ok := values[key]; return ok }

func manifestDiffValue(value any) string {
	encoded, err := json.Marshal(value)
	if err != nil {
		return boundManifestDiffText(fmt.Sprint(value))
	}
	return boundManifestDiffText(string(encoded))
}

func boundManifestDiffText(value string) string {
	if len(value) <= maxManifestDiffValueBytes {
		return value
	}
	return value[:maxManifestDiffValueBytes] + "…(truncated)"
}

func unifiedManifestDiff(liveYAML, previewYAML string) string {
	if liveYAML == previewYAML {
		return ""
	}
	before := manifestLines(liveYAML)
	after := manifestLines(previewYAML)
	if len(before)*len(after) > 4_000_000 {
		return "--- Live\n+++ Server-side apply preview\n@@ manifest differs; see structured changes @@\n"
	}
	result := []string{"--- Live", "+++ Server-side apply preview", fmt.Sprintf("@@ -1,%d +1,%d @@", len(before), len(after))}
	result = append(result, lcsUnifiedLines(before, after)...)
	return strings.Join(result, "\n") + "\n"
}

func manifestLines(value string) []string {
	trimmed := strings.TrimSuffix(value, "\n")
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "\n")
}

func lcsUnifiedLines(before, after []string) []string {
	dp := make([][]int, len(before)+1)
	for index := range dp {
		dp[index] = make([]int, len(after)+1)
	}
	for left := len(before) - 1; left >= 0; left-- {
		for right := len(after) - 1; right >= 0; right-- {
			if before[left] == after[right] {
				dp[left][right] = dp[left+1][right+1] + 1
			} else if dp[left+1][right] >= dp[left][right+1] {
				dp[left][right] = dp[left+1][right]
			} else {
				dp[left][right] = dp[left][right+1]
			}
		}
	}
	result := make([]string, 0, len(before)+len(after))
	for left, right := 0, 0; left < len(before) || right < len(after); {
		switch {
		case left < len(before) && right < len(after) && before[left] == after[right]:
			result = append(result, " "+before[left])
			left++
			right++
		case right < len(after) && (left == len(before) || dp[left][right+1] > dp[left+1][right]):
			result = append(result, "+"+after[right])
			right++
		default:
			result = append(result, "-"+before[left])
			left++
		}
	}
	return result
}

func decodeManifestApplyParams(raw json.RawMessage) (manifestApplyParams, error) {
	var params manifestApplyParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validate(); err != nil {
		return params, err
	}
	return params, nil
}

func (p manifestApplyParams) identity() ManifestIdentity {
	return ManifestIdentity{
		Group: p.Group, Version: p.Version, Resource: p.Resource, Namespaced: p.isNamespaced(),
		Namespace: p.Namespace, Name: p.Name, UID: p.ExpectedUID, Kind: p.Kind,
	}
}

func (p manifestApplyParams) request(dryRun bool) ManifestApplyRequest {
	return ManifestApplyRequest{Identity: p.identity(), Object: p.object(), DryRun: dryRun, Create: p.Create}
}

func (p *manifestApplyParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	p.ExpectedUID = strings.TrimSpace(p.ExpectedUID)
	p.Kind = strings.TrimSpace(p.Kind)
	p.Manifest = strings.TrimSpace(p.Manifest)
	if p.Manifest == "" {
		return errors.New("manifest is required")
	}
	object, err := parseManifestYAML(p.Manifest)
	if err != nil {
		return err
	}
	if p.Create {
		if p.ExpectedUID != "" {
			return errors.New("create manifest must not include expectedUID")
		}
		p.Name = object.GetName()
		if p.isNamespaced() {
			p.Namespace = object.GetNamespace()
		}
	} else if p.Name == "" || p.ExpectedUID == "" {
		return errors.New("name and expectedUID are required when updating an existing manifest")
	}
	if p.Kind == "" {
		return errors.New("kind is required")
	}
	if p.isNamespaced() && p.Namespace == "" {
		return errors.New("namespace is required for a namespaced resource")
	}
	if object.GetAPIVersion() != p.gvr().GroupVersion().String() || object.GetKind() != p.Kind {
		return fmt.Errorf("manifest apiVersion and kind must remain %s and %s", p.gvr().GroupVersion().String(), p.Kind)
	}
	if object.GetName() != p.Name {
		return fmt.Errorf("manifest metadata.name must remain %q", p.Name)
	}
	if p.isNamespaced() && object.GetNamespace() != p.Namespace {
		return fmt.Errorf("manifest metadata.namespace must remain %q", p.Namespace)
	}
	if !p.isNamespaced() && object.GetNamespace() != "" {
		return errors.New("manifest metadata.namespace must be empty for a cluster-scoped resource")
	}
	if uid := string(object.GetUID()); uid != "" && uid != p.ExpectedUID {
		return errors.New("manifest metadata.uid does not match expectedUID")
	}
	for _, field := range []string{"resourceVersion", "managedFields", "creationTimestamp", "generation", "selfLink", "deletionTimestamp", "deletionGracePeriodSeconds"} {
		if _, found, _ := unstructured.NestedFieldNoCopy(object.Object, "metadata", field); found {
			return fmt.Errorf("manifest metadata.%s is server-managed and must be omitted", field)
		}
	}
	if _, found, _ := unstructured.NestedFieldNoCopy(object.Object, "status"); found {
		return errors.New("manifest status is server-managed and must be omitted")
	}
	return nil
}

func (p manifestApplyParams) object() *unstructured.Unstructured {
	object, _ := parseManifestYAML(p.Manifest)
	return object
}

func parseManifestYAML(source string) (*unstructured.Unstructured, error) {
	var object map[string]any
	if err := yaml.UnmarshalStrict([]byte(source), &object); err != nil {
		return nil, fmt.Errorf("invalid manifest YAML: %w", err)
	}
	if object == nil {
		return nil, errors.New("manifest must be a YAML object")
	}
	result := &unstructured.Unstructured{Object: object}
	if result.GetAPIVersion() == "" || result.GetKind() == "" {
		return nil, errors.New("manifest apiVersion and kind are required")
	}
	if result.GetName() == "" {
		return nil, errors.New("manifest metadata.name is required")
	}
	return result, nil
}

func isCommentOrBlankYAML(doc string) bool {
	for _, line := range strings.Split(doc, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed != "" && !strings.HasPrefix(trimmed, "#") && trimmed != "---" && trimmed != "..." {
			return false
		}
	}
	return true
}

func parseManifestYAMLDocuments(source string) ([]string, error) {
	reader := utilyaml.NewYAMLReader(bufio.NewReader(strings.NewReader(source)))
	documents := make([]string, 0, 1)
	for {
		document, err := reader.Read()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("read manifest documents: %w", err)
		}
		trimmed := strings.TrimSpace(string(document))
		if trimmed == "" || isCommentOrBlankYAML(trimmed) {
			continue
		}
		if _, err := parseManifestYAML(trimmed); err != nil {
			return nil, err
		}
		documents = append(documents, trimmed+"\n")
	}
	if len(documents) == 0 {
		return nil, errors.New("manifest must contain at least one YAML object")
	}
	return documents, nil
}

func NewManifestDocument(object *unstructured.Unstructured, identity ManifestIdentity) (ManifestDocument, error) {
	if object == nil {
		return ManifestDocument{}, errors.New("Kubernetes returned an empty manifest")
	}
	editable := canonicalEditableObject(object)
	encoded, err := yaml.Marshal(editable.Object)
	if err != nil {
		return ManifestDocument{}, fmt.Errorf("marshal canonical manifest YAML: %w", err)
	}
	identity.Kind = object.GetKind()
	if identity.UID == "" {
		identity.UID = string(object.GetUID())
	}
	return ManifestDocument{Identity: identity, YAML: string(encoded)}, nil
}

func canonicalEditableObject(object *unstructured.Unstructured) *unstructured.Unstructured {
	editable := object.DeepCopy()
	unstructured.RemoveNestedField(editable.Object, "status")
	for _, field := range []string{"uid", "resourceVersion", "managedFields", "creationTimestamp", "generation", "selfLink", "deletionTimestamp", "deletionGracePeriodSeconds"} {
		unstructured.RemoveNestedField(editable.Object, "metadata", field)
	}
	return editable
}

func manifestOperationError(err error, fallback string, meta errorContext) *operationError {
	details := classifyKubeError(err, meta)
	wrapped := sanitizedError{err: fmt.Errorf("%s: %w", fallback, err)}
	switch {
	case apierrors.IsForbidden(err):
		return &operationError{code: protocol.ErrCodeForbidden, err: wrapped, details: details}
	case apierrors.IsUnauthorized(err),
		apierrors.IsNotFound(err),
		apierrors.IsTimeout(err),
		apierrors.IsServerTimeout(err),
		apierrors.IsServiceUnavailable(err),
		apierrors.IsTooManyRequests(err),
		apierrors.IsInternalError(err):
		return &operationError{code: protocol.ErrCodeKubernetesError, err: wrapped, details: details}
	case apierrors.IsConflict(err), apierrors.IsAlreadyExists(err):
		return &operationError{code: protocol.ErrCodeManifestConflict, err: wrapped, details: details}
	case errors.Is(err, ErrManifestIdentityMismatch):
		return &operationError{code: protocol.ErrCodeIdentityMismatch, err: err, details: details}
	case details != nil && details.Category == protocol.ErrCategoryUnreachable:
		return &operationError{code: protocol.ErrCodeKubernetesError, err: wrapped, details: details}
	default:
		return &operationError{code: protocol.ErrCodeManifestValidationFailed, err: wrapped, details: details}
	}
}
