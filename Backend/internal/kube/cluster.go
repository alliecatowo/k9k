package kube

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	appsv1 "k8s.io/api/apps/v1"
	authorizationv1 "k8s.io/api/authorization/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/rand"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/discovery"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
	"k8s.io/client-go/tools/portforward"
	"k8s.io/client-go/tools/remotecommand"
	"k8s.io/client-go/transport/spdy"
	metricsv1beta1 "k8s.io/metrics/pkg/apis/metrics/v1beta1"
	metricsclient "k8s.io/metrics/pkg/client/clientset/versioned/typed/metrics/v1beta1"
)

const maxManualCronJobNamePrefix = 42

// Cluster centralizes client-go semantics; Swift never parses kubeconfig or speaks to the API server.
type Cluster struct {
	mu        sync.RWMutex
	context   string
	source    string
	rules     *clientcmd.ClientConfigLoadingRules
	config    clientcmd.ClientConfig
	rest      *rest.Config
	dynamic   dynamic.Interface
	typed     kubernetes.Interface
	discovery discovery.DiscoveryInterface
	metrics   metricsclient.MetricsV1beta1Interface
}

func New() (*Cluster, error) {
	rules, source := defaultLoadingRules()
	c := &Cluster{rules: rules, source: source}
	// A missing/invalid current context must not prevent the GUI from opening:
	// kubeconfig.status and context.list remain usable so the user can select
	// a valid context or reload kubeconfig later.
	_ = c.reload("")
	return c, nil
}

func (c *Cluster) reload(selected string) error {
	overrides := &clientcmd.ConfigOverrides{CurrentContext: selected}
	config := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(cloneLoadingRules(c.rules), overrides)
	raw, rawErr := config.RawConfig()
	if rawErr == nil {
		effectiveContext := strings.TrimSpace(selected)
		if effectiveContext == "" {
			effectiveContext = strings.TrimSpace(raw.CurrentContext)
		}
		if effectiveContext != "" {
			structural := contextStructuralDiagnostics(&raw, effectiveContext)
			if hasErrorDiagnostic(structural) {
				if c.config == nil {
					c.config, c.context = config, ""
				}
				return fmt.Errorf("%w: %s", api.ErrContextInvalid, joinErrorDiagnosticMessages(structural))
			}
			if isDisposableOnlyMode() {
				if dispErr := validateDisposableClientConfig(&raw, effectiveContext, nil); dispErr != nil {
					if c.config == nil {
						c.config, c.context = config, ""
					}
					return dispErr
				}
			}
		}
	}
	restConfig, err := config.ClientConfig()
	if err != nil {
		// Keep the first deferred config so context.list still works when K9k
		// starts without a usable current context.  Once a working client exists,
		// a failed context selection must leave every live client and the displayed
		// active context untouched.
		if c.config == nil {
			c.config, c.context = config, ""
		}
		sanitized := redactSensitiveDiagnosticText(err.Error())
		if selected != "" {
			if sanitized == "" {
				return api.ErrContextInvalid
			}
			return fmt.Errorf("%w: %s", api.ErrContextInvalid, sanitized)
		}
		if sanitized != "" {
			return errors.New(sanitized)
		}
		return err
	}
	if isDisposableOnlyMode() {
		if rawErr != nil {
			if c.config == nil {
				c.config, c.context = config, ""
			}
			return fmt.Errorf("%w: %s", api.ErrContextInvalid, redactSensitiveDiagnosticText(rawErr.Error()))
		}
		if dispErr := validateDisposableClientConfig(&raw, selected, restConfig); dispErr != nil {
			if c.config == nil {
				c.config, c.context = config, ""
			}
			return dispErr
		}
	}
	dyn, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return err
	}
	typed, err := kubernetes.NewForConfig(restConfig)
	if err != nil {
		return err
	}
	disc, err := discovery.NewDiscoveryClientForConfig(restConfig)
	if err != nil {
		return err
	}
	metricClient, err := metricsclient.NewForConfig(restConfig)
	if err != nil {
		return err
	}
	// Do not publish a partial replacement.  In particular, a kubeconfig
	// context with an invalid cluster/auth reference must not make the UI show
	// that context while requests still use clients for the previous cluster.
	c.config, c.context = config, selected
	c.rest, c.dynamic, c.typed, c.discovery, c.metrics = restConfig, dyn, typed, disc, metricClient
	return nil
}

func (c *Cluster) Contexts() ([]api.Context, error) {
	c.mu.RLock()
	rules := cloneLoadingRules(c.rules)
	config := c.config
	selected := c.context
	c.mu.RUnlock()
	raw, err := loadRawKubeconfig(rules, config, selected)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, api.ErrKubeconfigMissing) {
			return []api.Context{}, nil
		}
		return nil, fmt.Errorf("%w: %s", api.ErrKubeconfigInvalid, redactSensitiveDiagnosticText(err.Error()))
	}
	active := raw.CurrentContext
	if selected != "" {
		active = selected
	}
	result := make([]api.Context, 0, len(raw.Contexts))
	for name, value := range raw.Contexts {
		if value == nil {
			// A malformed context should not make the settings UI crash. The
			// inspection operation reports its structural diagnostic in detail.
			result = append(result, api.Context{Name: name, Active: name == active})
			continue
		}
		result = append(result, api.Context{Name: name, Cluster: value.Cluster, User: value.AuthInfo, Namespace: value.Namespace, Active: name == active})
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Name < result[j].Name })
	return result, nil
}

