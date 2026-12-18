package kube_test

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/kube"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	"k8s.io/client-go/tools/clientcmd"
	clientcmdapi "k8s.io/client-go/tools/clientcmd/api"
)

// TestLocalFakeAPIServerPermissionRecoveryFlow exercises real client-go +
// kube.Cluster + api.Server against a local loopback httptest.Server with
// synthetic multi-context kubeconfig (admin, namespace-scoped least-privilege,
// and expired-token personas) and zero access to user config.
func TestLocalFakeAPIServerPermissionRecoveryFlow(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get("Authorization")
		w.Header().Set("Content-Type", "application/json")

		if auth == "Bearer expired-token" {
			writeKubeStatus(w, http.StatusUnauthorized, "Unauthorized", "Unauthorized: bearer token expired", "", "", "")
			return
		}

		isRestricted := auth == "Bearer restricted-token"

		switch {
		case r.URL.Path == "/api":
			_, _ = w.Write([]byte(`{"kind":"APIVersions","versions":["v1"]}`))
		case r.URL.Path == "/apis":
			_, _ = w.Write([]byte(`{"kind":"APIGroupList","apiVersion":"v1","groups":[{"name":"apps","versions":[{"groupVersion":"apps/v1","version":"v1"}],"preferredVersion":{"groupVersion":"apps/v1","version":"v1"}}]}`))
		case r.URL.Path == "/api/v1":
			_, _ = w.Write([]byte(`{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"pods","singularName":"pod","namespaced":true,"kind":"Pod","verbs":["get","list","watch"]},{"name":"namespaces","singularName":"namespace","namespaced":false,"kind":"Namespace","verbs":["get","list"]},{"name":"events","singularName":"event","namespaced":true,"kind":"Event","verbs":["get","list"]}]}`))
		case r.URL.Path == "/apis/apps/v1":
			_, _ = w.Write([]byte(`{"kind":"APIResourceList","groupVersion":"apps/v1","resources":[{"name":"deployments","singularName":"deployment","namespaced":true,"kind":"Deployment","verbs":["get","list","watch","update"]},{"name":"replicasets","singularName":"replicaset","namespaced":true,"kind":"ReplicaSet","verbs":["get","list"]}]}`))

		case r.URL.Path == "/api/v1/namespaces":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `namespaces is forbidden: User "restricted" cannot list resource "namespaces" in API group "" at the cluster scope`, "", "namespaces", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"NamespaceList","items":[{"metadata":{"name":"default"}},{"metadata":{"name":"team-a"}}]}`))

		case r.URL.Path == "/api/v1/pods":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `pods is forbidden: User "restricted" cannot list resource "pods" in API group "" at the cluster scope`, "", "pods", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"PodList","metadata":{"resourceVersion":"10"},"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1"},"status":{"phase":"Running"}}]}`))

		case r.URL.Path == "/api/v1/namespaces/team-a/pods":
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"PodList","metadata":{"resourceVersion":"11"},"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1"},"status":{"phase":"Running"}}]}`))

		case r.URL.Path == "/api/v1/namespaces/team-a/pods/web-0":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `pods "web-0" is forbidden: User "restricted" cannot get resource "pods" in API group "" in the namespace "team-a"`, "", "pods", "web-0")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"Pod","metadata":{"name":"web-0","namespace":"team-a","uid":"pod-uid-1"},"spec":{"containers":[{"name":"web","image":"nginx:1.27"}]},"status":{"phase":"Running"}}`))

		case r.URL.Path == "/api/v1/namespaces/team-a/pods/web-0/log":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `pods "web-0" is forbidden: User "restricted" cannot get resource "pods/log" in API group "" in the namespace "team-a"`, "", "pods", "web-0")
				return
			}
			w.Header().Set("Content-Type", "text/plain")
			_, _ = w.Write([]byte("2026-12-16T00:00:00Z ready\n"))

		case r.URL.Path == "/api/v1/namespaces/team-a/events":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `events is forbidden: User "restricted" cannot list resource "events" in API group "" in the namespace "team-a"`, "", "events", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"v1","kind":"EventList","items":[{"metadata":{"name":"ev-1","namespace":"team-a"},"type":"Normal","reason":"Started","message":"Started container web","count":1}]}`))

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/deployments/web":
			_, _ = w.Write([]byte(`{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"team-a","uid":"dep-uid-1","annotations":{"deployment.kubernetes.io/revision":"2"}}}`))

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/replicasets":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `replicasets.apps is forbidden: User "restricted" cannot list resource "replicasets" in API group "apps" in the namespace "team-a"`, "apps", "replicasets", "")
				return
			}
			_, _ = w.Write([]byte(`{"apiVersion":"apps/v1","kind":"ReplicaSetList","items":[{"metadata":{"name":"web-rev1","namespace":"team-a","uid":"rs-1","annotations":{"deployment.kubernetes.io/revision":"1"},"ownerReferences":[{"apiVersion":"apps/v1","kind":"Deployment","name":"web","uid":"dep-uid-1","controller":true}]},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.26"}]}}},"status":{"replicas":0}}]}`))

		case r.URL.Path == "/apis/metrics.k8s.io/v1beta1/namespaces/team-a/pods/web-0":
			if isRestricted {
				writeKubeStatus(w, http.StatusForbidden, "Forbidden", `pods.metrics.k8s.io "web-0" is forbidden`, "metrics.k8s.io", "pods", "web-0")
				return
			}
			writeKubeStatus(w, http.StatusNotFound, "NotFound", "the server could not find the requested resource", "metrics.k8s.io", "pods", "web-0")

		default:
			writeKubeStatus(w, http.StatusNotFound, "NotFound", "unexpected test path "+r.URL.Path, "", "", "")
		}
	}))
	defer server.Close()

	home := t.TempDir()
	kubeconfigPath := filepath.Join(t.TempDir(), "synthetic-kubeconfig.yaml")
	if err := clientcmd.WriteToFile(clientcmdapi.Config{
		CurrentContext: "restricted",
		Contexts: map[string]*clientcmdapi.Context{
			"restricted": {Cluster: "fake", AuthInfo: "restricted", Namespace: "team-a"},
			"admin":      {Cluster: "fake", AuthInfo: "admin", Namespace: "team-a"},
			"expired":    {Cluster: "fake", AuthInfo: "expired", Namespace: "team-a"},
		},
		Clusters: map[string]*clientcmdapi.Cluster{
			"fake": {Server: server.URL, InsecureSkipTLSVerify: true},
		},
		AuthInfos: map[string]*clientcmdapi.AuthInfo{
			"restricted": {Token: "restricted-token"},
			"admin":      {Token: "admin-token"},
			"expired":    {Token: "expired-token"},
		},
	}, kubeconfigPath); err != nil {
		t.Fatal(err)
	}

	t.Setenv("HOME", home)
	t.Setenv("KUBECONFIG", kubeconfigPath)

	cluster, err := kube.New()
	if err != nil {
		t.Fatal(err)
	}

	requests := []protocol.Request{
		{Version: 1, ID: "ro-on", Operation: "policy.readOnly", Params: json.RawMessage(`{"enabled":true}`)},
		{Version: 1, ID: "status", Operation: "kubeconfig.status"},
		{Version: 1, ID: "ns-denied", Operation: "namespace.list"},
		{Version: 1, ID: "pods-all-denied", Operation: "resource.listPage", Params: json.RawMessage(`{"gvr":"v1/pods","namespaced":true,"namespace":""}`)},
		{Version: 1, ID: "pods-ns-ok", Operation: "resource.listPage", Params: json.RawMessage(`{"gvr":"v1/pods","namespaced":true,"namespace":"team-a"}`)},
		{Version: 1, ID: "pod-get-denied", Operation: "resource.get", Params: json.RawMessage(`{"gvr":"v1/pods","namespaced":true,"namespace":"team-a","name":"web-0"}`)},
		{Version: 1, ID: "events-denied", Operation: "resource.events", Params: json.RawMessage(`{"namespace":"team-a","uid":"pod-uid-1"}`)},
		{Version: 1, ID: "metrics-denied", Operation: "metrics.list", Params: json.RawMessage(`{"resource":"pods","namespace":"team-a","name":"web-0"}`)},
		{Version: 1, ID: "logs-denied", Operation: "logs.open", StreamID: "l1", Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","follow":false}`)},
		{Version: 1, ID: "rollout-denied", Operation: "rollout.history", Params: json.RawMessage(`{"group":"apps","version":"v1","resource":"deployments","namespace":"team-a","name":"web","expectedUID":"dep-uid-1"}`)},
		{Version: 1, ID: "switch-expired", Operation: "context.select", Params: json.RawMessage(`{"name":"expired"}`)},
		{Version: 1, ID: "disc-unauth", Operation: "discovery.list"},
		{Version: 1, ID: "switch-admin", Operation: "context.select", Params: json.RawMessage(`{"name":"admin"}`)},
		{Version: 1, ID: "ns-ok", Operation: "namespace.list"},
		{Version: 1, ID: "logs-ok", Operation: "logs.open", StreamID: "l2", Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","follow":false}`)},
		{Version: 1, ID: "rollout-ok", Operation: "rollout.history", Params: json.RawMessage(`{"group":"apps","version":"v1","resource":"deployments","namespace":"team-a","name":"web","expectedUID":"dep-uid-1"}`)},
		{Version: 1, ID: "metrics-unavail", Operation: "metrics.list", Params: json.RawMessage(`{"resource":"pods","namespace":"team-a","name":"web-0"}`)},
	}

	inReader, inWriter := io.Pipe()
	outBuf := newSyncBuffer()
	apiServer := api.NewServer(cluster, inReader, outBuf)
	done := make(chan error, 1)
	go func() { done <- apiServer.Run(context.Background()) }()

	envelopes := map[string]protocol.Envelope{}
	for _, req := range requests {
		line, err := json.Marshal(req)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := inWriter.Write(append(line, '\n')); err != nil {
			t.Fatal(err)
		}
		envelopes[req.ID] = waitForResponseID(t, outBuf, req.ID)
	}
	_ = inWriter.Close()
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	checkCategory := func(id, wantCategory, wantResource string) {
		t.Helper()
		env := envelopes[id]
		if env.Error == nil {
			t.Fatalf("%s expected error, got result=%#v", id, env.Result)
		}
		details, ok := env.Error.Details.(map[string]any)
		if !ok {
			t.Fatalf("%s missing details: %#v", id, env.Error)
		}
		if details["category"] != wantCategory {
			t.Errorf("%s category = %v, want %q (msg=%q)", id, details["category"], wantCategory, env.Error.Message)
		}
		if wantResource != "" && details["resource"] != wantResource {
			t.Errorf("%s resource = %v, want %q", id, details["resource"], wantResource)
		}
	}

	checkCategory("ns-denied", "forbidden", "namespaces")
	checkCategory("pods-all-denied", "forbidden", "pods")
	if envelopes["pods-ns-ok"].Error != nil {
		t.Fatalf("namespace-scoped pods list failed: %#v", envelopes["pods-ns-ok"].Error)
	}
	checkCategory("pod-get-denied", "forbidden", "pods")
	checkCategory("events-denied", "forbidden", "events")
	checkCategory("metrics-denied", "forbidden", "pods")
	checkCategory("logs-denied", "forbidden", "pods")
	checkCategory("rollout-denied", "forbidden", "replicasets")
	if envelopes["switch-expired"].Error != nil {
		t.Fatalf("switch-expired in read-only mode failed: %#v", envelopes["switch-expired"].Error)
	}
	checkCategory("disc-unauth", "unauthorized", "discovery")
	if envelopes["switch-admin"].Error != nil {
		t.Fatalf("switch-admin in read-only mode failed: %#v", envelopes["switch-admin"].Error)
	}
	if envelopes["ns-ok"].Error != nil || envelopes["logs-ok"].Error != nil || envelopes["rollout-ok"].Error != nil {
		t.Fatalf("admin recovery failed: ns=%#v logs=%#v rollout=%#v", envelopes["ns-ok"].Error, envelopes["logs-ok"].Error, envelopes["rollout-ok"].Error)
	}
	if got := envelopes["metrics-unavail"].Error; got == nil || got.Code != "metrics_unavailable" {
		t.Fatalf("metrics 404 = %#v, want metrics_unavailable", got)
	}
}

func writeKubeStatus(w http.ResponseWriter, code int, reason, message, group, kind, name string) {
	w.WriteHeader(code)
	payload := map[string]any{
		"kind":       "Status",
		"apiVersion": "v1",
		"status":     "Failure",
		"message":    message,
		"reason":     reason,
		"code":       code,
	}
	if kind != "" || group != "" || name != "" {
		payload["details"] = map[string]any{"group": group, "kind": kind, "name": name}
	}
	_ = json.NewEncoder(w).Encode(payload)
}

type syncBuffer struct {
	mu     sync.Mutex
	buf    bytes.Buffer
	notify chan struct{}
}

func newSyncBuffer() *syncBuffer {
	return &syncBuffer{notify: make(chan struct{}, 1)}
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	n, err := b.buf.Write(p)
	b.mu.Unlock()
	select {
	case b.notify <- struct{}{}:
	default:
	}
	return n, err
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func waitForResponseID(t *testing.T, out *syncBuffer, id string) protocol.Envelope {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		for _, line := range strings.Split(out.String(), "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			var env protocol.Envelope
			if err := json.Unmarshal([]byte(line), &env); err != nil {
				continue
			}
			if env.Type == "response" && env.ID == id {
				return env
			}
		}
		select {
		case <-out.notify:
		case <-deadline:
			t.Fatalf("timed out waiting for response %q; output=%s", id, out.String())
		}
	}
}
