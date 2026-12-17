package kube

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/k9k-app/k9k/backend/internal/api"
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