// InspectContext returns only the names and integrity of a context's
// kubeconfig relationships. It never reads Cluster or AuthInfo fields, so a
// graphical inspector cannot disclose endpoints, TLS material, tokens, exec
// authentication configuration, or credentials.
func (c *Cluster) InspectContext(name string) (api.KubeconfigContextInspection, error) {
	c.mu.RLock()
	rules := cloneLoadingRules(c.rules)
	config := c.config
	selected := c.context
	c.mu.RUnlock()

	inspection := api.KubeconfigContextInspection{Diagnostics: []api.KubeconfigDiagnostic{}}
	if config == nil && rules == nil {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("kubeconfig_unavailable", "error", "K9k could not load kubeconfig relationships."))
		return inspection, nil
	}
	raw, err := loadRawKubeconfig(rules, config, selected)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, api.ErrKubeconfigMissing) {
			inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("kubeconfig_missing", "error", "No kubeconfig file was found at the configured location."))
			return inspection, nil
		}
		return inspection, fmt.Errorf("%w: %s", api.ErrKubeconfigInvalid, redactSensitiveDiagnosticText(err.Error()))
	}

	active := raw.CurrentContext
	if selected != "" {
		active = selected
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = active
	}
	if name == "" {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("active_context_missing", "warning", "No active kubeconfig context is selected."))
		return inspection, nil
	}

	contextValue, exists := raw.Contexts[name]
	if !exists || contextValue == nil {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("context_reference_missing", "error", fmt.Sprintf("Context %q is not defined in kubeconfig.", name)))
		return inspection, nil
	}
	inspection.Context = &api.Context{Name: name, Cluster: contextValue.Cluster, User: contextValue.AuthInfo, Namespace: contextValue.Namespace, Active: name == active}
	inspection.Cluster = kubeconfigReference(raw.Contexts, raw.Clusters, contextValue.Cluster, func(context *clientcmdapi.Context) string { return context.Cluster })
	inspection.AuthInfo = kubeconfigReference(raw.Contexts, raw.AuthInfos, contextValue.AuthInfo, func(context *clientcmdapi.Context) string { return context.AuthInfo })

	if inspection.Cluster.Name == "" {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("cluster_reference_empty", "error", fmt.Sprintf("Context %q has no cluster reference.", name)))
	} else if !inspection.Cluster.Exists {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("cluster_reference_missing", "error", fmt.Sprintf("Context %q references missing cluster %q.", name, inspection.Cluster.Name)))
	} else if clusterEntry := raw.Clusters[inspection.Cluster.Name]; clusterEntry != nil && strings.TrimSpace(clusterEntry.Server) == "" {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("cluster_server_empty", "error", fmt.Sprintf("Cluster %q referenced by context %q has no server endpoint configured.", inspection.Cluster.Name, name)))
	}
	if inspection.AuthInfo.Name == "" {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("auth_reference_empty", "warning", fmt.Sprintf("Context %q has no named user reference; authentication may be provided out of band.", name)))
	} else if !inspection.AuthInfo.Exists {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("auth_reference_missing", "error", fmt.Sprintf("Context %q references missing user %q.", name, inspection.AuthInfo.Name)))
	}
	if contextValue.Namespace != "" && len(validation.IsDNS1123Label(contextValue.Namespace)) != 0 {
		inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("namespace_invalid", "warning", fmt.Sprintf("Context %q has an invalid default namespace name %q.", name, contextValue.Namespace)))
	}
	if raw.CurrentContext != "" {
		if current, exists := raw.Contexts[raw.CurrentContext]; !exists || current == nil {
			inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic("current_context_missing", "warning", fmt.Sprintf("kubeconfig current-context %q is not defined.", raw.CurrentContext)))
		}
	}
	if isDisposableOnlyMode() && !hasErrorDiagnostic(inspection.Diagnostics) {
		if dispErr := validateDisposableClientConfig(&raw, name, nil); dispErr != nil {
			inspection.Diagnostics = append(inspection.Diagnostics, kubeconfigDiagnostic(
				"disposable_policy_blocked", "error",
				disposablePolicyMessage(dispErr),
			))
		}
	}
	return inspection, nil
}

func kubeconfigReference[T any](contexts map[string]*clientcmdapi.Context, entries map[string]*T, name string, extract func(*clientcmdapi.Context) string) api.KubeconfigReference {
	reference := api.KubeconfigReference{Name: name, UsedBy: []string{}}
	if name != "" {
		entry, exists := entries[name]
		reference.Exists = exists && entry != nil
	}
	for contextName, contextValue := range contexts {
		if contextValue != nil && extract(contextValue) == name {
			reference.UsedBy = append(reference.UsedBy, contextName)
		}
	}
	sort.Strings(reference.UsedBy)
	return reference
}

func kubeconfigDiagnostic(code, severity, message string) api.KubeconfigDiagnostic {
	return api.KubeconfigDiagnostic{Code: code, Severity: severity, Message: message}
}

func (c *Cluster) SelectContext(name string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.reload(name)
}

// UpdateContextNamespace modifies the persisted default namespace of one
// kubeconfig context through client-go's writer. It deliberately leaves the
// cluster and AuthInfo references untouched, so a graphical setting cannot
// expose or replace credentials. clientcmd.ModifyConfig handles a normal
// single-file config and KUBECONFIG loading rules atomically enough for its
// established client-go semantics.
func (c *Cluster) UpdateContextNamespace(name, namespace string) error {
	c.mu.RLock()
	config := c.config
	rules := cloneLoadingRules(c.rules)
	active := c.context
	c.mu.RUnlock()
	if rules == nil {
		return api.ErrKubeconfigMissing
	}
	if err := validateDisposableRules(rules); err != nil {
		return err
	}
	raw, err := loadRawKubeconfig(rules, config, active)
	if err != nil {
		return err
	}
	contextValue, exists := raw.Contexts[name]
	if !exists || contextValue == nil {
		return fmt.Errorf("kubeconfig context %q does not exist", name)
	}
	namespace = strings.TrimSpace(namespace)
	if namespace != "" && len(validation.IsDNS1123Label(namespace)) != 0 {
		return fmt.Errorf("default namespace %q must be a valid DNS-1123 label (lowercase letters, digits, and hyphens)", namespace)
	}
	contextValue.Namespace = namespace
	raw.Contexts[name] = contextValue
	if err := clientcmd.ModifyConfig(rules, raw, true); err != nil {
		return err
	}
	if name == active && active != "" {
		c.mu.Lock()
		defer c.mu.Unlock()
		return c.reload(active)
	}
	return nil
}

// RenameContext changes only the kubeconfig context key. The cluster and
// AuthInfo objects, including any credentials they hold, are intentionally
// untouched. An active context is reloaded under its new name after the
// atomic-ish client-go config write has succeeded.
func (c *Cluster) RenameContext(name, newName string) error {
	c.mu.RLock()
	config := c.config
	rules := cloneLoadingRules(c.rules)
	active := c.context
	c.mu.RUnlock()
	if rules == nil {
		return api.ErrKubeconfigMissing
	}
	if err := validateDisposableRules(rules); err != nil {
		return err
	}
	raw, err := loadRawKubeconfig(rules, config, active)
	if err != nil {
		return err
	}
	contextValue, exists := raw.Contexts[name]
	if !exists || contextValue == nil {
		return fmt.Errorf("kubeconfig context %q does not exist", name)
	}
	if _, exists := raw.Contexts[newName]; exists {
		return fmt.Errorf("kubeconfig context %q already exists", newName)
	}
	delete(raw.Contexts, name)
	raw.Contexts[newName] = contextValue
	if raw.CurrentContext == name {
		raw.CurrentContext = newName
	}
	if err := clientcmd.ModifyConfig(rules, raw, true); err != nil {
		return err
	}
	if active == name && active != "" {
		c.mu.Lock()
		defer c.mu.Unlock()
		return c.reload(newName)
	}
	return nil
}

// CopyContext creates a new context reference using an existing context's
// cluster and AuthInfo references. It never reads or mutates endpoint or
// credential material, which makes it suitable for a graphical stage/prod
// variant workflow without expanding access.
func (c *Cluster) CopyContext(source, newName, namespace string) error {
	c.mu.RLock()
	config := c.config
	rules := cloneLoadingRules(c.rules)
	active := c.context
	c.mu.RUnlock()
	if rules == nil {
		return api.ErrKubeconfigMissing
	}
	if err := validateDisposableRules(rules); err != nil {
		return err
	}
	raw, err := loadRawKubeconfig(rules, config, active)
	if err != nil {
		return err
	}
	contextValue, exists := raw.Contexts[source]
	if !exists || contextValue == nil {
		return fmt.Errorf("kubeconfig context %q does not exist", source)
	}
	if _, exists := raw.Contexts[newName]; exists {
		return fmt.Errorf("kubeconfig context %q already exists", newName)
	}
	namespace = strings.TrimSpace(namespace)
	if namespace != "" && len(validation.IsDNS1123Label(namespace)) != 0 {
		return fmt.Errorf("default namespace %q must be a valid DNS-1123 label (lowercase letters, digits, and hyphens)", namespace)
	}
	copyOfContext := *contextValue.DeepCopy()
	copyOfContext.Namespace = namespace
	raw.Contexts[newName] = &copyOfContext
	return clientcmd.ModifyConfig(rules, raw, true)
}

