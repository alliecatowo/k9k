package kube

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"os"
	"os/user"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"testing"

	"github.com/k9k-app/k9k/backend/internal/api"
	appsv1 "k8s.io/api/apps/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	"k8s.io/client-go/rest"
	clientgotesting "k8s.io/client-go/testing"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
)

func TestKubeconfigStatusDetectsMissingInvalidEmptyAndUnsetContextsWithoutFallback(t *testing.T) {
	home := t.TempDir()
	// Place a real-looking kubeconfig inside isolated HOME/.kube/config to prove
	// that an explicit KUBECONFIG or explicit reload path NEVER falls back to it.
	defaultDir := filepath.Join(home, ".kube")
	if err := os.MkdirAll(defaultDir, 0o700); err != nil {
		t.Fatal(err)
	}
	userConfigPath := filepath.Join(defaultDir, "config")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "user-prod",
		Contexts:       map[string]*clientcmdapi.Context{"user-prod": {Cluster: "prod", AuthInfo: "prod-user"}},
		Clusters:       map[string]*clientcmdapi.Cluster{"prod": {Server: "https://do-not-touch.example.test"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"prod-user": {Token: "super-secret-user-token"}},
	}, userConfigPath); err != nil {
		t.Fatal(err)
	}

	missingPath := filepath.Join(t.TempDir(), "does-not-exist.yaml")
	t.Setenv("HOME", home)
	t.Setenv("KUBECONFIG", missingPath)

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}

	status, err := cluster.KubeconfigStatus()
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "missing" || status.Source != "env" || status.ContextCount != 0 || status.ActiveContext != "" {
		t.Fatalf("missing kubeconfig status = %#v", status)
	}
	contexts, err := cluster.Contexts()
	if err != nil || len(contexts) != 0 {
		t.Fatalf("missing kubeconfig contexts = %#v err=%v (must not fall back to HOME/.kube/config)", contexts, err)
	}

	// 1. Malformed YAML file
	invalidPath := filepath.Join(t.TempDir(), "invalid.yaml")
	if err := os.WriteFile(invalidPath, []byte("apiVersion: v1\nclusters:\n  - [unterminated\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	status, err = cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: invalidPath})
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "invalid" || status.Source != "explicit" || len(status.Diagnostics) == 0 {
		t.Fatalf("invalid kubeconfig status = %#v", status)
	}

	// 2. Valid YAML with no contexts
	emptyPath := filepath.Join(t.TempDir(), "empty.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{}, emptyPath); err != nil {
		t.Fatal(err)
	}
	status, err = cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: emptyPath})
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "empty" || status.ContextCount != 0 {
		t.Fatalf("empty kubeconfig status = %#v", status)
	}

	// 3. Contexts exist, current-context unset
	unsetPath := filepath.Join(t.TempDir(), "unset.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		Contexts: map[string]*clientcmdapi.Context{
			"sandbox": {Cluster: "sandbox-cluster", AuthInfo: "sandbox-user", Namespace: "team-a"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"sandbox-cluster": {Server: "https://sandbox.example.test", InsecureSkipTLSVerify: true},
			"unused-cluster":  {Server: "https://unused.example.test", CertificateAuthorityData: []byte("private-ca")},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"sandbox-user": {Token: "private-bearer-token"},
		},
	}, unsetPath); err != nil {
		t.Fatal(err)
	}
	status, err = cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: unsetPath})
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "no_current_context" || status.ContextCount != 1 || status.ActiveContext != "" {
		t.Fatalf("unset current-context status = %#v", status)
	}

	// Selecting the valid context recovers immediately into ready state.
	if err := cluster.SelectContext("sandbox"); err != nil {
		t.Fatalf("SelectContext(sandbox) = %v", err)
	}
	status, err = cluster.KubeconfigStatus()
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "ready" || status.ActiveContext != "sandbox" {
		t.Fatalf("ready status after SelectContext = %#v", status)
	}

	// Verify zero sensitive kubeconfig fields are leaked in JSON status.
	encoded, err := json.Marshal(status)
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"sandbox.example.test", "private-ca", "private-bearer-token", "do-not-touch.example.test", "super-secret-user-token"} {
		if strings.Contains(string(encoded), secret) {
			t.Errorf("KubeconfigStatus leaked sensitive value %q: %s", secret, encoded)
		}
	}

	// 4. Current context points to missing cluster/auth references
	brokenRefPath := filepath.Join(t.TempDir(), "broken-ref.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "broken",
		Contexts: map[string]*clientcmdapi.Context{
			"broken": {Cluster: "missing-cluster", AuthInfo: "missing-user"},
			"valid":  {Cluster: "good-cluster", AuthInfo: "good-user"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"good-cluster": {Server: "https://good.example.test"},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"good-user": {Token: "good-token"},
		},
	}, brokenRefPath); err != nil {
		t.Fatal(err)
	}
	status, err = cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: brokenRefPath})
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "invalid_current_context" || status.ActiveContext != "" || status.CurrentContext != "broken" {
		t.Fatalf("broken-ref status = %#v", status)
	}
	if len(status.Diagnostics) < 2 {
		t.Fatalf("expected cluster + auth diagnostics for broken-ref, got %#v", status.Diagnostics)
	}
	encodedBroken, _ := json.Marshal(status)
	for _, secret := range []string{"good.example.test", "good-token"} {
		if strings.Contains(string(encodedBroken), secret) {
			t.Errorf("broken KubeconfigStatus leaked sensitive value %q: %s", secret, encodedBroken)
		}
	}

	// 5. Explicit missing path clears active clients and NEVER falls back to user config
	explicitMissing := filepath.Join(t.TempDir(), "explicit-missing.yaml")
	status, err = cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: explicitMissing})
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "missing" || status.ActiveContext != "" {
		t.Fatalf("explicit missing status = %#v", status)
	}
	if _, nsErr := cluster.Namespaces(t.Context()); nsErr == nil || nsErr != api.ErrNoActiveContext {
		t.Fatalf("Namespaces after explicit missing reload = %v, want ErrNoActiveContext", nsErr)
	}
}

