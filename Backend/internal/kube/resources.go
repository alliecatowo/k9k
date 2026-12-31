package kube

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"time"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/discovery"
	"k8s.io/client-go/rest"
)

type schemaResource = schema.GroupVersionResource

const discoveryTimeout = 30 * time.Second

func (c *Cluster) Namespaces(ctx context.Context) ([]string, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return nil, api.ErrNoActiveContext
	}
	list, err := typed.CoreV1().Namespaces().List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	items := make([]string, 0, len(list.Items))
	for _, item := range list.Items {
		items = append(items, item.Name)
	}
	sort.Strings(items)
	return items, nil
}

func (c *Cluster) Discovery(ctx context.Context) ([]api.ResourceType, error) {
	result, err := c.DiscoveryWithWarnings(ctx)
	if err != nil {
		return nil, err
	}
	return result.Resources, nil
}

func (c *Cluster) DiscoveryWithWarnings(ctx context.Context) (api.DiscoveryResult, error) {
	c.mu.RLock()
	disc := c.discovery
	var restConfig *rest.Config
	if c.rest != nil {
		restConfig = rest.CopyConfig(c.rest)
	}
	c.mu.RUnlock()
	if disc == nil {
		return api.DiscoveryResult{}, api.ErrNoActiveContext
	}

	// Build a context- and timeout-bounded discovery client when a restConfig
	// is available so a hung aggregated APIService cannot stall shutdown.
	activeDisc := disc
	if restConfig != nil {
		restConfig.Timeout = discoveryTimeout
		prevWrap := restConfig.WrapTransport
		restConfig.WrapTransport = func(rt http.RoundTripper) http.RoundTripper {
			if prevWrap != nil {
				rt = prevWrap(rt)
			}
			return contextRoundTripper{ctx: ctx, base: rt}
		}
		if bounded, err := discovery.NewDiscoveryClientForConfig(restConfig); err == nil {
			activeDisc = bounded
		}
	}

	warnings := []string{}
	lists, err := activeDisc.ServerPreferredResources()
	if err != nil {
		if !discovery.IsGroupDiscoveryFailedError(err) {
			return api.DiscoveryResult{}, err
		}
		var groupErr *discovery.ErrGroupDiscoveryFailed
		if errors.As(err, &groupErr) {
			gvs := make([]schema.GroupVersion, 0, len(groupErr.Groups))
			for gv := range groupErr.Groups {
				gvs = append(gvs, gv)
			}
			sort.Slice(gvs, func(i, j int) bool { return gvs[i].String() < gvs[j].String() })
			for _, gv := range gvs {
				msg := protocol.SanitizeErrorMessage(fmt.Sprintf("Could not discover API group %s: %v", gv.String(), groupErr.Groups[gv]))
				warnings = append(warnings, msg)
			}
		}
	}
	seen := map[string]bool{}
	result := []api.ResourceType{}
	for _, list := range lists {
		groupVersion, parseErr := schema.ParseGroupVersion(list.GroupVersion)
		if parseErr != nil {
			continue
		}
		for _, resource := range list.APIResources {
			if strings.Contains(resource.Name, "/") {
				continue
			}
			key := list.GroupVersion + "/" + resource.Name
			if seen[key] {
				continue
			}
			seen[key] = true
			result = append(result, api.ResourceType{Group: groupVersion.Group, Version: groupVersion.Version, Resource: resource.Name, Kind: resource.Kind, Namespaced: resource.Namespaced, ShortNames: resource.ShortNames})
		}
	}
	sort.Slice(result, func(i, j int) bool {
		if result[i].Kind != result[j].Kind {
			return result[i].Kind < result[j].Kind
		}
		if result[i].Group != result[j].Group {
			return result[i].Group < result[j].Group
		}
		if result[i].Version != result[j].Version {
			return result[i].Version < result[j].Version
		}
		return result[i].Resource < result[j].Resource
	})
	return api.DiscoveryResult{Resources: result, Warnings: warnings}, nil
}

func (c *Cluster) List(ctx context.Context, gvr schema.GroupVersionResource, namespace string, namespaced bool, selector, fieldSelector string) ([]api.ResourceSummary, error) {
	resource, err := c.resource(gvr, namespace, namespaced)
	if err != nil {
		return nil, err
	}
	list, err := resource.List(ctx, metav1.ListOptions{LabelSelector: selector, FieldSelector: fieldSelector})
	if err != nil {
		return nil, err
	}
	result := make([]api.ResourceSummary, 0, len(list.Items))
	for i := range list.Items {
		result = append(result, Summarize(&list.Items[i]))
	}
	return result, nil
}

