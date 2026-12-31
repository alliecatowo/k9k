package kube

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"

	"golang.org/x/text/unicode/norm"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
)

const maxDisposableSymlinkHops = 40

// isDisposableOnlyMode returns true when the helper is launched under K9k's
// explicit disposable-only safety boundary. In this mode K9k never falls back
// to ~/.kube/config and refuses to read or modify paths inside $HOME/.kube.
func isDisposableOnlyMode() bool {
	value := strings.ToLower(strings.TrimSpace(os.Getenv("K9K_DISPOSABLE_ONLY")))
	return value == "1" || value == "true" || value == "yes"
}

func resolveCanonicalPath(raw string) (string, error) {
	cleaned := raw
	if !filepath.IsAbs(cleaned) {
		abs, err := filepath.Abs(cleaned)
		if err != nil {
			return "", err
		}
		cleaned = abs
	}
	parts := splitKubePathComponents(cleaned)
	var resolved []string
	queue := parts
	hops := 0

	for len(queue) > 0 {
		comp := queue[0]
		queue = queue[1:]
		switch comp {
		case "", ".":
			continue
		case "..":
			if len(resolved) > 0 {
				resolved = resolved[:len(resolved)-1]
			}
			continue
		}
		candidate := "/" + filepath.Join(append(append([]string{}, resolved...), comp)...)
		info, err := os.Lstat(candidate)
		if errors.Is(err, os.ErrNotExist) {
			resolved = append(resolved, comp)
			continue
		}
		if err != nil {
			return "", err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			hops++
			if hops > maxDisposableSymlinkHops {
				return "", fmt.Errorf("too many symbolic links resolving %q", raw)
			}
			target, err := os.Readlink(candidate)
			if err != nil {
				return "", err
			}
			if filepath.IsAbs(target) {
				resolved = nil
			}
			targetParts := splitKubePathComponents(target)
			nextQueue := make([]string, 0, len(targetParts)+len(queue))
			nextQueue = append(nextQueue, targetParts...)
			nextQueue = append(nextQueue, queue...)
			queue = nextQueue
			continue
		}
		resolved = append(resolved, comp)
	}
	if len(resolved) == 0 {
		return "/", nil
	}
	return "/" + filepath.Join(resolved...), nil
}