// DeleteContext removes only an inactive kubeconfig context entry. K9k refuses
// to delete the selected or kubeconfig-current context so a settings action can
// never strand the running application without a usable cluster client.
func (c *Cluster) DeleteContext(name string) error {
	c.mu.RLock()
	config := c.config
	rules := cloneLoadingRules(c.rules)
	active := c.context
	c.mu.RUnlock()
	if rules == nil {
		return api.ErrKubeconfigMissing
	}
	if err := validateDisposableRules(rules); err != nil {
		return err
	}
	raw, err := loadRawKubeconfig(rules, config, active)
	if err != nil {
		return err
	}
	if _, exists := raw.Contexts[name]; !exists {
		return fmt.Errorf("kubeconfig context %q does not exist", name)
	}
	if name == active || name == raw.CurrentContext {
		return fmt.Errorf("cannot delete active kubeconfig context %q; select a different context first", name)
	}
	delete(raw.Contexts, name)
	return clientcmd.ModifyConfig(rules, raw, true)
}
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
	c.mu.RLock()
	disc := c.discovery
	c.mu.RUnlock()
	if disc == nil {
		return nil, api.ErrNoActiveContext
	}
	lists, err := disc.ServerPreferredResources()
	if err != nil {
		if !discovery.IsGroupDiscoveryFailedError(err) {
			return nil, err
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
	sort.Slice(result, func(i, j int) bool { return result[i].Kind < result[j].Kind })
	return result, nil
}

func parseGVR(group, version, resource string) schema.GroupVersionResource {
	return schema.GroupVersionResource{Group: group, Version: version, Resource: resource}
}
func (c *Cluster) resource(gvr schema.GroupVersionResource, namespace string, namespaced bool) (dynamic.ResourceInterface, error) {
	c.mu.RLock()
	dyn := c.dynamic
	c.mu.RUnlock()
	if dyn == nil {
		return nil, api.ErrNoActiveContext
	}
	r := dyn.Resource(gvr)
	if namespaced {
		return r.Namespace(namespace), nil
	}
	return r, nil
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
				if value := projectedValue(list.Items[i].Object, path); value != "" {
					summary.Columns[path] = value
				}
			}
		}
		page.Items = append(page.Items, summary)
	}
	return page, nil
}

const (
	rolloutHistoryPageSize = 100
	maxRolloutHistoryScan  = 500
	maxRolloutHistoryItems = 128
)

// RolloutHistory returns bounded, metadata-only controller history. It starts
// by reading and UID-verifying the exact workload the inspector selected, then
// lists only its Kubernetes-owned revision objects. No historical PodTemplate
// is returned: those can contain Secret references or literal credentials and
// are unnecessary for reviewing the guarded rollback source.
func (c *Cluster) RolloutHistory(ctx context.Context, request api.RolloutHistoryRequest) (api.RolloutHistory, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.RolloutHistory{}, api.ErrNoActiveContext
	}
	switch request.Resource {
	case "deployments":
		deployment, err := typed.AppsV1().Deployments(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "deployments",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(deployment.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		return c.deploymentRolloutHistory(ctx, typed, deployment)
	case "replicasets":
		replicaSet, err := typed.AppsV1().ReplicaSets(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "replicasets",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(replicaSet.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		owner, ok := rolloutControllerOwner(replicaSet.OwnerReferences, "Deployment")
		if !ok {
			return api.RolloutHistory{}, fmt.Errorf("ReplicaSet %s/%s is not controlled by a Deployment", request.Namespace, request.Name)
		}
		deployment, err := typed.AppsV1().Deployments(request.Namespace).Get(ctx, owner.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "deployments",
				Namespace: request.Namespace, Name: owner.Name, Err: err,
			}
		}
		if string(deployment.UID) != string(owner.UID) {
			return api.RolloutHistory{}, fmt.Errorf("ReplicaSet controller no longer matches the Deployment")
		}
		return c.deploymentRolloutHistory(ctx, typed, deployment)
	case "statefulsets":
		workload, err := typed.AppsV1().StatefulSets(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "statefulsets",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(workload.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		return c.controllerRevisionHistory(ctx, typed, "StatefulSet", workload.Name, workload.Namespace, string(workload.UID), workload.Status.CurrentRevision, workload.Status.UpdateRevision)
	case "daemonsets":
		workload, err := typed.AppsV1().DaemonSets(request.Namespace).Get(ctx, request.Name, metav1.GetOptions{})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "get", Group: "apps", Version: "v1", Resource: "daemonsets",
				Namespace: request.Namespace, Name: request.Name, Err: err,
			}
		}
		if string(workload.UID) != request.ExpectedUID {
			return api.RolloutHistory{}, api.ErrManifestIdentityMismatch
		}
		// DaemonSetStatus exposes counts but no ControllerRevision names. The
		// history remains useful and read-only; it deliberately marks no entry
		// as current rather than guessing from a ReplicaSet-style annotation.
		return c.controllerRevisionHistory(ctx, typed, "DaemonSet", workload.Name, workload.Namespace, string(workload.UID), "", "")
	default:
		return api.RolloutHistory{}, fmt.Errorf("rollout history is unsupported for %q", request.Resource)
	}
}

func (c *Cluster) deploymentRolloutHistory(ctx context.Context, typed kubernetes.Interface, deployment *appsv1.Deployment) (api.RolloutHistory, error) {
	history := api.RolloutHistory{
		WorkloadKind: "Deployment", WorkloadName: deployment.Name, Namespace: deployment.Namespace,
		CurrentRevision: deployment.Annotations["deployment.kubernetes.io/revision"], Revisions: []api.RolloutRevision{},
	}
	continueToken := ""
	scanned := 0
	for scanned < maxRolloutHistoryScan && len(history.Revisions) < maxRolloutHistoryItems {
		limit := int64(rolloutHistoryPageSize)
		if remaining := maxRolloutHistoryScan - scanned; remaining < rolloutHistoryPageSize {
			limit = int64(remaining)
		}
		list, err := typed.AppsV1().ReplicaSets(deployment.Namespace).List(ctx, metav1.ListOptions{Limit: limit, Continue: continueToken})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "list", Group: "apps", Version: "v1", Resource: "replicasets",
				Namespace: deployment.Namespace, Name: "", Err: err,
			}
		}
		scanned += len(list.Items)
		for index := range list.Items {
			item := &list.Items[index]
			owner, controlled := rolloutControllerOwner(item.OwnerReferences, "Deployment")
			if !controlled || owner.Name != deployment.Name || owner.UID != deployment.UID {
				continue
			}
			revision := item.Annotations["deployment.kubernetes.io/revision"]
			active := item.Status.Replicas > 0
			// The live revision is never a rollback target, even scaled to zero or mid-rollout.
			isCurrent := revision != "" && revision == history.CurrentRevision
			status := "Inactive"
			if active {
				status = "Active"
			}
			history.Revisions = append(history.Revisions, api.RolloutRevision{
				Kind: "ReplicaSet", Name: item.Name, UID: string(item.UID), Revision: revision,
				CreatedAt: item.CreationTimestamp.Time, Age: humanDuration(item.CreationTimestamp.Time), Status: status, Active: active,
				RollbackEligible: !active && !isCurrent && item.Spec.Template.Spec.Containers != nil,
			})
			if len(history.Revisions) >= maxRolloutHistoryItems {
				history.Truncated = true
				break
			}
		}
		continueToken = list.Continue
		if continueToken == "" {
			break
		}
	}
	if continueToken != "" {
		history.Truncated = true
	}
	sort.SliceStable(history.Revisions, func(i, j int) bool {
		left, right := rolloutRevisionNumber(history.Revisions[i].Revision), rolloutRevisionNumber(history.Revisions[j].Revision)
		if left != right {
			return left > right
		}
		return history.Revisions[i].CreatedAt.After(history.Revisions[j].CreatedAt)
	})
	return history, nil
}