func TestReloadKubeconfigPicksUpNewlyCreatedFileOnDisk(t *testing.T) {
	home := t.TempDir()
	configPath := filepath.Join(t.TempDir(), "first-run.yaml")
	t.Setenv("HOME", home)
	t.Setenv("KUBECONFIG", configPath)

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	initial, err := cluster.KubeconfigStatus()
	if err != nil || initial.State != "missing" {
		t.Fatalf("initial status = %#v err=%v, want missing", initial, err)
	}

	// User creates kubeconfig after K9k opened, then clicks Reload.
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "local-dev",
		Contexts:       map[string]*clientcmdapi.Context{"local-dev": {Cluster: "local", AuthInfo: "dev", Namespace: "team-a"}},
		Clusters:       map[string]*clientcmdapi.Cluster{"local": {Server: "https://127.0.0.1:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"dev": {Token: "dev-token"}},
	}, configPath); err != nil {
		t.Fatal(err)
	}

	reloaded, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{})
	if err != nil {
		t.Fatal(err)
	}
	if reloaded.State != "ready" || reloaded.ActiveContext != "local-dev" {
		t.Fatalf("reloaded status = %#v, want ready/local-dev", reloaded)
	}
}

func TestDisposableOnlyModeRefusesDefaultAndUserKubePaths(t *testing.T) {
	home := t.TempDir()
	userKubeDir := filepath.Join(home, ".kube")
	if err := os.MkdirAll(userKubeDir, 0o700); err != nil {
		t.Fatal(err)
	}
	userConfigPath := filepath.Join(userKubeDir, "config")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "personal-prod",
		Contexts:       map[string]*clientcmdapi.Context{"personal-prod": {Cluster: "prod", AuthInfo: "prod-user"}},
		Clusters:       map[string]*clientcmdapi.Cluster{"prod": {Server: "https://127.0.0.1:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"prod-user": {Token: "personal-secret"}},
	}, userConfigPath); err != nil {
		t.Fatal(err)
	}

	// Symlink outside ~/.kube pointing into ~/.kube/config must also be rejected.
	symlinkPath := filepath.Join(t.TempDir(), "aliased.yaml")
	if err := os.Symlink(userConfigPath, symlinkPath); err != nil {
		t.Fatal(err)
	}

	disposablePath := filepath.Join(t.TempDir(), "disposable.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "kind-k9k-test",
		Contexts:       map[string]*clientcmdapi.Context{"kind-k9k-test": {Cluster: "kind-k9k-test", AuthInfo: "kind-k9k-test", Namespace: "k9k-fixtures"}},
		Clusters:       map[string]*clientcmdapi.Cluster{"kind-k9k-test": {Server: "https://127.0.0.1:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"kind-k9k-test": {Token: "disposable-token"}},
	}, disposablePath); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", home)
	t.Setenv("KUBECONFIG", "")
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	status, err := cluster.KubeconfigStatus()
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "missing" || status.Source != "disposable" || status.ContextCount != 0 {
		t.Fatalf("disposable status with unset KUBECONFIG = %#v, want missing/disposable", status)
	}
	if contexts, err := cluster.Contexts(); err != nil || len(contexts) != 0 {
		t.Fatalf("disposable contexts = %#v err=%v, want empty", contexts, err)
	}

	if _, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{UseDefault: true}); err == nil {
		t.Fatal("ReloadKubeconfig(UseDefault: true) unexpectedly succeeded in disposable-only mode")
	}
	if _, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: userConfigPath}); err == nil {
		t.Fatal("ReloadKubeconfig(userConfigPath) unexpectedly succeeded in disposable-only mode")
	}
	if _, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: symlinkPath}); err == nil {
		t.Fatal("ReloadKubeconfig(symlinkPath -> ~/.kube/config) unexpectedly succeeded in disposable-only mode")
	}

	ready, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: disposablePath})
	if err != nil {
		t.Fatalf("ReloadKubeconfig(disposablePath) = %v", err)
	}
	if ready.State != "ready" || ready.ActiveContext != "kind-k9k-test" {
		t.Fatalf("disposable ready status = %#v", ready)
	}

	// Verify disposable-only mode refuses external/non-loopback endpoints,
	// proxy-url, exec auth, auth-provider, impersonation, and external cert/token files.
	disallowedCases := []struct {
		name string
		cfg  clientcmdapi.Config
	}{
		{
			name: "remote-dns",
			cfg: clientcmdapi.Config{
				CurrentContext: "ext",
				Contexts:       map[string]*clientcmdapi.Context{"ext": {Cluster: "ext", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"ext": {Server: "https://api.prod.example.com:6443"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {Token: "tok"}},
			},
		},
		{
			name: "lan-ip",
			cfg: clientcmdapi.Config{
				CurrentContext: "lan",
				Contexts:       map[string]*clientcmdapi.Context{"lan": {Cluster: "lan", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"lan": {Server: "https://10.0.0.15:6443"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {Token: "tok"}},
			},
		},
		{
			name: "localhost-hostname",
			cfg: clientcmdapi.Config{
				CurrentContext: "lh",
				Contexts:       map[string]*clientcmdapi.Context{"lh": {Cluster: "lh", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"lh": {Server: "https://localhost:6443"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {Token: "tok"}},
			},
		},
		{
			name: "http-loopback",
			cfg: clientcmdapi.Config{
				CurrentContext: "http",
				Contexts:       map[string]*clientcmdapi.Context{"http": {Cluster: "http", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"http": {Server: "http://127.0.0.1:6443"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {Token: "tok"}},
			},
		},
		{
			name: "proxy-url",
			cfg: clientcmdapi.Config{
				CurrentContext: "prx",
				Contexts:       map[string]*clientcmdapi.Context{"prx": {Cluster: "prx", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"prx": {Server: "https://127.0.0.1:6443", ProxyURL: "http://127.0.0.1:8888"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {Token: "tok"}},
			},
		},
		{
			name: "exec-auth",
			cfg: clientcmdapi.Config{
				CurrentContext: "exec",
				Contexts:       map[string]*clientcmdapi.Context{"exec": {Cluster: "c", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"c": {Server: "https://127.0.0.1:6443"}},
				AuthInfos: map[string]*clientcmdapi.AuthInfo{
					"u": {Exec: &clientcmdapi.ExecConfig{APIVersion: "client.authentication.k8s.io/v1beta1", Command: "/bin/echo"}},
				},
			},
		},
		{
			name: "impersonate",
			cfg: clientcmdapi.Config{
				CurrentContext: "imp",
				Contexts:       map[string]*clientcmdapi.Context{"imp": {Cluster: "c", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"c": {Server: "https://127.0.0.1:6443"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {Token: "tok", Impersonate: "system:admin"}},
			},
		},
		{
			name: "external-token-file",
			cfg: clientcmdapi.Config{
				CurrentContext: "tf",
				Contexts:       map[string]*clientcmdapi.Context{"tf": {Cluster: "c", AuthInfo: "u"}},
				Clusters:       map[string]*clientcmdapi.Cluster{"c": {Server: "https://127.0.0.1:6443"}},
				AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u": {TokenFile: "/tmp/external-token"}},
			},
		},
	}

	for _, tc := range disallowedCases {
		badPath := filepath.Join(t.TempDir(), tc.name+".yaml")
		if err := clientcmd.WriteToFile(tc.cfg, badPath); err != nil {
			t.Fatal(err)
		}
		badStatus, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: badPath})
		if err != nil {
			t.Fatalf("%s: ReloadKubeconfig error = %v", tc.name, err)
		}
		if badStatus.State != "invalid_current_context" || badStatus.ActiveContext != "" {
			t.Fatalf("%s: expected invalid_current_context with no active client, got %#v", tc.name, badStatus)
		}
		if err := cluster.SelectContext(tc.cfg.CurrentContext); err == nil {
			t.Fatalf("%s: SelectContext unexpectedly succeeded in disposable-only mode", tc.name)
		}
	}

	// Explicit IPv6 loopback HTTPS remains allowed in disposable-only mode.
	ipv6Path := filepath.Join(t.TempDir(), "ipv6-disposable.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "kind-k9k-ipv6",
		Contexts:       map[string]*clientcmdapi.Context{"kind-k9k-ipv6": {Cluster: "c6", AuthInfo: "u6"}},
		Clusters:       map[string]*clientcmdapi.Cluster{"c6": {Server: "https://[::1]:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u6": {Token: "tok6"}},
	}, ipv6Path); err != nil {
		t.Fatal(err)
	}
	ipv6Status, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: ipv6Path})
	if err != nil || ipv6Status.State != "ready" || ipv6Status.ActiveContext != "kind-k9k-ipv6" {
		t.Fatalf("ipv6 loopback disposable status = %#v err=%v, want ready", ipv6Status, err)
	}
}

func TestContextMutationsWorkWhenConfigIsNilAfterUnsetReload(t *testing.T) {
	configPath := filepath.Join(t.TempDir(), "unset.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		Contexts: map[string]*clientcmdapi.Context{
			"alpha": {Cluster: "c1", AuthInfo: "u1", Namespace: "ns1"},
			"beta":  {Cluster: "c1", AuthInfo: "u1", Namespace: "ns2"},
		},
		Clusters:  map[string]*clientcmdapi.Cluster{"c1": {Server: "https://127.0.0.1:6443"}},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{"u1": {Token: "tok"}},
	}, configPath); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", t.TempDir())
	t.Setenv("KUBECONFIG", configPath)
	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	// Simulate nil c.config (e.g. before any successful reload or after an invalid reload).
	cluster.mu.Lock()
	cluster.config = nil
	cluster.mu.Unlock()

	if err := cluster.CopyContext("alpha", "gamma", "ns3"); err != nil {
		t.Fatalf("CopyContext with nil config = %v", err)
	}
	if err := cluster.RenameContext("gamma", "delta"); err != nil {
		t.Fatalf("RenameContext with nil config = %v", err)
	}
	if err := cluster.UpdateContextNamespace("delta", "ns4"); err != nil {
		t.Fatalf("UpdateContextNamespace with nil config = %v", err)
	}
	if err := cluster.DeleteContext("delta"); err != nil {
		t.Fatalf("DeleteContext with nil config = %v", err)
	}
}

func TestDisposablePolicyBlockedDiagnosticInStatusAndInspectContext(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("KUBECONFIG", "")
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	externalPath := filepath.Join(t.TempDir(), "external.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "prod-ext",
		Contexts: map[string]*clientcmdapi.Context{
			"prod-ext": {Cluster: "prod-cluster", AuthInfo: "prod-user", Namespace: "INVALID_NS"},
			"exec-ctx": {Cluster: "loopback-cluster", AuthInfo: "exec-user"},
			"tf-ctx":   {Cluster: "loopback-cluster", AuthInfo: "tf-user"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"prod-cluster":     {Server: "https://api.prod.example.com:6443"},
			"loopback-cluster": {Server: "https://127.0.0.1:6443"},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"prod-user": {Token: "top-secret-prod-token"},
			"exec-user": {Exec: &clientcmdapi.ExecConfig{APIVersion: "client.authentication.k8s.io/v1beta1", Command: "/bin/echo"}},
			"tf-user":   {TokenFile: filepath.Join(t.TempDir(), "missing-token-file")},
		},
	}, externalPath); err != nil {
		t.Fatal(err)
	}

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	status, err := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: externalPath})
	if err != nil {
		t.Fatalf("ReloadKubeconfig = %v", err)
	}
	if status.State != "invalid_current_context" {
		t.Fatalf("status.State = %q, want invalid_current_context", status.State)
	}
	var foundStatusBlocked *api.KubeconfigDiagnostic
	for i := range status.Diagnostics {
		if status.Diagnostics[i].Code == "disposable_policy_blocked" {
			foundStatusBlocked = &status.Diagnostics[i]
			break
		}
	}
	if foundStatusBlocked == nil || foundStatusBlocked.Severity != "error" {
		t.Fatalf("expected disposable_policy_blocked error even with namespace warning, got %#v", status.Diagnostics)
	}
	if strings.Contains(foundStatusBlocked.Message, api.ErrContextInvalid.Error()) {
		t.Errorf("disposable_policy_blocked message should not repeat sentinel prefix: %q", foundStatusBlocked.Message)
	}

	for _, ctxName := range []string{"prod-ext", "exec-ctx", "tf-ctx"} {
		inspection, inspectErr := cluster.InspectContext(ctxName)
		if inspectErr != nil {
			t.Fatalf("InspectContext(%q) error = %v", ctxName, inspectErr)
		}
		var foundBlocked *api.KubeconfigDiagnostic
		for i := range inspection.Diagnostics {
			if inspection.Diagnostics[i].Code == "disposable_policy_blocked" {
				foundBlocked = &inspection.Diagnostics[i]
				break
			}
		}
		if foundBlocked == nil || foundBlocked.Severity != "error" {
			t.Fatalf("InspectContext(%q) missing disposable_policy_blocked diagnostic: %#v", ctxName, inspection.Diagnostics)
		}
		if strings.Contains(foundBlocked.Message, api.ErrContextInvalid.Error()) {
			t.Errorf("InspectContext(%q) diagnostic repeated sentinel prefix: %q", ctxName, foundBlocked.Message)
		}
		encoded, _ := json.Marshal(inspection)
		for _, secret := range []string{"api.prod.example.com", "top-secret-prod-token", "/bin/echo", "missing-token-file"} {
			if strings.Contains(string(encoded), secret) {
				t.Errorf("InspectContext(%q) leaked %q: %s", ctxName, secret, encoded)
			}
		}
	}
}

func TestKubeconfigStatusDistinguishesUnreadableFileFromParseError(t *testing.T) {
	home := t.TempDir()
	dirPath := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("KUBECONFIG", dirPath)

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	status, err := cluster.KubeconfigStatus()
	if err != nil {
		t.Fatal(err)
	}
	if status.State != "invalid" {
		t.Fatalf("directory kubeconfig status.State = %q, want invalid", status.State)
	}
	wantError := "Kubeconfig file could not be read. Check file permissions or choose another kubeconfig file."
	if status.Error != wantError {
		t.Fatalf("directory kubeconfig status.Error = %q, want %q", status.Error, wantError)
	}
	if strings.Contains(status.Error, "could not be parsed") {
		t.Errorf("unreadable kubeconfig should not claim YAML parse failure: %q", status.Error)
	}
}

func TestRolloutHistoryWrapsGetAndList403WithResourceActionError(t *testing.T) {
	t.Run("get deployment 403", func(t *testing.T) {
		typed := fake.NewSimpleClientset()
		typed.PrependReactor("get", "deployments", func(clientgotesting.Action) (bool, runtime.Object, error) {
			return true, nil, apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "deployments"}, "web", errors.New("get denied"))
		})
		cluster := &Cluster{typed: typed}
		_, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{
			Group: "apps", Version: "v1", Resource: "deployments", Namespace: "team-a", Name: "web", ExpectedUID: "dep-uid",
		})
		var actionErr *api.ResourceActionError
		if !errors.As(err, &actionErr) {
			t.Fatalf("err = %T (%v), want *api.ResourceActionError", err, err)
		}
		if actionErr.Verb != "get" || actionErr.Resource != "deployments" || actionErr.Name != "web" || !apierrors.IsForbidden(err) {
			t.Fatalf("actionErr = %#v, want get/deployments/web forbidden", actionErr)
		}
	})

	t.Run("list replicasets 403", func(t *testing.T) {
		deployment := &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "web", Namespace: "team-a", UID: types.UID("dep-uid")}}
		typed := fake.NewSimpleClientset(deployment)
		typed.PrependReactor("list", "replicasets", func(clientgotesting.Action) (bool, runtime.Object, error) {
			return true, nil, apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "replicasets"}, "", errors.New("list denied"))
		})
		cluster := &Cluster{typed: typed}
		_, err := cluster.RolloutHistory(context.Background(), api.RolloutHistoryRequest{
			Group: "apps", Version: "v1", Resource: "deployments", Namespace: "team-a", Name: "web", ExpectedUID: "dep-uid",
		})
		var actionErr *api.ResourceActionError
		if !errors.As(err, &actionErr) {
			t.Fatalf("err = %T (%v), want *api.ResourceActionError", err, err)
		}
		if actionErr.Verb != "list" || actionErr.Resource != "replicasets" || actionErr.Name != "" || !apierrors.IsForbidden(err) {
			t.Fatalf("actionErr = %#v, want list/replicasets/empty-name forbidden", actionErr)
		}
	})
}