func splitKubePathComponents(path string) []string {
	parts := strings.Split(path, string(filepath.Separator))
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func normalizeKubePathForCompare(p string) string {
	clean := filepath.Clean(p)
	if runtime.GOOS == "darwin" {
		clean = strings.TrimPrefix(clean, "/System/Volumes/Data")
		if clean == "" {
			clean = "/"
		}
		clean = strings.ToLower(norm.NFD.String(clean))
	}
	return clean
}

func isPathWithinDir(candidate, dir string) bool {
	if candidate == "" || dir == "" {
		return false
	}
	c := normalizeKubePathForCompare(candidate)
	d := normalizeKubePathForCompare(dir)
	if c == d {
		return true
	}
	return strings.HasPrefix(c, strings.TrimSuffix(d, string(filepath.Separator))+string(filepath.Separator))
}

func hasSameFileKubeAncestor(candidate, protectedDir string) bool {
	protectedInfo, err := os.Stat(protectedDir)
	if err != nil {
		return false
	}
	cursor := filepath.Clean(candidate)
	for {
		if info, err := os.Stat(cursor); err == nil {
			if os.SameFile(info, protectedInfo) {
				return true
			}
		}
		parent := filepath.Dir(cursor)
		if parent == cursor {
			return false
		}
		cursor = parent
	}
}

func expandLeadingTilde(raw, home string) string {
	if home == "" {
		return raw
	}
	if raw == "~" {
		return home
	}
	if strings.HasPrefix(raw, "~/") || strings.HasPrefix(raw, "~"+string(filepath.Separator)) {
		return filepath.Join(home, raw[2:])
	}
	return raw
}

func cleanLexicalPath(raw string) string {
	cleaned := filepath.Clean(raw)
	if abs, err := filepath.Abs(cleaned); err == nil {
		return filepath.Clean(abs)
	}
	return cleaned
}

func isPathWithinUserKubeDir(candidate string) bool {
	trimmed := strings.TrimSpace(candidate)
	if trimmed == "" {
		return false
	}

	// Unconditionally reject tilde-relative paths targeting ~/.kube (including
	// lexical traversals and case variants such as ~/.KUBE/config or
	// ~/.config/../.kube/config) without touching any directory on disk.
	if strings.HasPrefix(trimmed, "~/") || strings.HasPrefix(trimmed, "~"+string(filepath.Separator)) {
		relClean := filepath.Clean(trimmed[2:])
		relCheck := relClean
		if runtime.GOOS == "darwin" {
			relCheck = strings.ToLower(norm.NFD.String(relClean))
		}
		if relCheck == ".kube" || strings.HasPrefix(relCheck, ".kube"+string(filepath.Separator)) {
			return true
		}
	}

	envHome := strings.TrimSpace(os.Getenv("HOME"))
	realHome := ""
	if currentUser, err := user.Current(); err == nil {
		realHome = strings.TrimSpace(currentUser.HomeDir)
	}
	if envHome == "" && realHome == "" {
		return false
	}

	lexicalCandidates := []string{cleanLexicalPath(trimmed)}
	if trimmed == "~" || strings.HasPrefix(trimmed, "~/") || strings.HasPrefix(trimmed, "~"+string(filepath.Separator)) {
		if envHome != "" {
			lexicalCandidates = append(lexicalCandidates, cleanLexicalPath(expandLeadingTilde(trimmed, envHome)))
		}
		if realHome != "" && filepath.Clean(realHome) != filepath.Clean(envHome) {
			lexicalCandidates = append(lexicalCandidates, cleanLexicalPath(expandLeadingTilde(trimmed, realHome)))
		}
	}

	// Check both env HOME/.kube and real account user.Current().HomeDir/.kube
	// strictly lexically FIRST so paths targeting the real home directory are
	// rejected before any EvalSymlinks or stat syscall can touch real home.
	var lexicalKubeDirs []string
	var lexicalEnvKube string
	if envHome != "" {
		lexicalEnvKube = cleanLexicalPath(filepath.Join(envHome, ".kube"))
		lexicalKubeDirs = append(lexicalKubeDirs, lexicalEnvKube)
	}
	if realHome != "" {
		lexicalRealKube := filepath.Clean(filepath.Join(realHome, ".kube"))
		lexicalKubeDirs = append(lexicalKubeDirs, lexicalRealKube)
	}

	for _, lexCand := range lexicalCandidates {
		for _, kubeDir := range lexicalKubeDirs {
			if isPathWithinDir(lexCand, kubeDir) {
				return true
			}
		}
	}

	// Resolve symlinks only for paths that did not lexically target ~/.kube
	// (for example /tmp/alias.yaml -> $HOME/.kube/config). Fail closed if
	// symlink resolution loops or encounters an unexpected error.
	resolveInput := trimmed
	if envHome != "" && (trimmed == "~" || strings.HasPrefix(trimmed, "~/") || strings.HasPrefix(trimmed, "~"+string(filepath.Separator))) {
		resolveInput = expandLeadingTilde(trimmed, envHome)
	}
	canonicalCandidate, resolveErr := resolveCanonicalPath(resolveInput)
	if resolveErr != nil {
		return true
	}
	for _, kubeDir := range lexicalKubeDirs {
		if isPathWithinDir(canonicalCandidate, kubeDir) || hasSameFileKubeAncestor(canonicalCandidate, kubeDir) {
			return true
		}
	}
	if envHome != "" && (realHome == "" || normalizeKubePathForCompare(envHome) != normalizeKubePathForCompare(realHome)) {
		if canonicalEnvKube, err := resolveCanonicalPath(lexicalEnvKube); err == nil {
			if isPathWithinDir(canonicalCandidate, canonicalEnvKube) {
				return true
			}
		}
	}
	return false
}

func validateDisposablePath(path string) error {
	if !isDisposableOnlyMode() {
		return nil
	}
	if isPathWithinUserKubeDir(path) {
		return fmt.Errorf("%w: disposable-only mode prohibits kubeconfig paths inside ~/.kube", api.ErrKubeconfigInvalid)
	}
	return nil
}

func validateDisposableRules(rules *clientcmd.ClientConfigLoadingRules) error {
	if !isDisposableOnlyMode() {
		return nil
	}
	candidates := candidateKubeconfigPaths(rules)
	if len(candidates) == 0 {
		return fmt.Errorf("%w: disposable-only mode requires an explicit kubeconfig outside ~/.kube", api.ErrKubeconfigMissing)
	}
	for _, path := range candidates {
		if err := validateDisposablePath(path); err != nil {
			return err
		}
	}
	return nil
}

// validateDisposableClientConfig ensures disposable-only mode can never open a
// network connection to an external cluster, invoke an exec credential plugin,
// read external credential/CA files, impersonate another identity, or route
// traffic through a proxy. Only explicit loopback HTTPS endpoints (127.0.0.1
// or ::1) are permitted.
func validateDisposableClientConfig(raw *clientcmdapi.Config, contextName string, restConfig *rest.Config) error {
	if !isDisposableOnlyMode() {
		return nil
	}
	effectiveContext := strings.TrimSpace(contextName)
	if effectiveContext == "" && raw != nil {
		effectiveContext = strings.TrimSpace(raw.CurrentContext)
	}
	var rawServer string
	if raw != nil && effectiveContext != "" {
		ctxEntry, exists := raw.Contexts[effectiveContext]
		if !exists || ctxEntry == nil {
			return fmt.Errorf("%w: disposable-only context %q is not defined", api.ErrContextInvalid, effectiveContext)
		}
		if strings.TrimSpace(ctxEntry.Cluster) == "" {
			return fmt.Errorf("%w: disposable-only context %q has no cluster reference", api.ErrContextInvalid, effectiveContext)
		}
		clusterEntry, hasCluster := raw.Clusters[ctxEntry.Cluster]
		if !hasCluster || clusterEntry == nil {
			return fmt.Errorf("%w: disposable-only context %q references missing cluster %q", api.ErrContextInvalid, effectiveContext, ctxEntry.Cluster)
		}
		rawServer = strings.TrimSpace(clusterEntry.Server)
		if strings.TrimSpace(clusterEntry.ProxyURL) != "" {
			return fmt.Errorf("%w: disposable-only mode prohibits cluster proxy-url overrides", api.ErrContextInvalid)
		}
		if strings.TrimSpace(clusterEntry.CertificateAuthority) != "" {
			return fmt.Errorf("%w: disposable-only mode prohibits external certificate-authority file paths", api.ErrContextInvalid)
		}
		if authInfo, hasAuth := raw.AuthInfos[ctxEntry.AuthInfo]; hasAuth && authInfo != nil {
			if authInfo.Exec != nil {
				return fmt.Errorf("%w: disposable-only mode prohibits exec authentication plugins", api.ErrContextInvalid)
			}
			if authInfo.AuthProvider != nil {
				return fmt.Errorf("%w: disposable-only mode prohibits auth-provider plugins", api.ErrContextInvalid)
			}
			if strings.TrimSpace(authInfo.Impersonate) != "" || strings.TrimSpace(authInfo.ImpersonateUID) != "" || len(authInfo.ImpersonateGroups) > 0 || len(authInfo.ImpersonateUserExtra) > 0 {
				return fmt.Errorf("%w: disposable-only mode prohibits user impersonation", api.ErrContextInvalid)
			}
			if strings.TrimSpace(authInfo.TokenFile) != "" || strings.TrimSpace(authInfo.ClientCertificate) != "" || strings.TrimSpace(authInfo.ClientKey) != "" {
				return fmt.Errorf("%w: disposable-only mode prohibits external credential file paths", api.ErrContextInvalid)
			}
		} else if ctxEntry.AuthInfo != "" {
			return fmt.Errorf("%w: disposable-only context %q references missing user %q", api.ErrContextInvalid, effectiveContext, ctxEntry.AuthInfo)
		}
	}

	serverEndpoint := rawServer
	if restConfig != nil {
		serverEndpoint = strings.TrimSpace(restConfig.Host)
		if restConfig.ExecProvider != nil {
			return fmt.Errorf("%w: disposable-only mode prohibits exec authentication plugins", api.ErrContextInvalid)
		}
		if restConfig.AuthProvider != nil {
			return fmt.Errorf("%w: disposable-only mode prohibits auth-provider plugins", api.ErrContextInvalid)
		}
		if strings.TrimSpace(restConfig.BearerTokenFile) != "" ||
			strings.TrimSpace(restConfig.TLSClientConfig.CAFile) != "" ||
			strings.TrimSpace(restConfig.TLSClientConfig.CertFile) != "" ||
			strings.TrimSpace(restConfig.TLSClientConfig.KeyFile) != "" {
			return fmt.Errorf("%w: disposable-only mode prohibits external credential or CA file paths", api.ErrContextInvalid)
		}
		if strings.TrimSpace(restConfig.Impersonate.UserName) != "" ||
			strings.TrimSpace(restConfig.Impersonate.UID) != "" ||
			len(restConfig.Impersonate.Groups) > 0 ||
			len(restConfig.Impersonate.Extra) > 0 {
			return fmt.Errorf("%w: disposable-only mode prohibits user impersonation", api.ErrContextInvalid)
		}
	}
	if serverEndpoint == "" {
		return fmt.Errorf("%w: disposable-only mode requires a valid loopback cluster endpoint", api.ErrContextInvalid)
	}
	parsed, err := url.Parse(serverEndpoint)
	if err != nil || parsed.Scheme != "https" || parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" || (parsed.Path != "" && parsed.Path != "/") {
		return fmt.Errorf("%w: disposable-only mode only permits explicit loopback HTTPS endpoints (127.0.0.1 or ::1)", api.ErrContextInvalid)
	}
	host := parsed.Hostname()
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("%w: disposable-only mode refuses non-loopback cluster endpoint; only explicit 127.0.0.1 or ::1 HTTPS endpoints are permitted", api.ErrContextInvalid)
	}
	if parsed.Port() == "" {
		return fmt.Errorf("%w: disposable-only mode requires an explicit loopback port", api.ErrContextInvalid)
	}
	if restConfig != nil {
		// Never route disposable loopback requests through environment proxies.
		// Setting Proxy to nil causes client-go to default to http.ProxyFromEnvironment.
		restConfig.Proxy = func(*http.Request) (*url.URL, error) { return nil, nil }
	}
	return nil
}