func (c *Cluster) controllerRevisionHistory(ctx context.Context, typed kubernetes.Interface, kind, name, namespace, uid, current, updated string) (api.RolloutHistory, error) {
	history := api.RolloutHistory{WorkloadKind: kind, WorkloadName: name, Namespace: namespace, CurrentRevision: current, UpdatedRevision: updated, Revisions: []api.RolloutRevision{}}
	continueToken := ""
	scanned := 0
	for scanned < maxRolloutHistoryScan && len(history.Revisions) < maxRolloutHistoryItems {
		limit := int64(rolloutHistoryPageSize)
		if remaining := maxRolloutHistoryScan - scanned; remaining < rolloutHistoryPageSize {
			limit = int64(remaining)
		}
		list, err := typed.AppsV1().ControllerRevisions(namespace).List(ctx, metav1.ListOptions{Limit: limit, Continue: continueToken})
		if err != nil {
			return api.RolloutHistory{}, &api.ResourceActionError{
				Verb: "list", Group: "apps", Version: "v1", Resource: "controllerrevisions",
				Namespace: namespace, Name: "", Err: err,
			}
		}
		scanned += len(list.Items)
		for index := range list.Items {
			item := &list.Items[index]
			owner, controlled := rolloutControllerOwner(item.OwnerReferences, kind)
			if !controlled || owner.Name != name || string(owner.UID) != uid {
				continue
			}
			active := item.Name == current || item.Name == updated
			status := "Historical"
			if item.Name == current && item.Name == updated {
				status = "Current"
			} else if item.Name == current {
				status = "Current"
			} else if item.Name == updated {
				status = "Updating"
			}
			history.Revisions = append(history.Revisions, api.RolloutRevision{
				Kind: "ControllerRevision", Name: item.Name, UID: string(item.UID), Revision: strconv.FormatInt(item.Revision, 10),
				CreatedAt: item.CreationTimestamp.Time, Age: humanDuration(item.CreationTimestamp.Time), Status: status, Active: active,
			})
			if len(history.Revisions) >= maxRolloutHistoryItems {
				history.Truncated = true
				break
			}
		}
		continueToken = list.Continue
		if continueToken == "" {
			break
		}
	}
	if continueToken != "" {
		history.Truncated = true
	}
	sort.SliceStable(history.Revisions, func(i, j int) bool {
		left, right := rolloutRevisionNumber(history.Revisions[i].Revision), rolloutRevisionNumber(history.Revisions[j].Revision)
		if left != right {
			return left > right
		}
		return history.Revisions[i].CreatedAt.After(history.Revisions[j].CreatedAt)
	})
	return history, nil
}

func rolloutControllerOwner(owners []metav1.OwnerReference, kind string) (metav1.OwnerReference, bool) {
	for _, owner := range owners {
		if owner.Controller != nil && *owner.Controller && owner.APIVersion == "apps/v1" && owner.Kind == kind {
			return owner, true
		}
	}
	return metav1.OwnerReference{}, false
}

func rolloutRevisionNumber(value string) int64 {
	revision, err := strconv.ParseInt(strings.TrimSpace(value), 10, 64)
	if err != nil {
		return -1
	}
	return revision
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

// DeleteManifest supplies Kubernetes' UID precondition. The server already
// verifies every identity before starting a batch, while this final guard
// closes the delete/recreate race before an individual removal.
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

// Manifest returns an editor-safe canonical YAML document. It never exports
// status or volatile server metadata, but carries the object UID separately so
// a later apply cannot silently target a delete/recreate replacement.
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

// ApplyManifest uses server-side apply directly through the dynamic client. A
// fresh GET guards the original UID before *each* dry run or actual write; the
// two-step protocol therefore cannot mutate an object that was recreated after
// the editor opened. Force is intentionally left false so ownership conflicts
// remain visible to the native editor instead of stealing fields.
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

func (c *Cluster) PodLogs(ctx context.Context, request api.PodLogRequest) (io.ReadCloser, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return nil, api.ErrNoActiveContext
	}
	options := &corev1.PodLogOptions{
		Container: request.Container, Previous: request.Previous, Follow: request.Follow, Timestamps: request.Timestamps,
		TailLines: &request.TailLines, LimitBytes: &request.LimitBytes,
	}
	if request.SinceSeconds > 0 {
		options.SinceSeconds = &request.SinceSeconds
	}
	return typed.CoreV1().Pods(request.Namespace).GetLogs(request.Pod, options).Stream(ctx)
}

// PodExec connects directly to Kubernetes' pods/exec or pods/attach SPDY
// endpoint using the selected kubeconfig. There is no local shell or kubectl
// subprocess in either execution path.
func (c *Cluster) PodExec(ctx context.Context, request api.PodExecRequest, streams api.PodExecStreams) error {
	c.mu.RLock()
	typed := c.typed
	var restConfig *rest.Config
	if c.rest != nil {
		restConfig = rest.CopyConfig(c.rest)
	}
	c.mu.RUnlock()
	if typed == nil || restConfig == nil {
		return api.ErrNoActiveContext
	}

	endpointRequest := typed.CoreV1().RESTClient().Post().
		Namespace(request.Namespace).
		Resource("pods").
		Name(request.Pod)
	if request.Attach {
		options := &corev1.PodAttachOptions{Container: request.Container, Stdin: request.Stdin, Stdout: streams.Stdout != nil, Stderr: streams.Stderr != nil && !request.TTY, TTY: request.TTY}
		endpointRequest = endpointRequest.SubResource("attach").VersionedParams(options, scheme.ParameterCodec)
	} else {
		options := &corev1.PodExecOptions{Container: request.Container, Command: append([]string(nil), request.Command...), Stdin: request.Stdin, Stdout: streams.Stdout != nil, Stderr: streams.Stderr != nil && !request.TTY, TTY: request.TTY}
		endpointRequest = endpointRequest.SubResource("exec").VersionedParams(options, scheme.ParameterCodec)
	}
	endpoint := endpointRequest.URL()
	executor, err := remotecommand.NewSPDYExecutor(restConfig, http.MethodPost, endpoint)
	if err != nil {
		return fmt.Errorf("create pod exec transport: %w", err)
	}
	if err := executor.StreamWithContext(ctx, remotecommand.StreamOptions{
		Stdin: streams.Stdin, Stdout: streams.Stdout, Stderr: streams.Stderr,
		Tty: request.TTY, TerminalSizeQueue: streams.TerminalSizeQueue,
	}); err != nil {
		return err
	}
	return nil
}

