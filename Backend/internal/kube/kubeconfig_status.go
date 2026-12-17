package kube

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/api"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
)

// defaultLoadingRules resolves kubeconfig paths from the current environment.
// When KUBECONFIG is set and non-empty, only its listed paths are used; K9k
// never silently falls back to ~/.kube/config when an explicit KUBECONFIG path
// is missing or invalid.
func defaultLoadingRules() (*clientcmd.ClientConfigLoadingRules, string) {
	if envValue, ok := os.LookupEnv(clientcmd.RecommendedConfigPathEnvVar); ok {
		var paths []string
		for _, entry := range filepath.SplitList(envValue) {
			if trimmed := strings.TrimSpace(entry); trimmed != "" {
				paths = append(paths, filepath.Clean(trimmed))
			}
		}
		if len(paths) > 0 {
			return &clientcmd.ClientConfigLoadingRules{Precedence: paths}, "env"
		}
	}
	return clientcmd.NewDefaultClientConfigLoadingRules(), "default"
}

func cloneLoadingRules(rules *clientcmd.ClientConfigLoadingRules) *clientcmd.ClientConfigLoadingRules {
	if rules == nil {
		return nil
	}
	copied := &clientcmd.ClientConfigLoadingRules{
		ExplicitPath: rules.ExplicitPath,
	}
	if len(rules.Precedence) > 0 {
		copied.Precedence = append([]string(nil), rules.Precedence...)
	}
	return copied
}

func candidateKubeconfigPaths(rules *clientcmd.ClientConfigLoadingRules) []string {
	if rules == nil {
		return nil
	}
	if explicit := strings.TrimSpace(rules.ExplicitPath); explicit != "" {
		return []string{filepath.Clean(explicit)}
	}
	paths := make([]string, 0, len(rules.Precedence))
	for _, entry := range rules.Precedence {
		if trimmed := strings.TrimSpace(entry); trimmed != "" {
			paths = append(paths, filepath.Clean(trimmed))
		}
	}
	return paths
}

func inspectKubeconfigPaths(rules *clientcmd.ClientConfigLoadingRules) []api.KubeconfigFileStatus {
	candidates := candidateKubeconfigPaths(rules)
	statuses := make([]api.KubeconfigFileStatus, 0, len(candidates))
	for _, path := range candidates {
		status := api.KubeconfigFileStatus{Path: path}
		info, err := os.Stat(path)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				statuses = append(statuses, status)
				continue
			}
			status.Error = err.Error()
			statuses = append(statuses, status)
			continue
		}
		status.Exists = true
		if info.IsDir() {
			status.Error = "path is a directory, not a kubeconfig file"
			statuses = append(statuses, status)
			continue
		}
		file, openErr := os.Open(path)
		if openErr != nil {
			status.Error = openErr.Error()
			statuses = append(statuses, status)
			continue
		}
		_ = file.Close()
		status.Readable = true
		statuses = append(statuses, status)
	}
	return statuses
}

func loadRawKubeconfig(rules *clientcmd.ClientConfigLoadingRules, fallback clientcmd.ClientConfig, selected string) (clientcmdapi.Config, error) {
	if rules != nil {
		config := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(cloneLoadingRules(rules), &clientcmd.ConfigOverrides{CurrentContext: selected})
		return config.RawConfig()
	}
	if fallback != nil {
		return fallback.RawConfig()
	}
	return clientcmdapi.Config{}, api.ErrKubeconfigMissing
}