func TestDisposableOnlyModeBlocksRealUserHomeAndTildeKubePaths(t *testing.T) {
	currentUser, err := user.Current()
	if err != nil || strings.TrimSpace(currentUser.HomeDir) == "" {
		t.Skipf("user.Current unavailable: %v", err)
	}
	realHome := currentUser.HomeDir
	isoHome := t.TempDir()

	t.Setenv("HOME", isoHome)
	t.Setenv("KUBECONFIG", "")
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	blockedPaths := []string{
		filepath.Join(realHome, ".kube", "config"),
		filepath.Join(realHome, ".config", "..", ".kube", "config"),
		"~/.kube/config",
		"~/.kube",
		"~/.config/../.kube/config",
	}
	for _, candidate := range blockedPaths {
		if !isPathWithinUserKubeDir(candidate) {
			t.Errorf("isPathWithinUserKubeDir(%q) = false, want true", candidate)
		}
	}

	safeDisposable := filepath.Join(t.TempDir(), "disposable.yaml")
	if isPathWithinUserKubeDir(safeDisposable) {
		t.Errorf("isPathWithinUserKubeDir(%q) = true, want false", safeDisposable)
	}

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	for _, candidate := range []string{filepath.Join(realHome, ".kube", "config"), "~/.kube/config"} {
		if _, reloadErr := cluster.ReloadKubeconfig(api.KubeconfigReloadRequest{Path: candidate}); !errors.Is(reloadErr, api.ErrKubeconfigInvalid) {
			t.Errorf("ReloadKubeconfig(%q) err = %v, want ErrKubeconfigInvalid", candidate, reloadErr)
		}
	}

	// KUBECONFIG pointing at ~/.kube/config or realHome/.kube/config must be
	// ignored cleanly in disposable-only mode without reading real home.
	for _, envVal := range []string{"~/.kube/config", filepath.Join(realHome, ".kube", "config")} {
		t.Setenv("KUBECONFIG", envVal)
		isolated, newErr := New()
		if newErr != nil {
			t.Fatal(newErr)
		}
		status, statusErr := isolated.KubeconfigStatus()
		if statusErr != nil {
			t.Fatal(statusErr)
		}
		if status.State != "missing" || status.Source != "disposable" || len(status.Paths) != 0 {
			t.Errorf("KUBECONFIG=%q status = %#v, want missing/disposable with empty paths", envVal, status)
		}
		if contexts, ctxErr := isolated.Contexts(); ctxErr != nil || len(contexts) != 0 {
			t.Errorf("KUBECONFIG=%q contexts = %#v err=%v, want empty", envVal, contexts, ctxErr)
		}
	}
}