// PortForward establishes a direct SPDY connection to the selected API server
// and blocks for the lifetime of the local tunnel. It intentionally binds only
// the loopback address validated by the API layer; no kubectl subprocess is
// involved. onReady is invoked exactly once after client-go has opened the
// local TCP listener and received the remote port-forward readiness signal.
func (c *Cluster) PortForward(ctx context.Context, request api.PortForwardRequest, onReady func(api.PortForwardBinding)) error {
	c.mu.RLock()
	typed := c.typed
	var restConfig *rest.Config
	if c.rest != nil {
		restConfig = rest.CopyConfig(c.rest)
	}
	c.mu.RUnlock()
	if typed == nil || restConfig == nil {
		return api.ErrNoActiveContext
	}

	transport, upgrader, err := spdy.RoundTripperFor(restConfig)
	if err != nil {
		return fmt.Errorf("build port-forward transport: %w", err)
	}
	endpoint := typed.CoreV1().RESTClient().Post().
		Namespace(request.Namespace).
		Resource("pods").
		Name(request.Pod).
		SubResource("portforward").
		URL()
	dialer := spdy.NewDialer(upgrader, &http.Client{Transport: transport}, http.MethodPost, endpoint)

	stop := make(chan struct{})
	go func() {
		<-ctx.Done()
		close(stop)
	}()

	ready := make(chan struct{})
	portSpec := fmt.Sprintf("%d:%d", request.LocalPort, request.RemotePort)
	forwarder, err := portforward.NewOnAddresses(dialer, []string{request.LocalAddress}, []string{portSpec}, stop, ready, io.Discard, io.Discard)
	if err != nil {
		return fmt.Errorf("create port forward: %w", err)
	}

	forwardDone := make(chan struct{})
	readyOnce := sync.Once{}
	go func() {
		select {
		case <-ready:
			ports, portsErr := forwarder.GetPorts()
			if portsErr != nil || len(ports) != 1 {
				return
			}
			readyOnce.Do(func() {
				onReady(api.PortForwardBinding{
					Namespace: request.Namespace, Pod: request.Pod, LocalAddress: request.LocalAddress,
					LocalPort: int(ports[0].Local), RemotePort: int(ports[0].Remote),
				})
			})
		case <-forwardDone:
			// A failed upgrade never closes ready. Avoid retaining a goroutine
			// for each unsuccessful connection attempt.
			return
		}
	}()
	err = forwarder.ForwardPorts()
	close(forwardDone)
	return err
}

func (c *Cluster) Events(ctx context.Context, namespace, involvedUID string) ([]api.ClusterEvent, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return nil, api.ErrNoActiveContext
	}
	options := metav1.ListOptions{}
	if involvedUID != "" {
		options.FieldSelector = "involvedObject.uid=" + involvedUID
	}
	list, err := typed.CoreV1().Events(namespace).List(ctx, options)
	if err != nil {
		return nil, err
	}
	items := make([]api.ClusterEvent, 0, len(list.Items))
	for _, event := range list.Items {
		last := event.LastTimestamp.Time
		if last.IsZero() {
			last = event.EventTime.Time
		}
		if last.IsZero() {
			last = event.CreationTimestamp.Time
		}
		items = append(items, api.ClusterEvent{Namespace: event.Namespace, Type: event.Type, Reason: event.Reason, Message: event.Message, Count: event.Count, FirstSeen: event.FirstTimestamp.Time, LastSeen: last, Source: event.Source.Component})
	}
	sort.Slice(items, func(i, j int) bool { return items[i].LastSeen.After(items[j].LastSeen) })
	return items, nil
}

// Metrics reads the standard metrics.k8s.io/v1beta1 API through client-go.
// Metrics Server is optional in Kubernetes installations, so an absent API is
// identified explicitly for the GUI rather than being mistaken for zero usage.
func (c *Cluster) Metrics(ctx context.Context, query api.MetricsQuery) ([]api.ResourceMetrics, error) {
	c.mu.RLock()
	client := c.metrics
	c.mu.RUnlock()
	if client == nil {
		return nil, api.ErrNoActiveContext
	}

	switch query.Resource {
	case "pods":
		if query.Name != "" {
			item, err := client.PodMetricses(query.Namespace).Get(ctx, query.Name, metav1.GetOptions{})
			if err != nil {
				return nil, normalizeMetricsError(err)
			}
			return []api.ResourceMetrics{summarizePodMetrics(item)}, nil
		}
		list, err := client.PodMetricses(query.Namespace).List(ctx, metav1.ListOptions{})
		if err != nil {
			return nil, normalizeMetricsError(err)
		}
		result := make([]api.ResourceMetrics, 0, len(list.Items))
		for i := range list.Items {
			result = append(result, summarizePodMetrics(&list.Items[i]))
		}
		return result, nil
	case "nodes":
		if query.Name != "" {
			item, err := client.NodeMetricses().Get(ctx, query.Name, metav1.GetOptions{})
			if err != nil {
				return nil, normalizeMetricsError(err)
			}
			return []api.ResourceMetrics{summarizeNodeMetrics(item)}, nil
		}
		list, err := client.NodeMetricses().List(ctx, metav1.ListOptions{})
		if err != nil {
			return nil, normalizeMetricsError(err)
		}
		result := make([]api.ResourceMetrics, 0, len(list.Items))
		for i := range list.Items {
			result = append(result, summarizeNodeMetrics(&list.Items[i]))
		}
		return result, nil
	default:
		return nil, fmt.Errorf("unsupported metrics resource %q", query.Resource)
	}
}