// KubeconfigStatus returns a credential-free onboarding and recovery snapshot.
// It inspects file presence, parse validity, and context reference names only;
// cluster server URLs, TLS material, tokens, passwords, and exec auth entries
// are never read into diagnostics or serialized across IPC.
func (c *Cluster) KubeconfigStatus() (api.KubeconfigStatus, error) {
	c.mu.RLock()
	rules := cloneLoadingRules(c.rules)
	source := c.source
	config := c.config
	selected := c.context
	connected := c.typed != nil
	c.mu.RUnlock()

	if source == "" {
		if rules != nil && rules.ExplicitPath != "" {
			source = "explicit"
		} else if rules != nil {
			source = "default"
		} else {
			source = "memory"
		}
	}

	paths := inspectKubeconfigPaths(rules)
	status := api.KubeconfigStatus{
		Source:      source,
		Paths:       paths,
		Diagnostics: []api.KubeconfigDiagnostic{},
	}

	anyExists := false
	anyFileErr := false
	for _, entry := range paths {
		if entry.Exists {
			anyExists = true
		}
		if entry.Error != "" {
			anyFileErr = true
			status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
				"kubeconfig_unreadable", "error",
				fmt.Sprintf("Kubeconfig path %q cannot be read: %s.", entry.Path, entry.Error),
			))
		}
	}

	if rules != nil && len(paths) > 0 && !anyExists && !anyFileErr {
		status.State = "missing"
		status.Error = "No kubeconfig file was found at the configured location."
		status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
			"kubeconfig_missing", "error",
			fmt.Sprintf("No kubeconfig file exists at %s.", strings.Join(candidateKubeconfigPaths(rules), ", ")),
		))
		return status, nil
	}

	raw, rawErr := loadRawKubeconfig(rules, config, selected)
	if rawErr != nil {
		if !anyExists && errors.Is(rawErr, os.ErrNotExist) {
			status.State = "missing"
			status.Error = "No kubeconfig file was found at the configured location."
			status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
				"kubeconfig_missing", "error",
				"No kubeconfig file exists at the configured path.",
			))
			return status, nil
		}
		status.State = "invalid"
		status.Error = "Kubeconfig could not be parsed. Fix its YAML structure or choose another kubeconfig file."
		if !anyFileErr {
			status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
				"kubeconfig_parse_error", "error",
				fmt.Sprintf("Kubeconfig could not be parsed: %s", sanitizeParseError(rawErr)),
			))
		}
		return status, nil
	}

	status.CurrentContext = raw.CurrentContext
	status.ContextCount = len(raw.Contexts)

	if len(raw.Contexts) == 0 {
		status.State = "empty"
		status.Error = "Kubeconfig was loaded, but it defines no Kubernetes contexts."
		status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
			"kubeconfig_empty", "warning",
			"No contexts are defined in the loaded kubeconfig.",
		))
		return status, nil
	}

	effectiveActive := selected
	if effectiveActive == "" {
		effectiveActive = raw.CurrentContext
	}
	if connected && effectiveActive != "" {
		status.State = "ready"
		status.ActiveContext = effectiveActive
		if raw.CurrentContext != "" {
			if current, exists := raw.Contexts[raw.CurrentContext]; !exists || current == nil {
				status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
					"current_context_missing", "warning",
					fmt.Sprintf("kubeconfig current-context %q is not defined; using %q for this session.", raw.CurrentContext, effectiveActive),
				))
			}
		}
		return status, nil
	}

	if raw.CurrentContext == "" {
		status.State = "no_current_context"
		status.Error = "Kubeconfig defines contexts, but no current-context is selected."
		status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
			"current_context_unset", "warning",
			"Select one of the available contexts to connect.",
		))
		return status, nil
	}

	status.State = "invalid_current_context"
	status.Error = fmt.Sprintf("Current context %q could not be loaded.", raw.CurrentContext)
	status.Diagnostics = append(status.Diagnostics, contextStructuralDiagnostics(&raw, raw.CurrentContext)...)
	if len(status.Diagnostics) == 0 {
		status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
			"client_config_invalid", "error",
			fmt.Sprintf("Context %q could not initialize a Kubernetes client from its cluster or authentication settings.", raw.CurrentContext),
		))
	}
	return status, nil
}

