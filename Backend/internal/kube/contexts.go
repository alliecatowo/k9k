package kube

import (
	"errors"
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/api"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
)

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
			result = append(result, api.Context{Name: name, Active: name == active})
			continue
		}
		result = append(result, api.Context{Name: name, Cluster: value.Cluster, User: value.AuthInfo, Namespace: value.Namespace, Active: name == active})
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Name < result[j].Name })
	return result, nil
}

// InspectContext returns only the names and integrity of a context's
// kubeconfig relationships. It never reads Cluster or AuthInfo credentials.
func (c *Cluster) InspectContext(name string) (api.KubeconfigContextInspection, error) {
	c.mu.RLock()
	rules := cloneLoadingRules(c.rules)
	config := c.config
	selected := c.context
	c.mu.RUnlock()

	inspection := api.KubeconfigContextInspection{
		Cluster:     api.KubeconfigReference{UsedBy: []string{}},
		AuthInfo:    api.KubeconfigReference{UsedBy: []string{}},
		Diagnostics: []api.KubeconfigDiagnostic{},
	}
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
	return api.KubeconfigDiagnostic{Code: code, Severity: severity, Message: kubeconfigDiagnosticMessage(message)}
}

func (c *Cluster) SelectContext(name string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.reload(name)
}

func (c *Cluster) UpdateContextNamespace(name, namespace string) error {
	c.kubeconfigWriteMu.Lock()
	defer c.kubeconfigWriteMu.Unlock()

	c.mu.RLock()
	config := c.config
	rules := cloneLoadingRules(c.rules)
	active := c.context
	startGen := c.reloadGen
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
	effectiveActive := active
	if effectiveActive == "" {
		effectiveActive = raw.CurrentContext
	}
	if name == effectiveActive && effectiveActive != "" {
		c.mu.Lock()
		defer c.mu.Unlock()
		if c.reloadGen == startGen {
			return c.reload(active)
		}
	}
	return nil
}

func (c *Cluster) RenameContext(name, newName string) error {
	c.kubeconfigWriteMu.Lock()
	defer c.kubeconfigWriteMu.Unlock()

	c.mu.RLock()
	config := c.config
	rules := cloneLoadingRules(c.rules)
	active := c.context
	startGen := c.reloadGen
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
	wasCurrent := raw.CurrentContext == name
	delete(raw.Contexts, name)
	raw.Contexts[newName] = contextValue
	if wasCurrent {
		raw.CurrentContext = newName
	}
	if err := clientcmd.ModifyConfig(rules, raw, true); err != nil {
		return err
	}
	effectiveActive := active
	if effectiveActive == "" {
		effectiveActive = name
		if !wasCurrent {
			effectiveActive = ""
		}
	}
	if effectiveActive == name {
		c.mu.Lock()
		defer c.mu.Unlock()
		if c.reloadGen == startGen {
			if active == "" {
				return c.reload("")
			}
			return c.reload(newName)
		}
	}
	return nil
}

func (c *Cluster) CopyContext(source, newName, namespace string) error {
	c.kubeconfigWriteMu.Lock()
	defer c.kubeconfigWriteMu.Unlock()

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

func (c *Cluster) DeleteContext(name string) error {
	c.kubeconfigWriteMu.Lock()
	defer c.kubeconfigWriteMu.Unlock()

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