// DrainNode performs Kubernetes-native eviction for ordinary Pods on a
// cordoned node. It deliberately does not implement force deletion: PDBs,
// termination grace, and RBAC errors remain visible in the result. Mirror and
// DaemonSet Pods cannot be safely evicted, and emptyDir data requires an
// explicit opt-in from the native confirmation sheet.
func (c *Cluster) DrainNode(ctx context.Context, request api.NodeDrainRequest) (api.NodeDrainResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.NodeDrainResult{}, api.ErrNoActiveContext
	}
	node, err := typed.CoreV1().Nodes().Get(ctx, request.Node, metav1.GetOptions{})
	if err != nil {
		return api.NodeDrainResult{}, err
	}
	if !node.Spec.Unschedulable {
		return api.NodeDrainResult{}, fmt.Errorf("node %q must be cordoned before draining", request.Node)
	}
	result := api.NodeDrainResult{
		Node: request.Node, Evicted: []api.NodeDrainPod{}, Skipped: []api.NodeDrainPod{}, Blocked: []api.NodeDrainPod{}, Failures: []api.NodeDrainPod{},
	}
	pods, err := typed.CoreV1().Pods("").List(ctx, metav1.ListOptions{FieldSelector: "spec.nodeName=" + request.Node})
	if err != nil {
		return api.NodeDrainResult{}, err
	}
	for _, pod := range pods.Items {
		entry := api.NodeDrainPod{Namespace: pod.Namespace, Name: pod.Name}
		if !pod.DeletionTimestamp.IsZero() {
			entry.Reason = "already terminating"
			result.Skipped = append(result.Skipped, entry)
			continue
		}
		if pod.Annotations[corev1.MirrorPodAnnotationKey] != "" {
			entry.Reason = "mirror Pod managed by the node"
			result.Blocked = append(result.Blocked, entry)
			continue
		}
		if isDaemonSetPod(&pod) {
			entry.Reason = "DaemonSet Pod left running"
			if request.IgnoreDaemonSets {
				result.Skipped = append(result.Skipped, entry)
			} else {
				result.Blocked = append(result.Blocked, entry)
			}
			continue
		}
		if !hasController(&pod) && !request.Force {
			entry.Reason = "no controller will recreate this Pod; evicting it deletes it permanently (force required)"
			result.Blocked = append(result.Blocked, entry)
			continue
		}
		if podUsesEmptyDir(&pod) && !request.DeleteEmptyDirData {
			entry.Reason = "uses emptyDir data; enable deletion explicitly to evict"
			result.Blocked = append(result.Blocked, entry)
			continue
		}
		if err := typed.PolicyV1().Evictions(pod.Namespace).Evict(ctx, &policyv1.Eviction{ObjectMeta: metav1.ObjectMeta{Name: pod.Name, Namespace: pod.Namespace}}); err != nil {
			entry.Reason = protocol.SanitizeErrorMessage(err.Error())
			result.Failures = append(result.Failures, entry)
			continue
		}
		entry.Reason = "eviction accepted"
		result.Evicted = append(result.Evicted, entry)
	}
	return result, nil
}

// ResolveNodeShell binds a configured, trusted DaemonSet to one exact Pod on
// the requested node. It does not create a privileged/debug Pod and it never
// accepts a caller-provided selector or image. The DaemonSet's own selector is
// used only to narrow the API read; controller UID ownership is checked again
// before a target can be returned.
func (c *Cluster) ResolveNodeShell(ctx context.Context, node, namespace, daemonSetName, container string) (api.NodeShellTarget, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.NodeShellTarget{}, api.ErrNoActiveContext
	}

	daemonSet, err := typed.AppsV1().DaemonSets(namespace).Get(ctx, daemonSetName, metav1.GetOptions{})
	if err != nil {
		return api.NodeShellTarget{}, err
	}
	if daemonSet.Spec.Selector == nil {
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has no pod selector", namespace, daemonSetName)
	}
	selector, err := metav1.LabelSelectorAsSelector(daemonSet.Spec.Selector)
	if err != nil {
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has an invalid pod selector: %w", namespace, daemonSetName, err)
	}
	pods, err := typed.CoreV1().Pods(namespace).List(ctx, metav1.ListOptions{LabelSelector: selector.String()})
	if err != nil {
		return api.NodeShellTarget{}, err
	}

	var matches []corev1.Pod
	for _, pod := range pods.Items {
		if pod.Spec.NodeName != node || pod.DeletionTimestamp != nil || pod.Status.Phase != corev1.PodRunning {
			continue
		}
		if !isOwnedByDaemonSet(&pod, daemonSet) || !podHasRegularContainer(&pod, container) {
			continue
		}
		matches = append(matches, pod)
	}
	if len(matches) == 0 {
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has no running Pod with container %q on node %q", namespace, daemonSetName, container, node)
	}
	if len(matches) != 1 {
		names := make([]string, 0, len(matches))
		for _, pod := range matches {
			names = append(names, pod.Name)
		}
		sort.Strings(names)
		return api.NodeShellTarget{}, fmt.Errorf("configured DaemonSet %s/%s has %d matching Pods on node %q (%s); refuse to guess a shell target", namespace, daemonSetName, len(matches), node, strings.Join(names, ", "))
	}

	return api.NodeShellTarget{Node: node, Namespace: namespace, DaemonSet: daemonSetName, Pod: matches[0].Name, Container: container}, nil
}

func isOwnedByDaemonSet(pod *corev1.Pod, daemonSet *appsv1.DaemonSet) bool {
	for _, owner := range pod.OwnerReferences {
		if owner.Controller != nil && *owner.Controller && owner.APIVersion == "apps/v1" && owner.Kind == "DaemonSet" && owner.Name == daemonSet.Name && owner.UID == daemonSet.UID {
			return true
		}
	}
	return false
}

func podHasRegularContainer(pod *corev1.Pod, container string) bool {
	for _, candidate := range pod.Spec.Containers {
		if candidate.Name == container {
			return true
		}
	}
	return false
}

// DebugPod appends a minimally-scoped ephemeral container through the typed
// Kubernetes subresource. This is not a local Docker shell and it never
// alters the Pod template; admission, image policy, and RBAC apply normally.
func (c *Cluster) DebugPod(ctx context.Context, request api.PodDebugRequest) (api.PodDebugResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.PodDebugResult{}, api.ErrNoActiveContext
	}
	pod, err := typed.CoreV1().Pods(request.Namespace).Get(ctx, request.Pod, metav1.GetOptions{})
	if err != nil {
		return api.PodDebugResult{}, err
	}
	name := fmt.Sprintf("k9k-debug-%d", time.Now().UnixNano())
	if len(name) > 63 {
		name = name[:63]
	}
	container := corev1.EphemeralContainer{
		EphemeralContainerCommon: corev1.EphemeralContainerCommon{
			Name: name, Image: request.Image, Command: append([]string(nil), request.Command...),
			Stdin: true, TTY: true, ImagePullPolicy: corev1.PullIfNotPresent,
		},
		TargetContainerName: request.TargetContainer,
	}
	pod.Spec.EphemeralContainers = append(pod.Spec.EphemeralContainers, container)
	if _, err := typed.CoreV1().Pods(request.Namespace).UpdateEphemeralContainers(ctx, request.Pod, pod, metav1.UpdateOptions{}); err != nil {
		return api.PodDebugResult{}, err
	}
	return api.PodDebugResult{Namespace: request.Namespace, Pod: request.Pod, Container: name, Image: request.Image}, nil
}