// ReloadKubeconfig re-reads kubeconfig from disk (or binds strictly to an
// explicit path without falling back to ~/.kube/config) and rebuilds clients
// atomically when a valid context is available.
func (c *Cluster) ReloadKubeconfig(request api.KubeconfigReloadRequest) (api.KubeconfigStatus, error) {
	c.mu.Lock()
	previousContext := c.context
	previousSource := c.source
	previousRules := cloneLoadingRules(c.rules)

	var nextRules *clientcmd.ClientConfigLoadingRules
	var nextSource string
	trimmedPath := strings.TrimSpace(request.Path)
	switch {
	case trimmedPath != "":
		nextRules = &clientcmd.ClientConfigLoadingRules{ExplicitPath: filepath.Clean(trimmedPath)}
		nextSource = "explicit"
	case request.UseDefault:
		nextRules, nextSource = defaultLoadingRules()
	case previousSource == "explicit" && previousRules != nil && previousRules.ExplicitPath != "":
		nextRules = &clientcmd.ClientConfigLoadingRules{ExplicitPath: previousRules.ExplicitPath}
		nextSource = "explicit"
	default:
		nextRules, nextSource = defaultLoadingRules()
	}

	c.rules = nextRules
	c.source = nextSource
	c.config = nil
	c.context = ""
	c.rest = nil
	c.dynamic = nil
	c.typed = nil
	c.discovery = nil
	c.metrics = nil

	// If reloading the same source without switching files, keep the operator's
	// previously selected context when it still exists in the reloaded file.
	candidateContext := ""
	if trimmedPath == "" && !request.UseDefault && previousContext != "" {
		if raw, err := loadRawKubeconfig(nextRules, nil, ""); err == nil {
			if ctxValue, exists := raw.Contexts[previousContext]; exists && ctxValue != nil {
				candidateContext = previousContext
			}
		}
	}
	_ = c.reload(candidateContext)
	c.mu.Unlock()

	return c.KubeconfigStatus()
}

func contextStructuralDiagnostics(raw *clientcmdapi.Config, name string) []api.KubeconfigDiagnostic {
	diagnostics := []api.KubeconfigDiagnostic{}
	contextValue, exists := raw.Contexts[name]
	if !exists || contextValue == nil {
		return append(diagnostics, kubeconfigDiagnostic(
			"context_reference_missing", "error",
			fmt.Sprintf("Context %q is not defined in kubeconfig.", name),
		))
	}
	if contextValue.Cluster == "" {
		diagnostics = append(diagnostics, kubeconfigDiagnostic(
			"cluster_reference_empty", "error",
			fmt.Sprintf("Context %q has no cluster reference.", name),
		))
	} else if entry, ok := raw.Clusters[contextValue.Cluster]; !ok || entry == nil {
		diagnostics = append(diagnostics, kubeconfigDiagnostic(
			"cluster_reference_missing", "error",
			fmt.Sprintf("Context %q references missing cluster %q.", name, contextValue.Cluster),
		))
	}
	if contextValue.AuthInfo != "" {
		if entry, ok := raw.AuthInfos[contextValue.AuthInfo]; !ok || entry == nil {
			diagnostics = append(diagnostics, kubeconfigDiagnostic(
				"auth_reference_missing", "error",
				fmt.Sprintf("Context %q references missing user %q.", name, contextValue.AuthInfo),
			))
		}
	}
	if contextValue.Namespace != "" && len(validation.IsDNS1123Label(contextValue.Namespace)) != 0 {
		diagnostics = append(diagnostics, kubeconfigDiagnostic(
			"namespace_invalid", "warning",
			fmt.Sprintf("Context %q has an invalid default namespace name %q.", name, contextValue.Namespace),
		))
	}
	return diagnostics
}

// sanitizeParseError keeps structural YAML/OS parse diagnostics helpful while
// trimming excessively long lines or potential raw file fragments.
func sanitizeParseError(err error) string {
	if err == nil {
		return ""
	}
	message := strings.TrimSpace(err.Error())
	if newline := strings.IndexByte(message, '\n'); newline >= 0 {
		message = strings.TrimSpace(message[:newline])
	}
	if len(message) > 240 {
		message = message[:240] + "…"
	}
	return message
}