func (c *Cluster) ListPage(ctx context.Context, gvr schema.GroupVersionResource, namespace string, namespaced bool, query api.ResourceListQuery) (api.ResourceListPage, error) {
	resource, err := c.resource(gvr, namespace, namespaced)
	if err != nil {
		return api.ResourceListPage{}, err
	}
	list, err := resource.List(ctx, metav1.ListOptions{
		LabelSelector: query.Selector, FieldSelector: query.FieldSelector,
		Limit: query.Limit, Continue: query.Continue,
	})
	if err != nil {
		return api.ResourceListPage{}, err
	}
	page := api.ResourceListPage{
		Items: make([]api.ResourceSummary, 0, len(list.Items)), ResourceVersion: list.GetResourceVersion(), Continue: list.GetContinue(),
		RemainingItemCount: list.GetRemainingItemCount(),
	}
	for i := range list.Items {
		summary := Summarize(&list.Items[i])
		summary.ResourceVersion = list.Items[i].GetResourceVersion()
		if !query.IncludeRaw {
			summary.Raw = nil
		}
		if len(query.Columns) > 0 {
			summary.Columns = make(map[string]string, len(query.Columns))
			for _, path := range query.Columns {
				if value := api.ProjectedValue(list.Items[i].Object, path); value != "" {
					summary.Columns[path] = value
				}
			}
		}
		page.Items = append(page.Items, summary)
	}
	return page, nil
}

func (c *Cluster) Get(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool) (*unstructured.Unstructured, error) {
	resource, err := c.resource(gvr, namespace, namespaced)
	if err != nil {
		return nil, err
	}
	return resource.Get(ctx, name, metav1.GetOptions{})
}

func (c *Cluster) Watch(ctx context.Context, gvr schema.GroupVersionResource, namespace string, namespaced bool, selector, fieldSelector, resourceVersion string) (watch.Interface, error) {
	resource, err := c.resource(gvr, namespace, namespaced)
	if err != nil {
		return nil, err
	}
	return resource.Watch(ctx, metav1.ListOptions{LabelSelector: selector, FieldSelector: fieldSelector, ResourceVersion: resourceVersion, AllowWatchBookmarks: true})
}

func (c *Cluster) Delete(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool) error {
	resource, err := c.resource(gvr, namespace, namespaced)
	if err != nil {
		return err
	}
	return resource.Delete(ctx, name, metav1.DeleteOptions{})
}

// DeleteManifest supplies Kubernetes' UID precondition to close the delete/recreate race.
func (c *Cluster) DeleteManifest(ctx context.Context, identity api.ManifestIdentity) error {
	if identity.UID == "" {
		return api.ErrManifestIdentityMismatch
	}
	resource, err := c.resource(schema.GroupVersionResource{Group: identity.Group, Version: identity.Version, Resource: identity.Resource}, identity.Namespace, identity.Namespaced)
	if err != nil {
		return err
	}
	uid := types.UID(identity.UID)
	return resource.Delete(ctx, identity.Name, metav1.DeleteOptions{Preconditions: &metav1.Preconditions{UID: &uid}})
}

func (c *Cluster) Patch(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool, patch []byte) (*unstructured.Unstructured, error) {
	resource, err := c.resource(gvr, namespace, namespaced)
	if err != nil {
		return nil, err
	}
	return resource.Patch(ctx, name, types.MergePatchType, patch, metav1.PatchOptions{})
}

func (c *Cluster) Manifest(ctx context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool) (api.ManifestDocument, error) {
	object, err := c.Get(ctx, gvr, namespace, name, namespaced)
	if err != nil {
		return api.ManifestDocument{}, err
	}
	return api.NewManifestDocument(object, api.ManifestIdentity{
		Group: gvr.Group, Version: gvr.Version, Resource: gvr.Resource, Namespaced: namespaced,
		Namespace: namespace, Name: name, UID: string(object.GetUID()), Kind: object.GetKind(),
	})
}

func (c *Cluster) ApplyManifest(ctx context.Context, request api.ManifestApplyRequest) (*unstructured.Unstructured, error) {
	identity := request.Identity
	gvr := schema.GroupVersionResource{Group: identity.Group, Version: identity.Version, Resource: identity.Resource}
	resource, err := c.resource(gvr, identity.Namespace, identity.Namespaced)
	if err != nil {
		return nil, err
	}
	if !request.Create {
		current, err := resource.Get(ctx, identity.Name, metav1.GetOptions{})
		if err != nil {
			return nil, err
		}
		if string(current.GetUID()) != identity.UID || current.GetKind() != identity.Kind || current.GetAPIVersion() != gvr.GroupVersion().String() {
			return nil, api.ErrManifestIdentityMismatch
		}
	}
	options := metav1.ApplyOptions{FieldManager: "k9k"}
	if request.DryRun {
		options.DryRun = []string{metav1.DryRunAll}
	}
	return resource.Apply(ctx, identity.Name, request.Object, options)
}

// Summarize delegates to the single canonical api.Summarize implementation so
// snapshots and watch projections always agree on status and age.
func Summarize(item *unstructured.Unstructured) api.ResourceSummary {
	return api.Summarize(item)
}