// TriggerCronJob creates one Job from the live CronJob template. The metadata
// and controller reference mirror K9s' CronJob runner, adapted from
// `.vendor/k9s/internal/dao/cronjob.go` (Apache-2.0): a manually-run Job keeps
// the template labels/annotations and remains visibly owned by its CronJob.
func (c *Cluster) TriggerCronJob(ctx context.Context, request api.CronJobTriggerRequest) (api.CronJobTriggerResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.CronJobTriggerResult{}, api.ErrNoActiveContext
	}
	cronJob, err := typed.BatchV1().CronJobs(request.Namespace).Get(ctx, request.CronJob, metav1.GetOptions{})
	if err != nil {
		return api.CronJobTriggerResult{}, err
	}
	prefix := cronJob.Name
	if len(prefix) >= maxManualCronJobNamePrefix {
		prefix = prefix[:maxManualCronJobNamePrefix]
	}
	controller := true
	job := &batchv1.Job{
		ObjectMeta: metav1.ObjectMeta{
			Name:        prefix + "-manual-" + rand.String(3),
			Namespace:   request.Namespace,
			Labels:      cloneStringMap(cronJob.Spec.JobTemplate.Labels),
			Annotations: cloneStringMap(cronJob.Spec.JobTemplate.Annotations),
			OwnerReferences: []metav1.OwnerReference{{
				APIVersion: "batch/v1", Kind: "CronJob", Name: cronJob.Name, UID: cronJob.UID,
				Controller: &controller, BlockOwnerDeletion: &controller,
			}},
		},
		Spec: *cronJob.Spec.JobTemplate.Spec.DeepCopy(),
	}
	created, err := typed.BatchV1().Jobs(request.Namespace).Create(ctx, job, metav1.CreateOptions{})
	if err != nil {
		return api.CronJobTriggerResult{}, err
	}
	return api.CronJobTriggerResult{Namespace: request.Namespace, CronJob: cronJob.Name, Job: created.Name}, nil
}

// RollbackDeployment mirrors K9s' ReplicaSet rollback guard while using only
// typed client-go operations. Updating the Deployment object (rather than a
// merge patch) intentionally replaces the full PodTemplateSpec, including
// removing template annotations that did not exist in the selected revision.
func (c *Cluster) RollbackDeployment(ctx context.Context, request api.DeploymentRollbackRequest) (api.DeploymentRollbackResult, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.DeploymentRollbackResult{}, api.ErrNoActiveContext
	}
	replicaSet, err := typed.AppsV1().ReplicaSets(request.Namespace).Get(ctx, request.ReplicaSet, metav1.GetOptions{})
	if err != nil {
		return api.DeploymentRollbackResult{}, err
	}
	if string(replicaSet.UID) != request.ExpectedRSUID {
		return api.DeploymentRollbackResult{}, fmt.Errorf("ReplicaSet %q no longer matches the selected revision", request.ReplicaSet)
	}
	if replicaSet.Status.Replicas != 0 {
		return api.DeploymentRollbackResult{}, fmt.Errorf("cannot roll back active ReplicaSet %q", request.ReplicaSet)
	}
	deploymentName, err := deploymentOwner(replicaSet)
	if err != nil {
		return api.DeploymentRollbackResult{}, err
	}
	deployment, err := typed.AppsV1().Deployments(request.Namespace).Get(ctx, deploymentName, metav1.GetOptions{})
	if err != nil {
		return api.DeploymentRollbackResult{}, err
	}
	if revision := replicaSet.Annotations["deployment.kubernetes.io/revision"]; revision != "" && revision == deployment.Annotations["deployment.kubernetes.io/revision"] {
		return api.DeploymentRollbackResult{}, fmt.Errorf("cannot roll back to current revision %q of ReplicaSet %q", revision, request.ReplicaSet)
	}
	deployment.Spec.Template = *replicaSet.Spec.Template.DeepCopy()
	if _, err := typed.AppsV1().Deployments(request.Namespace).Update(ctx, deployment, metav1.UpdateOptions{}); err != nil {
		return api.DeploymentRollbackResult{}, err
	}
	return api.DeploymentRollbackResult{Namespace: request.Namespace, Deployment: deploymentName, ReplicaSet: replicaSet.Name}, nil
}

func deploymentOwner(replicaSet *appsv1.ReplicaSet) (string, error) {
	for _, owner := range replicaSet.OwnerReferences {
		if owner.Controller != nil && *owner.Controller && owner.APIVersion == "apps/v1" && owner.Kind == "Deployment" && owner.Name != "" {
			return owner.Name, nil
		}
	}
	return "", fmt.Errorf("ReplicaSet %q is not controlled by a Deployment", replicaSet.Name)
}

func cloneStringMap(values map[string]string) map[string]string {
	if len(values) == 0 {
		return nil
	}
	clone := make(map[string]string, len(values))
	for key, value := range values {
		clone[key] = value
	}
	return clone
}

func isDaemonSetPod(pod *corev1.Pod) bool {
	for _, owner := range pod.OwnerReferences {
		if owner.Kind == "DaemonSet" {
			return true
		}
	}
	return false
}

func hasController(pod *corev1.Pod) bool {
	for _, owner := range pod.OwnerReferences {
		if owner.Controller != nil && *owner.Controller {
			return true
		}
	}
	return false
}

func podUsesEmptyDir(pod *corev1.Pod) bool {
	for _, volume := range pod.Spec.Volumes {
		if volume.EmptyDir != nil {
			return true
		}
	}
	return false
}

func normalizeMetricsError(err error) error {
	if apierrors.IsNotFound(err) || apierrors.IsServiceUnavailable(err) || apierrors.IsMethodNotSupported(err) {
		return &api.MetricsUnavailableError{Err: err}
	}
	return err
}

func summarizePodMetrics(item *metricsv1beta1.PodMetrics) api.ResourceMetrics {
	containers := make([]api.ContainerMetrics, 0, len(item.Containers))
	total := corev1.ResourceList{}
	for _, container := range item.Containers {
		containers = append(containers, api.ContainerMetrics{Name: container.Name, Usage: usageStrings(container.Usage)})
		for resource, quantity := range container.Usage {
			if prior, exists := total[resource]; exists {
				prior.Add(quantity)
				total[resource] = prior
			} else {
				total[resource] = quantity.DeepCopy()
			}
		}
	}
	return api.ResourceMetrics{
		APIVersion: "metrics.k8s.io/v1beta1", Resource: "pods", Namespace: item.Namespace, Name: item.Name,
		Timestamp: item.Timestamp.Time, Window: item.Window.Duration.String(), Usage: usageStrings(total), Containers: containers,
	}
}

func summarizeNodeMetrics(item *metricsv1beta1.NodeMetrics) api.ResourceMetrics {
	return api.ResourceMetrics{
		APIVersion: "metrics.k8s.io/v1beta1", Resource: "nodes", Name: item.Name,
		Timestamp: item.Timestamp.Time, Window: item.Window.Duration.String(), Usage: usageStrings(item.Usage), Containers: []api.ContainerMetrics{},
	}
}

func usageStrings(usage corev1.ResourceList) map[string]string {
	result := make(map[string]string, len(usage))
	for resource, quantity := range usage {
		result[string(resource)] = quantity.String()
	}
	return result
}