func hasErrorDiagnostic(diagnostics []api.KubeconfigDiagnostic) bool {
	for _, diagnostic := range diagnostics {
		if diagnostic.Severity == "error" {
			return true
		}
	}
	return false
}

func disposablePolicyMessage(err error) string {
	if err == nil {
		return ""
	}
	message := strings.TrimSpace(err.Error())
	for _, sentinel := range []error{api.ErrContextInvalid, api.ErrKubeconfigInvalid, api.ErrKubeconfigMissing} {
		prefix := sentinel.Error() + ":"
		if strings.HasPrefix(message, prefix) {
			message = strings.TrimSpace(strings.TrimPrefix(message, prefix))
		}
	}
	if message != "" {
		message = strings.ToUpper(message[:1]) + message[1:]
		if !strings.HasSuffix(message, ".") {
			message += "."
		}
	}
	return message
}

// defaultLoadingRules resolves kubeconfig paths from the current environment.
// When KUBECONFIG is set and non-empty, only its listed paths are used; K9k
// never silently falls back to ~/.kube/config when an explicit KUBECONFIG path
// is missing or invalid. Under K9K_DISPOSABLE_ONLY=1, ~/.kube paths are never
// used even when KUBECONFIG is unset.
func defaultLoadingRules() (*clientcmd.ClientConfigLoadingRules, string) {
	disposable := isDisposableOnlyMode()
	if envValue, ok := os.LookupEnv(clientcmd.RecommendedConfigPathEnvVar); ok {
		var paths []string
		for _, entry := range filepath.SplitList(envValue) {
			trimmed := strings.TrimSpace(entry)
			if trimmed == "" {
				continue
			}
			if disposable && isPathWithinUserKubeDir(trimmed) {
				continue
			}
			cleaned := filepath.Clean(trimmed)
			if disposable && isPathWithinUserKubeDir(cleaned) {
				continue
			}
			paths = append(paths, cleaned)
		}
		if len(paths) > 0 {
			return &clientcmd.ClientConfigLoadingRules{Precedence: paths}, "env"
		}
		if disposable {
			return &clientcmd.ClientConfigLoadingRules{Precedence: []string{}}, "disposable"
		}
	}
	if disposable {
		return &clientcmd.ClientConfigLoadingRules{Precedence: []string{}}, "disposable"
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
			status.Error = protocol.SanitizeErrorMessage(err.Error())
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
			status.Error = protocol.SanitizeErrorMessage(openErr.Error())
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
		if len(candidateKubeconfigPaths(rules)) == 0 {
			return clientcmdapi.Config{}, api.ErrKubeconfigMissing
		}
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

	if source == "disposable" && len(paths) == 0 {
		status.State = "missing"
		status.Error = "Disposable-only mode is active. Choose an explicit disposable kubeconfig file outside ~/.kube."
		status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
			"disposable_kubeconfig_required", "warning",
			"Disposable-only mode does not read ~/.kube/config. Select an isolated disposable kubeconfig file.",
		))
		return status, nil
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
		if anyFileErr {
			status.Error = "Kubeconfig file could not be read. Check file permissions or choose another kubeconfig file."
		} else {
			status.Error = "Kubeconfig could not be parsed. Fix its YAML structure or choose another kubeconfig file."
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
		if activeCtx, exists := raw.Contexts[effectiveActive]; exists && activeCtx != nil &&
			activeCtx.Namespace != "" && len(validation.IsDNS1123Label(activeCtx.Namespace)) != 0 {
			status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
				"namespace_invalid", "warning",
				fmt.Sprintf("Context %q has an invalid default namespace name %q.", effectiveActive, activeCtx.Namespace),
			))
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
	if isDisposableOnlyMode() && !hasErrorDiagnostic(status.Diagnostics) {
		// Validate the raw kubeconfig against disposable policy BEFORE calling
		// ClientConfig(), so external credential/CA files are never touched.
		dispErr := validateDisposableClientConfig(&raw, raw.CurrentContext, nil)
		if dispErr == nil && config != nil {
			if rc, rcErr := config.ClientConfig(); rcErr == nil {
				dispErr = validateDisposableClientConfig(&raw, raw.CurrentContext, rc)
			}
		}
		if dispErr != nil {
			status.Error = fmt.Sprintf("Current context %q is blocked by disposable-only policy.", raw.CurrentContext)
			status.Diagnostics = append(status.Diagnostics, kubeconfigDiagnostic(
				"disposable_policy_blocked", "error",
				disposablePolicyMessage(dispErr),
			))
		}
	}
	if !hasErrorDiagnostic(status.Diagnostics) {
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
		if err := validateDisposablePath(trimmedPath); err != nil {
			c.mu.Unlock()
			return api.KubeconfigStatus{}, err
		}
		nextRules = &clientcmd.ClientConfigLoadingRules{ExplicitPath: filepath.Clean(trimmedPath)}
		nextSource = "explicit"
	case request.UseDefault:
		if isDisposableOnlyMode() {
			c.mu.Unlock()
			return api.KubeconfigStatus{}, fmt.Errorf("%w: disposable-only mode prohibits falling back to ~/.kube/config", api.ErrKubeconfigInvalid)
		}
		nextRules, nextSource = defaultLoadingRules()
	case previousSource == "explicit" && previousRules != nil && previousRules.ExplicitPath != "":
		if err := validateDisposablePath(previousRules.ExplicitPath); err != nil {
			c.mu.Unlock()
			return api.KubeconfigStatus{}, err
		}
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
	sameExplicitPath := trimmedPath != "" && previousSource == "explicit" && previousRules != nil && filepath.Clean(previousRules.ExplicitPath) == filepath.Clean(trimmedPath)
	candidateContext := ""
	if (trimmedPath == "" || sameExplicitPath) && !request.UseDefault && previousContext != "" {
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
	} else if strings.TrimSpace(entry.Server) == "" {
		diagnostics = append(diagnostics, kubeconfigDiagnostic(
			"cluster_server_empty", "error",
			fmt.Sprintf("Cluster %q referenced by context %q has no server endpoint configured.", contextValue.Cluster, name),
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

func joinErrorDiagnosticMessages(diagnostics []api.KubeconfigDiagnostic) string {
	messages := make([]string, 0, len(diagnostics))
	for _, diagnostic := range diagnostics {
		if diagnostic.Severity == "error" && strings.TrimSpace(diagnostic.Message) != "" {
			messages = append(messages, strings.TrimSpace(diagnostic.Message))
		}
	}
	return strings.Join(messages, " ")
}

var (
	sensitiveURLPattern        = regexp.MustCompile(`https?://[^\s"'<>),;]+`)
	sensitiveAuthHeaderPattern = regexp.MustCompile(`(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+`)
	sensitiveJWTPattern        = regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*\b`)
	sensitivePEMPattern        = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]+-----.*`)
	sensitiveFieldPattern      = regexp.MustCompile(`(?i)\b(token|password|client-key-data|client-certificate-data|certificate-authority-data|client-key|client-certificate|certificate-authority|tokenFile|id-token|refresh-token|access-token|client-secret)\b(\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;\]]+)`)
)

func kubeconfigDiagnosticMessage(message string) string {
	return protocol.SanitizeErrorMessage(message)
}

// redactSensitiveDiagnosticText scrubs credentials, home paths, endpoints, and
// auth fragments before any error string crosses IPC into native diagnostic surfaces.
func redactSensitiveDiagnosticText(raw string) string {
	message := strings.TrimSpace(raw)
	if message == "" {
		return ""
	}
	if newline := strings.IndexByte(message, '\n'); newline >= 0 {
		message = strings.TrimSpace(message[:newline])
	}
	message = protocol.SanitizeErrorMessage(message)
	message = sensitivePEMPattern.ReplaceAllString(message, "[REDACTED]")
	message = sensitiveAuthHeaderPattern.ReplaceAllString(message, "$1 [REDACTED]")
	message = sensitiveJWTPattern.ReplaceAllString(message, "[REDACTED]")
	message = sensitiveFieldPattern.ReplaceAllString(message, "$1$2[REDACTED]")
	message = sensitiveURLPattern.ReplaceAllString(message, "[redacted-endpoint]")
	if runes := []rune(message); len(runes) > 240 {
		message = string(runes[:240]) + "…"
	}
	return message
}

// sanitizeParseError keeps structural YAML/OS parse diagnostics helpful while
// redacting sensitive values and trimming excessively long lines.
func sanitizeParseError(err error) string {
	if err == nil {
		return ""
	}
	return redactSensitiveDiagnosticText(err.Error())
}