func TestDiagnosticRedactionScrubsSecretsTokensPEMAndEndpoints(t *testing.T) {
	raw := "yaml error near https://api.prod.example.com:6443/v1 token: super-secret-token-123 password=\"hunter2\" Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.sig -----BEGIN RSA PRIVATE KEY-----\nsecond line secret"
	redacted := redactSensitiveDiagnosticText(raw)
	for _, sensitive := range []string{
		"api.prod.example.com",
		"super-secret-token-123",
		"hunter2",
		"eyJhbGciOiJIUzI1NiJ9",
		"BEGIN RSA PRIVATE KEY",
		"second line secret",
	} {
		if strings.Contains(redacted, sensitive) {
			t.Errorf("redactSensitiveDiagnosticText leaked %q in %q", sensitive, redacted)
		}
	}
	if !strings.Contains(redacted, "[REDACTED]") || !strings.Contains(redacted, "[redacted-endpoint]") {
		t.Errorf("expected explicit redaction markers in %q", redacted)
	}

	// Malformed kubeconfig containing sensitive fields must not leak secrets via KubeconfigStatus or Contexts.
	malformedPath := filepath.Join(t.TempDir(), "malformed-secret.yaml")
	malformed := "apiVersion: v1\nclusters:\n  - cluster: { server: https://secret-cluster.example.test:6443, token: inline-canary-token-999\n"
	if err := os.WriteFile(malformedPath, []byte(malformed), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", t.TempDir())
	t.Setenv("KUBECONFIG", malformedPath)
	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	status, err := cluster.KubeconfigStatus()
	if err != nil {
		t.Fatal(err)
	}
	encoded, _ := json.Marshal(status)
	for _, canary := range []string{"secret-cluster.example.test", "inline-canary-token-999"} {
		if strings.Contains(string(encoded), canary) {
			t.Errorf("malformed KubeconfigStatus leaked %q: %s", canary, encoded)
		}
	}
	if _, ctxErr := cluster.Contexts(); ctxErr != nil {
		for _, canary := range []string{"secret-cluster.example.test", "inline-canary-token-999"} {
			if strings.Contains(ctxErr.Error(), canary) {
				t.Errorf("Contexts() error leaked %q: %v", canary, ctxErr)
			}
		}
	}
}

func TestSelectContextBrokenRefsEmptyServerAndDisposableErrorsPreserveLiveClients(t *testing.T) {
	configPath := filepath.Join(t.TempDir(), "contexts.yaml")
	missingTokenFile := filepath.Join(t.TempDir(), "sentinel-external-token-file")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "working",
		Contexts: map[string]*clientcmdapi.Context{
			"working":           {Cluster: "loopback", AuthInfo: "good-user", Namespace: "team-a"},
			"k9k-broken-ref":    {Cluster: "missing-cluster", AuthInfo: "missing-user", Namespace: "team-a"},
			"missing-user-only": {Cluster: "loopback", AuthInfo: "missing-user", Namespace: "team-a"},
			"empty-server":      {Cluster: "no-server-cluster", AuthInfo: "good-user"},
			"token-file-ctx":    {Cluster: "loopback", AuthInfo: "file-user"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"loopback":          {Server: "https://127.0.0.1:6443"},
			"no-server-cluster": {Server: ""},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"good-user": {Token: "synthetic-loopback-token"},
			"file-user": {TokenFile: missingTokenFile},
		},
	}, configPath); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", t.TempDir())
	t.Setenv("KUBECONFIG", configPath)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}
	status, err := cluster.KubeconfigStatus()
	if err != nil || status.State != "ready" || status.ActiveContext != "working" {
		t.Fatalf("initial status = %#v err=%v, want ready/working", status, err)
	}
	originalTyped := cluster.typed

	// InspectContext detects empty server endpoint without exposing endpoints.
	emptyServerInspection, err := cluster.InspectContext("empty-server")
	if err != nil {
		t.Fatal(err)
	}
	hasEmptyServerDiag := false
	for _, diag := range emptyServerInspection.Diagnostics {
		if diag.Code == "cluster_server_empty" && diag.Severity == "error" {
			hasEmptyServerDiag = true
		}
	}
	if !hasEmptyServerDiag {
		t.Fatalf("InspectContext(empty-server) missing cluster_server_empty diagnostic: %#v", emptyServerInspection.Diagnostics)
	}

	// Selecting k9k-broken-ref names missing-cluster & missing-user cleanly (not KUBERNETES_MASTER).
	if err := cluster.SelectContext("k9k-broken-ref"); !errors.Is(err, api.ErrContextInvalid) {
		t.Fatalf("SelectContext(k9k-broken-ref) = %v, want ErrContextInvalid", err)
	} else {
		msg := err.Error()
		if !strings.Contains(msg, "missing-cluster") || !strings.Contains(msg, "missing-user") {
			t.Errorf("broken-ref error should name missing-cluster and missing-user, got: %q", msg)
		}
		if strings.Contains(msg, "KUBERNETES_MASTER") {
			t.Errorf("broken-ref error should not expose confusing KUBERNETES_MASTER hint: %q", msg)
		}
	}

	// Selecting a context with valid cluster but missing user fails cleanly instead of connecting anonymously.
	if err := cluster.SelectContext("missing-user-only"); !errors.Is(err, api.ErrContextInvalid) || !strings.Contains(err.Error(), "missing-user") {
		t.Fatalf("SelectContext(missing-user-only) = %v, want ErrContextInvalid naming missing-user", err)
	}

	// Selecting a cluster with empty server fails with ErrContextInvalid.
	if err := cluster.SelectContext("empty-server"); !errors.Is(err, api.ErrContextInvalid) || !strings.Contains(err.Error(), "no server endpoint") {
		t.Fatalf("SelectContext(empty-server) = %v, want ErrContextInvalid naming missing server endpoint", err)
	}

	// In disposable-only mode, selecting a context with a missing external tokenFile
	// must fail on disposable policy without leaking the external file path.
	if err := cluster.SelectContext("token-file-ctx"); !errors.Is(err, api.ErrContextInvalid) {
		t.Fatalf("SelectContext(token-file-ctx) = %v, want ErrContextInvalid", err)
	} else {
		if !strings.Contains(err.Error(), "external credential file paths") {
			t.Errorf("token-file-ctx error = %q, want disposable external credential policy reason", err.Error())
		}
		if strings.Contains(err.Error(), "sentinel-external-token-file") {
			t.Errorf("token-file-ctx error leaked external path: %q", err.Error())
		}
	}

	// Every rejected context switch must leave the live "working" client untouched.
	if cluster.typed != originalTyped {
		t.Fatal("failed context selections replaced live typed client")
	}
	afterStatus, err := cluster.KubeconfigStatus()
	if err != nil || afterStatus.State != "ready" || afterStatus.ActiveContext != "working" {
		t.Fatalf("status after failed selections = %#v err=%v, want ready/working", afterStatus, err)
	}
}