// CheckAccess asks the selected API server whether the active kubeconfig
// identity may perform one resource action. This is a read-only authorization
// review; it never impersonates or evaluates an arbitrary subject.
func (c *Cluster) CheckAccess(ctx context.Context, check api.AccessCheck) (api.AccessReview, error) {
	c.mu.RLock()
	typed := c.typed
	c.mu.RUnlock()
	if typed == nil {
		return api.AccessReview{}, api.ErrNoActiveContext
	}
	review, err := typed.AuthorizationV1().SelfSubjectAccessReviews().Create(ctx, &authorizationv1.SelfSubjectAccessReview{
		Spec: authorizationv1.SelfSubjectAccessReviewSpec{
			ResourceAttributes: &authorizationv1.ResourceAttributes{
				Verb:        strings.TrimSpace(check.Verb),
				Group:       strings.TrimSpace(check.Group),
				Version:     strings.TrimSpace(check.Version),
				Resource:    strings.TrimSpace(check.Resource),
				Subresource: strings.TrimSpace(check.Subresource),
				Namespace:   strings.TrimSpace(check.Namespace),
				Name:        strings.TrimSpace(check.Name),
			},
		},
	}, metav1.CreateOptions{})
	if err != nil {
		return api.AccessReview{}, err
	}
	return api.AccessReview{
		Allowed:         review.Status.Allowed,
		Denied:          review.Status.Denied,
		Reason:          review.Status.Reason,
		EvaluationError: review.Status.EvaluationError,
	}, nil
}
func IsNotFound(err error) bool { return apierrors.IsNotFound(err) }

func Summarize(item *unstructured.Unstructured) api.ResourceSummary {
	status, _, _ := unstructured.NestedString(item.Object, "status", "phase")
	if status == "" {
		status, _, _ = unstructured.NestedString(item.Object, "status", "state")
	}
	if status == "" {
		status = workloadStatus(item)
	}
	if status == "" {
		status = "Unknown"
	}
	created := item.GetCreationTimestamp().Time
	age := "—"
	if !created.IsZero() {
		age = humanDuration(created)
	}
	return api.ResourceSummary{APIVersion: item.GetAPIVersion(), Kind: item.GetKind(), Namespace: item.GetNamespace(), Name: item.GetName(), UID: string(item.GetUID()), ResourceVersion: item.GetResourceVersion(), CreatedAt: created, Age: age, Status: status, Labels: item.GetLabels(), Raw: item.Object}
}

func projectedValue(object map[string]any, path string) string {
	var current any = object
	for _, component := range strings.Split(path, ".") {
		values, ok := current.(map[string]any)
		if !ok {
			return ""
		}
		current = values[component]
	}
	switch value := current.(type) {
	case string:
		return value
	case bool:
		return fmt.Sprintf("%t", value)
	case int:
		return fmt.Sprintf("%d", value)
	case int32:
		return fmt.Sprintf("%d", value)
	case int64:
		return fmt.Sprintf("%d", value)
	case float64:
		return fmt.Sprintf("%v", value)
	default:
		return ""
	}
}

// workloadStatus keeps the high-frequency browser useful for controller
// objects, which generally have no status.phase. The detailed inspector still
// carries the full conditions and replica accounting.
func workloadStatus(item *unstructured.Unstructured) string {
	desired, _, _ := unstructured.NestedInt64(item.Object, "spec", "replicas")
	ready, _, _ := unstructured.NestedInt64(item.Object, "status", "readyReplicas")
	switch item.GetKind() {
	case "Deployment", "StatefulSet", "ReplicaSet", "ReplicationController":
		if desired == 0 {
			return "Scaled to 0"
		}
		if ready >= desired {
			return "Ready"
		}
		return "Progressing"
	case "DaemonSet":
		desired, _, _ = unstructured.NestedInt64(item.Object, "status", "desiredNumberScheduled")
		available, _, _ := unstructured.NestedInt64(item.Object, "status", "numberAvailable")
		if desired > 0 && available >= desired {
			return "Ready"
		}
		return "Progressing"
	case "Job":
		if complete, _, _ := unstructured.NestedInt64(item.Object, "status", "succeeded"); complete > 0 {
			return "Succeeded"
		}
		if failed, _, _ := unstructured.NestedInt64(item.Object, "status", "failed"); failed > 0 {
			return "Failed"
		}
		return "Running"
	case "CronJob":
		if active, found, _ := unstructured.NestedSlice(item.Object, "status", "active"); found && len(active) > 0 {
			return "Active"
		}
		if lastSchedule, _, _ := unstructured.NestedString(item.Object, "status", "lastScheduleTime"); lastSchedule != "" {
			return "Scheduled"
		}
		return "Idle"
	case "Node":
		conditions, _, _ := unstructured.NestedSlice(item.Object, "status", "conditions")
		for _, condition := range conditions {
			if value, ok := condition.(map[string]any); ok && value["type"] == "Ready" {
				if value["status"] == "True" {
					return "Ready"
				}
				return "NotReady"
			}
		}
	}
	return schemaFreeConditionStatus(item)
}

func schemaFreeConditionStatus(item *unstructured.Unstructured) string {
	conditions, _, _ := unstructured.NestedSlice(item.Object, "status", "conditions")
	if len(conditions) == 0 {
		return ""
	}
	priority := []string{"Ready", "Healthy", "Available", "Established", "Succeeded"}
	for _, expected := range priority {
		for _, condition := range conditions {
			value, ok := condition.(map[string]any)
			if !ok || value["type"] != expected {
				continue
			}
			return conditionDisplayStatus(expected, fmt.Sprint(value["status"]))
		}
	}
	for _, condition := range conditions {
		value, ok := condition.(map[string]any)
		if !ok {
			continue
		}
		typeName, status := fmt.Sprint(value["type"]), fmt.Sprint(value["status"])
		if typeName != "" && status != "" && typeName != "<nil>" && status != "<nil>" {
			return typeName + " " + status
		}
	}
	return ""
}

func conditionDisplayStatus(conditionType, value string) string {
	switch conditionType {
	case "Ready":
		switch value {
		case "True":
			return "Ready"
		case "False":
			return "NotReady"
		default:
			return "Unknown"
		}
	case "Healthy":
		if value == "True" {
			return "Healthy"
		}
		if value == "False" {
			return "Unhealthy"
		}
	case "Available":
		if value == "True" {
			return "Available"
		}
		if value == "False" {
			return "Unavailable"
		}
	case "Established":
		if value == "True" {
			return "Established"
		}
		if value == "False" {
			return "NotEstablished"
		}
	case "Succeeded":
		if value == "True" {
			return "Succeeded"
		}
		if value == "False" {
			return "Failed"
		}
	}
	return "Unknown"
}
func humanDuration(created time.Time) string {
	d := time.Since(created)
	switch {
	case d < time.Minute:
		return fmt.Sprintf("%ds", int(d.Seconds()))
	case d < time.Hour:
		return fmt.Sprintf("%dm", int(d.Minutes()))
	case d < 48*time.Hour:
		return fmt.Sprintf("%dh", int(d.Hours()))
	default:
		return fmt.Sprintf("%dd", int(d.Hours()/24))
	}
}
