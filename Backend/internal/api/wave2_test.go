package api

import (
	"context"
	"encoding/json"
	"io"
	"strings"
	"testing"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	corev1 "k8s.io/api/core/v1"
	eventsv1 "k8s.io/api/events/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/watch"
)

func TestExecInputCloseInputDrainsBufferedChunksBeforeEOF(t *testing.T) {
	in := newExecInput()
	if err := in.Enqueue([]byte("first-")); err != nil {
		t.Fatal(err)
	}
	if err := in.Enqueue([]byte("second")); err != nil {
		t.Fatal(err)
	}
	in.CloseInput()

	// Writes after CloseInput must be rejected.
	if err := in.Enqueue([]byte("late")); err != io.ErrClosedPipe {
		t.Fatalf("Enqueue after CloseInput = %v, want io.ErrClosedPipe", err)
	}

	got, err := io.ReadAll(in)
	if err != nil {
		t.Fatalf("ReadAll error = %v", err)
	}
	if string(got) != "first-second" {
		t.Fatalf("drained = %q, want %q", string(got), "first-second")
	}
}

func TestParseManifestYAMLDocumentsSkipsMultilineComments(t *testing.T) {
	source := `# leading comment
# second comment line
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
---
# trailing comment
# another comment
`
	docs, err := parseManifestYAMLDocuments(source)
	if err != nil {
		t.Fatalf("parseManifestYAMLDocuments() error = %v", err)
	}
	if len(docs) != 1 {
		t.Fatalf("docs = %d, want 1: %#v", len(docs), docs)
	}
}

func TestManifestOperationErrorClassifiesNotFoundAndServerErrors(t *testing.T) {
	notFound := apierrors.NewNotFound(schema.GroupResource{Resource: "configmaps"}, "missing")
	if opErr := manifestOperationError(notFound, "apply", errorContext{}); opErr.code != protocol.ErrCodeKubernetesError {
		t.Fatalf("404 code = %q, want kubernetes_error", opErr.code)
	}
	serverErr := apierrors.NewServiceUnavailable("down")
	if opErr := manifestOperationError(serverErr, "apply", errorContext{}); opErr.code != protocol.ErrCodeKubernetesError {
		t.Fatalf("503 code = %q, want kubernetes_error", opErr.code)
	}
}

func TestManifestDiffPathBracketsDottedKeys(t *testing.T) {
	got := manifestDiffPathChild("$.metadata.annotations", "example.com/owner")
	want := `$.metadata.annotations["example.com/owner"]`
	if got != want {
		t.Fatalf("manifestDiffPathChild = %q, want %q", got, want)
	}
}