func TestContextNamespaceMutationsValidateDNS1123(t *testing.T) {
	configPath := filepath.Join(t.TempDir(), "ns-validate.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "dev",
		Contexts: map[string]*clientcmdapi.Context{
			"dev": {Cluster: "c1", AuthInfo: "u1", Namespace: "team-a"},
		},
		Clusters:  map[string]*clientcmdapi.Cluster{"c1": {Server: "https://127.0.0.1:6443"}},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{"u1": {Token: "tok"}},
	}, configPath); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", t.TempDir())
	t.Setenv("KUBECONFIG", configPath)
	cluster, err := New()
	if err != nil {
		t.Fatal(err)
	}

	if err := cluster.UpdateContextNamespace("dev", "INVALID_NS"); err == nil {
		t.Fatal("UpdateContextNamespace unexpectedly accepted invalid DNS-1123 label")
	}
	if err := cluster.CopyContext("dev", "dev-bad", "-bad-ns"); err == nil {
		t.Fatal("CopyContext unexpectedly accepted invalid DNS-1123 label")
	}
	if err := cluster.UpdateContextNamespace("dev", "team-b"); err != nil {
		t.Fatalf("UpdateContextNamespace(team-b) = %v", err)
	}
	if err := cluster.CopyContext("dev", "dev-default", ""); err != nil {
		t.Fatalf("CopyContext with empty default namespace = %v", err)
	}
}

func TestDisposableOnlyModeDanglingSymlinkCaseVariantEmptyAuthInfoAndProxy(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:9999")

	// 1. Dangling symlink pointing into ~/.kube/does-not-exist must be rejected (G2-01).
	dangling := filepath.Join(t.TempDir(), "dangling.yaml")
	target := filepath.Join(home, ".kube", "does-not-exist")
	if err := os.Symlink(target, dangling); err != nil {
		t.Fatal(err)
	}
	if err := validateDisposablePath(dangling); err == nil {
		t.Fatalf("validateDisposablePath(%q -> %q) unexpectedly allowed dangling symlink into ~/.kube", dangling, target)
	}

	// 2. Case-variant ~/.KUBE/config must be rejected on macOS (G2-01).
	if goruntime.GOOS == "darwin" {
		upperKube := filepath.Join(home, ".KUBE", "config")
		if err := validateDisposablePath(upperKube); err == nil {
			t.Fatalf("validateDisposablePath(%q) unexpectedly allowed case-variant ~/.KUBE/config", upperKube)
		}
		if err := validateDisposablePath("~/.KUBE/config"); err == nil {
			t.Fatal("validateDisposablePath(~/.KUBE/config) unexpectedly allowed tilde case-variant")
		}
	}

	// 3. Empty-keyed AuthInfo "" with Exec plugin or TokenFile must be rejected (G2-08).
	execCfg := &clientcmdapi.Config{
		CurrentContext: "dev",
		Contexts:       map[string]*clientcmdapi.Context{"dev": {Cluster: "c1", AuthInfo: ""}},
		Clusters:       map[string]*clientcmdapi.Cluster{"c1": {Server: "https://127.0.0.1:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"": {Exec: &clientcmdapi.ExecConfig{Command: "/bin/echo"}}},
	}
	if err := validateDisposableClientConfig(execCfg, "dev", nil); err == nil {
		t.Fatal("empty-keyed AuthInfo with Exec plugin was unexpectedly allowed")
	}
	tokenFileCfg := &clientcmdapi.Config{
		CurrentContext: "dev",
		Contexts:       map[string]*clientcmdapi.Context{"dev": {Cluster: "c1", AuthInfo: ""}},
		Clusters:       map[string]*clientcmdapi.Cluster{"c1": {Server: "https://127.0.0.1:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"": {TokenFile: "/tmp/secret-token"}},
	}
	if err := validateDisposableClientConfig(tokenFileCfg, "dev", nil); err == nil {
		t.Fatal("empty-keyed AuthInfo with TokenFile was unexpectedly allowed")
	}

	// 4. restConfig.Proxy must override environment HTTPS_PROXY and return (nil, nil) (G2-02).
	validCfg := &clientcmdapi.Config{
		CurrentContext: "dev",
		Contexts:       map[string]*clientcmdapi.Context{"dev": {Cluster: "c1", AuthInfo: "u1"}},
		Clusters:       map[string]*clientcmdapi.Cluster{"c1": {Server: "https://127.0.0.1:6443"}},
		AuthInfos:      map[string]*clientcmdapi.AuthInfo{"u1": {Token: "tok"}},
	}
	rc := &rest.Config{Host: "https://127.0.0.1:6443"}
	if err := validateDisposableClientConfig(validCfg, "dev", rc); err != nil {
		t.Fatalf("validateDisposableClientConfig(validCfg) = %v", err)
	}
	if rc.Proxy == nil {
		t.Fatal("validateDisposableClientConfig must install non-nil Proxy returning (nil, nil)")
	}
	reqURL, _ := url.Parse("https://127.0.0.1:6443/api/v1/pods")
	proxyURL, err := rc.Proxy(&http.Request{URL: reqURL})
	if err != nil || proxyURL != nil {
		t.Fatalf("rc.Proxy() = (%v, %v), want (nil, nil)", proxyURL, err)
	}
}