func TestServerEventsWatchStreamsEventsAndErrors(t *testing.T) {
	watcher := newContextWatch()
	client := &fakeCluster{eventWatcher: watcher}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "ev-watch", Operation: protocol.OpEventsWatch, StreamID: "events-1",
		Params: json.RawMessage(`{"namespace":"demo"}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "ev-watch", "response") && hasEnvelope(values, "", protocol.EventEventsWatchStarted)
	})
	watcher.send(watch.Event{Type: watch.Added, Object: &eventsv1.Event{ObjectMeta: metav1.ObjectMeta{Namespace: "demo"}, Reason: "Pulled", Note: "ok"}})
	watcher.send(watch.Event{Type: watch.Added, Object: &corev1.Event{ObjectMeta: metav1.ObjectMeta{Namespace: "demo"}, Reason: "Started", Message: "running"}})
	watcher.send(watch.Event{Type: watch.Error, Object: &metav1.Status{Message: "Bearer secret-tok-123"}})
	watcher.Stop()
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return countEnvelopes(values, protocol.EventEventsWatchEvent) >= 2 &&
			hasEnvelope(values, "", protocol.EventEventsWatchError) &&
			hasEnvelope(values, "", protocol.EventEventsWatchClosed)
	})
	_ = inputWriter.Close()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if strings.Contains(output.String(), "secret-tok-123") {
		t.Fatalf("events.watch leaked secret: %s", output.String())
	}
}

func TestServerPortForwardResolveServiceAndScaleCapAndPreconditions(t *testing.T) {
	client := &fakeCluster{
		object: &unstructured.Unstructured{Object: map[string]any{
			"apiVersion": "apps/v1", "kind": "Deployment",
			"metadata": map[string]any{"name": "web", "namespace": "demo", "uid": "uid-1", "resourceVersion": "rv-1"},
		}},
		serviceForwardRes: ServiceForwardTarget{Namespace: "demo", Service: "web", Pod: "web-0", ServicePort: 80, TargetPort: 8080},
	}
	responses := runRequests(t, client,
		request("pf-resolve", protocol.OpPortForwardResolveSvc, map[string]any{"namespace": "demo", "service": "web", "servicePort": 80}),
		request("scale-cap", protocol.OpResourceScale, map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "web", "replicas": 20000}),
		request("bad-gvr", protocol.OpResourceList, map[string]any{"gvr": "a/b/c/d", "namespace": "demo"}),
		request("del-mismatch", protocol.OpResourceDelete, map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "web", "confirm": true, "expectedUID": "wrong-uid"}),
		request("patch-rv-mismatch", protocol.OpResourcePatch, map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "web", "patch": map[string]any{}, "expectedResourceVersion": "rv-old"}),
	)
	target := decodeResult[ServiceForwardTarget](t, envelopeByID(t, responses, "pf-resolve").Result)
	if target.Pod != "web-0" || target.TargetPort != 8080 {
		t.Fatalf("resolve target = %#v", target)
	}
	if env := envelopeByID(t, responses, "scale-cap"); env.Error == nil || env.Error.Code != protocol.ErrCodeInvalidParams {
		t.Fatalf("scale-cap = %#v, want invalid_params", env)
	}
	if env := envelopeByID(t, responses, "bad-gvr"); env.Error == nil || env.Error.Code != protocol.ErrCodeInvalidParams {
		t.Fatalf("bad-gvr = %#v, want invalid_params", env)
	}
	if env := envelopeByID(t, responses, "del-mismatch"); env.Error == nil || env.Error.Code != protocol.ErrCodeIdentityMismatch {
		t.Fatalf("del-mismatch = %#v, want identity_mismatch", env)
	}
	if env := envelopeByID(t, responses, "patch-rv-mismatch"); env.Error == nil || env.Error.Code != protocol.ErrCodeManifestConflict {
		t.Fatalf("patch-rv-mismatch = %#v, want manifest_conflict", env)
	}
}

func TestServerContextSelectUnknownTargetPreservesActiveStreams(t *testing.T) {
	client := &fakeCluster{
		contexts: []Context{{Name: "dev", Cluster: "dev-cluster", User: "alice", Active: true}},
	}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	cancelled := false
	_, _ = server.registerStreamWithToken("active-watch", "watch", func() { cancelled = true })

	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "sel-bad", Operation: protocol.OpContextSelect,
		Params: json.RawMessage(`{"name":"does-not-exist"}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "sel-bad", "response")
	})

	if cancelled {
		t.Fatal("selecting an unknown context must not cancel active streams")
	}
	if got := testActiveStreamCount(server); got != 1 {
		t.Fatalf("active stream count = %d, want 1", got)
	}
	resp := envelopeByID(t, decodeEnvelopes(t, output.String()), "sel-bad")
	if resp.Error == nil || resp.Error.Code != protocol.ErrCodeKubernetesError {
		t.Fatalf("unknown context response = %#v, want kubernetes_error", resp)
	}
	details, _ := resp.Error.Details.(map[string]any)
	if details["category"] != protocol.ErrCategoryContextInvalid {
		t.Fatalf("unknown context details = %#v, want context_invalid", details)
	}

	_ = inputWriter.Close()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestServerDiscoveryListBackwardsCompatAndIncludeWarnings(t *testing.T) {
	client := &fakeCluster{
		discovery:         []ResourceType{{Version: "v1", Resource: "pods", Kind: "Pod", Namespaced: true}},
		discoveryWarnings: []string{"Could not discover API group custom.example.io/v1: unavailable"},
	}
	responses := runRequests(t, client,
		request("disc-default", protocol.OpDiscoveryList, nil),
		request("disc-warn", protocol.OpDiscoveryList, map[string]any{"includeWarnings": true}),
	)

	resources := decodeResult[[]ResourceType](t, envelopeByID(t, responses, "disc-default").Result)
	if len(resources) != 1 || resources[0].Resource != "pods" {
		t.Fatalf("default discovery.list = %#v", resources)
	}
	withWarnings := decodeResult[DiscoveryResult](t, envelopeByID(t, responses, "disc-warn").Result)
	if len(withWarnings.Resources) != 1 || len(withWarnings.Warnings) != 1 || !strings.Contains(withWarnings.Warnings[0], "custom.example.io/v1") {
		t.Fatalf("discovery.list with warnings = %#v", withWarnings)
	}
}
