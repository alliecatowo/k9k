package api

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/watch"
	kubeexec "k8s.io/client-go/util/exec"
)

// fakeCluster deliberately records the complete API boundary.  The server
// tests use it to make the wire contract observable without a Kubernetes API
// server (which is covered separately by the k3s smoke tests).
type fakeCluster struct {
	mu sync.Mutex

	activeContext     string
	contexts          []Context
	kubeStatus        KubeconfigStatus
	kubeReloaded      []KubeconfigReloadRequest
	inspection        KubeconfigContextInspection
	namespaces        []string
	discovery         []ResourceType
	discoveryWarnings []string
	list              []ResourceSummary
	listPage          ResourceListPage
	rolloutHistory    RolloutHistory
	effectiveRBAC     EffectiveRBACAnalysis
	object            *unstructured.Unstructured
	objects           map[string]*unstructured.Unstructured
	watcher           *contextWatch

	kubeStatusErr, kubeReloadErr                                           error
	contextsErr, inspectContextErr, selectErr, namespacesErr, discoveryErr error
	updateContextErr                                                       error
	renameContextErr                                                       error
	copyContextErr                                                         error
	deleteContextErr                                                       error
	listErr, getErr, watchErr, deleteErr, patchErr                         error
	logsErr, eventsErr                                                     error
	rolloutHistoryErr, effectiveRBACErr                                    error
	accessErr, portForwardErr                                              error
	metricsErr                                                             error
	drainErr                                                               error
	nodeShellErr                                                           error
	debugErr                                                               error
	triggerCronJobErr                                                      error
	rollbackDeploymentErr                                                  error
	helmRollbackErr, helmUninstallErr                                      error
	helmUpgradePlanErr, helmUpgradeErr                                     error
	execErr                                                                error
	manifestErr, applyManifestErr                                          error
	manifestDeleteErr                                                      error

	selected          []string
	inspectedContexts []string
	contextUpdates    []Context
	contextRenames    [][2]string
	contextCopies     [][3]string
	contextDeletes    []string
	lists             []resourceCall
	gets              []resourceCall
	watches           []resourceCall
	eventWatches      []struct{ namespace, uid, rv string }
	eventWatcher      *contextWatch
	eventWatchErr     error
	deletes           []resourceCall
	patches           []patchCall
	accesses          []AccessCheck
	forwards          []PortForwardRequest
	serviceForwards   []ServiceForwardTarget
	serviceForwardErr error
	serviceForwardRes ServiceForwardTarget
	metrics           []MetricsQuery
	metricItems       []ResourceMetrics
	drains            []NodeDrainRequest
	nodeShells        []NodeShellTarget
	debugs            []PodDebugRequest
	cronJobTriggers   []CronJobTriggerRequest
	rollbacks         []DeploymentRollbackRequest
	rolloutHistories  []RolloutHistoryRequest
	effectiveRBACs    []EffectiveRBACRequest
	helmRollbacks     []HelmRollbackRequest
	helmUninstalls    []HelmUninstallRequest
	helmUpgradePlans  []HelmUpgradeRequest
	helmUpgrades      []HelmUpgradeRequest
	logs              []PodLogRequest
	logsFn            func(context.Context, PodLogRequest) (io.ReadCloser, error)
	execs             []PodExecRequest
	execFn            func(context.Context, PodExecRequest, PodExecStreams) error
	manifests         []resourceCall
	applyManifests    []ManifestApplyRequest
	manifestDeletes   []ManifestIdentity
	accessFn          func(AccessCheck) AccessReview
	selectHook        func(string)
}

type resourceCall struct {
	gvr             schema.GroupVersionResource
	namespace       string
	name            string
	namespaced      bool
	selector        string
	fieldSelector   string
	limit           int64
	continueToken   string
	resourceVersion string
}

type patchCall struct {
	resourceCall
	patch []byte
}

func (f *fakeCluster) ActiveContextName() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.activeContext
}

func (f *fakeCluster) WatchEvents(_ context.Context, namespace, involvedUID, resourceVersion string) (watch.Interface, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.eventWatches = append(f.eventWatches, struct{ namespace, uid, rv string }{namespace, involvedUID, resourceVersion})
	if f.eventWatchErr != nil {
		return nil, f.eventWatchErr
	}
	if f.eventWatcher != nil {
		return f.eventWatcher, nil
	}
	return newContextWatch(), nil
}

func (f *fakeCluster) ResolveServiceForward(_ context.Context, namespace, name string, servicePort int) (ServiceForwardTarget, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.serviceForwards = append(f.serviceForwards, ServiceForwardTarget{Namespace: namespace, Service: name, ServicePort: servicePort})
	if f.serviceForwardErr != nil {
		return ServiceForwardTarget{}, f.serviceForwardErr
	}
	if f.serviceForwardRes.Pod != "" {
		return f.serviceForwardRes, nil
	}
	return ServiceForwardTarget{Namespace: namespace, Service: name, Pod: "web-0", ServicePort: servicePort, TargetPort: servicePort}, nil
}

func (f *fakeCluster) KubeconfigStatus() (KubeconfigStatus, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	status := f.kubeStatus
	if status.Paths == nil {
		status.Paths = []KubeconfigFileStatus{}
	}
	if status.Diagnostics == nil {
		status.Diagnostics = []KubeconfigDiagnostic{}
	}
	return status, f.kubeStatusErr
}

func (f *fakeCluster) ReloadKubeconfig(request KubeconfigReloadRequest) (KubeconfigStatus, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.kubeReloaded = append(f.kubeReloaded, request)
	status := f.kubeStatus
	if status.Paths == nil {
		status.Paths = []KubeconfigFileStatus{}
	}
	if status.Diagnostics == nil {
		status.Diagnostics = []KubeconfigDiagnostic{}
	}
	return status, f.kubeReloadErr
}

func (f *fakeCluster) Contexts() ([]Context, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]Context(nil), f.contexts...), f.contextsErr
}

func (f *fakeCluster) InspectContext(name string) (KubeconfigContextInspection, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.inspectedContexts = append(f.inspectedContexts, name)
	return f.inspection, f.inspectContextErr
}

func (f *fakeCluster) SelectContext(name string) error {
	f.mu.Lock()
	f.selected = append(f.selected, name)
	err, hook := f.selectErr, f.selectHook
	f.mu.Unlock()
	if hook != nil {
		hook(name)
	}
	return err
}

func (f *fakeCluster) UpdateContextNamespace(name, namespace string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.contextUpdates = append(f.contextUpdates, Context{Name: name, Namespace: namespace})
	return f.updateContextErr
}

func (f *fakeCluster) RenameContext(name, newName string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.contextRenames = append(f.contextRenames, [2]string{name, newName})
	return f.renameContextErr
}

func (f *fakeCluster) CopyContext(source, newName, namespace string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.contextCopies = append(f.contextCopies, [3]string{source, newName, namespace})
	return f.copyContextErr
}

func (f *fakeCluster) DeleteContext(name string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.contextDeletes = append(f.contextDeletes, name)
	return f.deleteContextErr
}

func (f *fakeCluster) Namespaces(context.Context) ([]string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.namespaces...), f.namespacesErr
}

func (f *fakeCluster) Discovery(context.Context) ([]ResourceType, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]ResourceType(nil), f.discovery...), f.discoveryErr
}

func (f *fakeCluster) DiscoveryWithWarnings(context.Context) (DiscoveryResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	warnings := append([]string{}, f.discoveryWarnings...)
	if warnings == nil {
		warnings = []string{}
	}
	return DiscoveryResult{Resources: append([]ResourceType(nil), f.discovery...), Warnings: warnings}, f.discoveryErr
}

func (f *fakeCluster) List(_ context.Context, gvr schema.GroupVersionResource, namespace string, namespaced bool, selector, fieldSelector string) ([]ResourceSummary, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lists = append(f.lists, resourceCall{gvr: gvr, namespace: namespace, namespaced: namespaced, selector: selector, fieldSelector: fieldSelector})
	return append([]ResourceSummary(nil), f.list...), f.listErr
}

func (f *fakeCluster) ListPage(_ context.Context, gvr schema.GroupVersionResource, namespace string, namespaced bool, query ResourceListQuery) (ResourceListPage, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lists = append(f.lists, resourceCall{gvr: gvr, namespace: namespace, namespaced: namespaced, selector: query.Selector, fieldSelector: query.FieldSelector, limit: query.Limit, continueToken: query.Continue})
	page := f.listPage
	if page.Items == nil {
		page.Items = append([]ResourceSummary(nil), f.list...)
	}
	if page.ResourceVersion == "" {
		page.ResourceVersion = "fake-resource-version"
	}
	return page, f.listErr
}

func (f *fakeCluster) RolloutHistory(_ context.Context, request RolloutHistoryRequest) (RolloutHistory, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.rolloutHistories = append(f.rolloutHistories, request)
	result := f.rolloutHistory
	if result.Revisions == nil {
		result.Revisions = []RolloutRevision{}
	}
	return result, f.rolloutHistoryErr
}

func (f *fakeCluster) EffectiveRBAC(_ context.Context, request EffectiveRBACRequest) (EffectiveRBACAnalysis, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.effectiveRBACs = append(f.effectiveRBACs, request)
	result := f.effectiveRBAC
	if result.Bindings == nil {
		result.Bindings = []EffectiveRBACBinding{}
	}
	if result.Warnings == nil {
		result.Warnings = []string{}
	}
	return result, f.effectiveRBACErr
}

func (f *fakeCluster) Get(_ context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool) (*unstructured.Unstructured, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.gets = append(f.gets, resourceCall{gvr: gvr, namespace: namespace, name: name, namespaced: namespaced})
	if f.objects != nil {
		return f.objects[namespace+"/"+name], f.getErr
	}
	return f.object, f.getErr
}

func (f *fakeCluster) Watch(ctx context.Context, gvr schema.GroupVersionResource, namespace string, namespaced bool, selector, fieldSelector, resourceVersion string) (watch.Interface, error) {
	f.mu.Lock()
	f.watches = append(f.watches, resourceCall{gvr: gvr, namespace: namespace, namespaced: namespaced, selector: selector, fieldSelector: fieldSelector, resourceVersion: resourceVersion})
	if f.watchErr != nil {
		f.mu.Unlock()
		return nil, f.watchErr
	}
	if f.watcher == nil {
		f.watcher = newContextWatch()
	}
	w := f.watcher
	f.mu.Unlock()
	go func() {
		<-ctx.Done()
		w.Stop()
	}()
	return w, nil
}

func (f *fakeCluster) Delete(_ context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.deletes = append(f.deletes, resourceCall{gvr: gvr, namespace: namespace, name: name, namespaced: namespaced})
	return f.deleteErr
}

func (f *fakeCluster) DeleteManifest(_ context.Context, identity ManifestIdentity) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.manifestDeletes = append(f.manifestDeletes, identity)
	return f.manifestDeleteErr
}

func (f *fakeCluster) Patch(_ context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool, patch []byte) (*unstructured.Unstructured, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.patches = append(f.patches, patchCall{resourceCall: resourceCall{gvr: gvr, namespace: namespace, name: name, namespaced: namespaced}, patch: append([]byte(nil), patch...)})
	return f.object, f.patchErr
}

func (f *fakeCluster) Manifest(_ context.Context, gvr schema.GroupVersionResource, namespace, name string, namespaced bool) (ManifestDocument, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.manifests = append(f.manifests, resourceCall{gvr: gvr, namespace: namespace, name: name, namespaced: namespaced})
	if f.manifestErr != nil {
		return ManifestDocument{}, f.manifestErr
	}
	return NewManifestDocument(f.object, ManifestIdentity{Group: gvr.Group, Version: gvr.Version, Resource: gvr.Resource, Namespaced: namespaced, Namespace: namespace, Name: name})
}

func (f *fakeCluster) ApplyManifest(_ context.Context, request ManifestApplyRequest) (*unstructured.Unstructured, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.applyManifests = append(f.applyManifests, request)
	if f.applyManifestErr != nil {
		return nil, f.applyManifestErr
	}
	// A dry-run/apply response represents the submitted object after API
	// server defaulting. The fake has no defaulting layer, so returning the
	// request preserves the important protocol distinction from the live GET.
	return request.Object.DeepCopy(), nil
}

func (f *fakeCluster) PodLogs(ctx context.Context, request PodLogRequest) (io.ReadCloser, error) {
	f.mu.Lock()
	f.logs = append(f.logs, request)
	err := f.logsErr
	callback := f.logsFn
	f.mu.Unlock()
	if callback != nil {
		return callback(ctx, request)
	}
	if err != nil {
		return nil, err
	}
	return io.NopCloser(strings.NewReader("")), nil
}

func (f *fakeCluster) Events(context.Context, string, string) ([]ClusterEvent, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return nil, f.eventsErr
}

func (f *fakeCluster) Metrics(_ context.Context, query MetricsQuery) ([]ResourceMetrics, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.metrics = append(f.metrics, query)
	if f.metricsErr != nil {
		return nil, f.metricsErr
	}
	return append([]ResourceMetrics(nil), f.metricItems...), nil
}

func (f *fakeCluster) DrainNode(_ context.Context, request NodeDrainRequest) (NodeDrainResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.drains = append(f.drains, request)
	if f.drainErr != nil {
		return NodeDrainResult{}, f.drainErr
	}
	return NodeDrainResult{Node: request.Node, Evicted: []NodeDrainPod{}, Skipped: []NodeDrainPod{}, Blocked: []NodeDrainPod{}, Failures: []NodeDrainPod{}}, nil
}

func (f *fakeCluster) ResolveNodeShell(_ context.Context, node, namespace, daemonSet, container string) (NodeShellTarget, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	target := NodeShellTarget{Node: node, Namespace: namespace, DaemonSet: daemonSet, Container: container, Pod: "trusted-shell-node"}
	f.nodeShells = append(f.nodeShells, target)
	if f.nodeShellErr != nil {
		return NodeShellTarget{}, f.nodeShellErr
	}
	return target, nil
}

func (f *fakeCluster) DebugPod(_ context.Context, request PodDebugRequest) (PodDebugResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.debugs = append(f.debugs, request)
	if f.debugErr != nil {
		return PodDebugResult{}, f.debugErr
	}
	return PodDebugResult{Namespace: request.Namespace, Pod: request.Pod, Container: "k9k-debug-test", Image: request.Image}, nil
}

func (f *fakeCluster) TriggerCronJob(_ context.Context, request CronJobTriggerRequest) (CronJobTriggerResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.cronJobTriggers = append(f.cronJobTriggers, request)
	if f.triggerCronJobErr != nil {
		return CronJobTriggerResult{}, f.triggerCronJobErr
	}
	return CronJobTriggerResult{Namespace: request.Namespace, CronJob: request.CronJob, Job: request.CronJob + "-manual-abc"}, nil
}

func (f *fakeCluster) RollbackDeployment(_ context.Context, request DeploymentRollbackRequest) (DeploymentRollbackResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.rollbacks = append(f.rollbacks, request)
	return DeploymentRollbackResult{Namespace: request.Namespace, Deployment: "web", ReplicaSet: request.ReplicaSet}, f.rollbackDeploymentErr
}

func (f *fakeCluster) RollbackHelm(_ context.Context, request HelmRollbackRequest) (HelmRollbackResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.helmRollbacks = append(f.helmRollbacks, request)
	if f.helmRollbackErr != nil {
		return HelmRollbackResult{}, f.helmRollbackErr
	}
	return HelmRollbackResult{Namespace: request.Namespace, Release: request.Release, TargetRevision: request.TargetRevision, Message: "rollback started"}, nil
}

func (f *fakeCluster) UninstallHelm(_ context.Context, request HelmUninstallRequest) (HelmUninstallResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.helmUninstalls = append(f.helmUninstalls, request)
	if f.helmUninstallErr != nil {
		return HelmUninstallResult{}, f.helmUninstallErr
	}
	return HelmUninstallResult{Namespace: request.Namespace, Release: request.Release, KeepHistory: true, Message: "uninstall started"}, nil
}

func (f *fakeCluster) PlanHelmUpgrade(_ context.Context, request HelmUpgradeRequest) (HelmUpgradePlan, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.helmUpgradePlans = append(f.helmUpgradePlans, request)
	if f.helmUpgradePlanErr != nil {
		return HelmUpgradePlan{}, f.helmUpgradePlanErr
	}
	return HelmUpgradePlan{Namespace: request.Namespace, Release: request.Release, ChartName: "test", ChartVersion: "1.0.0", ValuesMode: request.ValuesMode, Manifest: "kind: ConfigMap\n", ManifestDigest: "test", NextRevision: request.ExpectedRevision + 1}, nil
}

func (f *fakeCluster) UpgradeHelm(_ context.Context, request HelmUpgradeRequest) (HelmUpgradeResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.helmUpgrades = append(f.helmUpgrades, request)
	if f.helmUpgradeErr != nil {
		return HelmUpgradeResult{}, f.helmUpgradeErr
	}
	return HelmUpgradeResult{Namespace: request.Namespace, Release: request.Release, Revision: request.ExpectedRevision + 1, Message: "upgrade started"}, nil
}

func (f *fakeCluster) CheckAccess(_ context.Context, check AccessCheck) (AccessReview, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.accesses = append(f.accesses, check)
	if f.accessErr != nil {
		return AccessReview{}, f.accessErr
	}
	if f.accessFn != nil {
		return f.accessFn(check), nil
	}
	return AccessReview{Allowed: check.Verb == "get", Reason: "fake authorization decision"}, nil
}

func (f *fakeCluster) PortForward(ctx context.Context, request PortForwardRequest, onReady func(PortForwardBinding)) error {
	f.mu.Lock()
	f.forwards = append(f.forwards, request)
	err := f.portForwardErr
	f.mu.Unlock()
	if err != nil {
		return err
	}
	localPort := request.LocalPort
	if localPort == 0 {
		localPort = 45123
	}
	onReady(PortForwardBinding{
		Namespace: request.Namespace, Pod: request.Pod, LocalAddress: request.LocalAddress,
		LocalPort: localPort, RemotePort: request.RemotePort,
	})
	<-ctx.Done()
	return nil
}

func (f *fakeCluster) PodExec(ctx context.Context, request PodExecRequest, streams PodExecStreams) error {
	f.mu.Lock()
	f.execs = append(f.execs, request)
	err := f.execErr
	callback := f.execFn
	f.mu.Unlock()
	if callback != nil {
		return callback(ctx, request, streams)
	}
	return err
}

type contextWatch struct {
	ch   chan watch.Event
	once sync.Once
}

func newContextWatch() *contextWatch                   { return &contextWatch{ch: make(chan watch.Event, 16)} }
func (w *contextWatch) Stop()                          { w.once.Do(func() { close(w.ch) }) }
func (w *contextWatch) ResultChan() <-chan watch.Event { return w.ch }
func (w *contextWatch) send(event watch.Event)         { w.ch <- event }

type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.b.Write(p)
}
func (b *lockedBuffer) String() string { b.mu.Lock(); defer b.mu.Unlock(); return b.b.String() }

func request(id, operation string, params any) protocol.Request {
	var raw json.RawMessage
	if params != nil {
		encoded, err := json.Marshal(params)
		if err != nil {
			panic(err)
		}
		raw = encoded
	}
	return protocol.Request{Version: protocol.Version, ID: id, Operation: operation, Params: raw}
}

func runRequests(t *testing.T, client *fakeCluster, requests ...protocol.Request) []protocol.Envelope {
	t.Helper()
	var input strings.Builder
	for _, r := range requests {
		encoded, err := json.Marshal(r)
		if err != nil {
			t.Fatal(err)
		}
		input.Write(encoded)
		input.WriteByte('\n')
	}
	var output lockedBuffer
	if err := NewServer(client, strings.NewReader(input.String()), &output).Run(context.Background()); err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	return decodeEnvelopes(t, output.String())
}

func TestServerReadOnlyPolicyRejectsProtectedOperationsBeforeKubernetes(t *testing.T) {
	client := &fakeCluster{list: []ResourceSummary{{Name: "api", Kind: "Deployment"}}}
	requests := []protocol.Request{
		request("delete", "resource.delete", map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "confirm": true}),
		request("context-write", "context.update", map[string]any{"name": "production", "namespace": "ops", "confirm": true}),
		request("context-select", "context.select", map[string]any{"name": "production"}),
		request("list", "resource.list", map[string]any{"gvr": "apps/v1/deployments", "namespaced": true, "namespace": "demo"}),
	}
	var input strings.Builder
	for _, request := range requests {
		encoded, err := json.Marshal(request)
		if err != nil {
			t.Fatal(err)
		}
		input.Write(encoded)
		input.WriteByte('\n')
	}
	var output lockedBuffer
	server := NewServer(client, strings.NewReader(input.String()), &output)
	server.setReadOnly(true)
	if err := server.Run(context.Background()); err != nil {
		t.Fatalf("Run() error = %v", err)
	}

	responses := decodeEnvelopes(t, output.String())
	for _, id := range []string{"delete", "context-write"} {
		if got := envelopeByID(t, responses, id).Error; got == nil || got.Code != "read_only" {
			t.Errorf("%s error = %#v, want read_only", id, got)
		}
	}
	for _, id := range []string{"context-select", "list"} {
		if got := envelopeByID(t, responses, id).Error; got != nil {
			t.Errorf("read-only %s error = %#v", id, got)
		}
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.deletes) != 0 || len(client.contextUpdates) != 0 {
		t.Errorf("protected calls reached cluster: deletes=%#v contextUpdates=%#v", client.deletes, client.contextUpdates)
	}
	if len(client.selected) != 1 || client.selected[0] != "production" {
		t.Errorf("in-memory context.select should remain usable in read-only mode: selected=%#v", client.selected)
	}
}

func TestServerContextSelectCancelsAllStreamsBeforeReplacingClients(t *testing.T) {
	cancelled := make(chan string, 5)
	var cancellationCountAtSelect int
	client := &fakeCluster{selectHook: func(_ string) { cancellationCountAtSelect = len(cancelled) }}
	var output lockedBuffer
	server := NewServer(client, strings.NewReader(""), &output)
	for _, id := range []string{"watch", "logs", "exec", "attach", "forward"} {
		streamID := id
		if _, got := server.registerStreamWithToken(streamID, streamID, func() { cancelled <- streamID }); got != streamRegistered {
			t.Fatalf("register %q = %v", streamID, got)
		}
	}

	result, operationErr := server.handle(context.Background(), request("select", "context.select", map[string]any{"name": "production"}))
	selected, ok := result.(map[string]any)
	if operationErr != nil || !ok || selected["selected"] != "production" {
		t.Fatalf("context.select result=%#v error=%#v", result, operationErr)
	}
	if cancellationCountAtSelect != 5 {
		t.Fatalf("context select observed %d cancelled streams, want 5", cancellationCountAtSelect)
	}
	if len(cancelled) != 5 {
		t.Fatalf("cancelled streams = %d, want 5", len(cancelled))
	}
	// An event from the just-cancelled generation must not be serialized after
	// a successful context selection.
	server.writeStreamEvent("watch", 0, "resource.added", map[string]any{"name": "old-cluster-pod"})
	if values := decodeEnvelopes(t, output.String()); len(values) != 0 {
		t.Fatalf("old context event escaped the switch fence: %#v", values)
	}
}

func TestServerContextSelectFencesLateExecOutput(t *testing.T) {
	lateWrite := make(chan struct{})
	client := &fakeCluster{execFn: func(ctx context.Context, _ PodExecRequest, streams PodExecStreams) error {
		<-ctx.Done()
		_, _ = streams.Stdout.Write([]byte("late-old-context-output"))
		close(lateWrite)
		return nil
	}}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "open", Operation: "exec.open", StreamID: "terminal", Params: json.RawMessage(`{"namespace":"demo","pod":"api","command":["/bin/sh"]}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "open", "response") })
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "select", Operation: "context.select", Params: json.RawMessage(`{"name":"production"}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "select", "response") })
	select {
	case <-lateWrite:
	case <-time.After(time.Second):
		t.Fatal("context selection did not cancel the exec stream")
	}
	for _, envelope := range decodeEnvelopes(t, output.String()) {
		if envelope.Type == "exec.stdout" {
			t.Fatalf("late old-context terminal output escaped the switch fence: %#v", envelope)
		}
	}
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop")
	}
}

func TestServerRejectsStreamWhileSecondContextSelectIsQueued(t *testing.T) {
	firstEntered := make(chan struct{})
	allowFirst := make(chan struct{})
	secondEntered := make(chan struct{})
	allowSecond := make(chan struct{})
	client := &fakeCluster{selectHook: func(name string) {
		switch name {
		case "context-a":
			close(firstEntered)
			<-allowFirst
		case "context-b":
			close(secondEntered)
			<-allowSecond
		}
	}}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "select-a", Operation: "context.select", Params: json.RawMessage(`{"name":"context-a"}`)})
	select {
	case <-firstEntered:
	case <-time.After(time.Second):
		t.Fatal("first context selection did not start")
	}
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "select-b", Operation: "context.select", Params: json.RawMessage(`{"name":"context-b"}`)})
	deadline := time.Now().Add(time.Second)
	for {
		server.contextMu.RLock()
		pending := server.contextSwitchesPending
		server.contextMu.RUnlock()
		if pending == 2 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("second context selection did not establish a pending stream barrier")
		}
		time.Sleep(time.Millisecond)
	}
	close(allowFirst)
	select {
	case <-secondEntered:
	case <-time.After(time.Second):
		t.Fatal("second context selection did not start after the first completed")
	}

	// A is complete, but B is still replacing clients. The stream must be
	// rejected instead of binding to A during that otherwise tiny interval.
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "logs", Operation: "logs.open", StreamID: "late", Params: json.RawMessage(`{"namespace":"demo","pod":"api"}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "logs", "response") })
	if response := envelopeByID(t, decodeEnvelopes(t, output.String()), "logs"); response.Error == nil || response.Error.Code != "context_switching" {
		t.Fatalf("stream opened between queued context switches: %#v", response)
	}
	close(allowSecond)
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop")
	}
}

// Keep the helper's policy boundary explicit as new operations are added. A
// secondary CoreClient replays policy.readOnly before its first operation, so
// every write-capable or interactive route must be classified here rather than
// relying on the originating SwiftUI button to be disabled.
func TestProtectedReadOnlyOperationCoversMutatingAndInteractiveRoutes(t *testing.T) {
	protected := []string{
		"context.update", "context.rename", "context.copy", "context.delete", "config.write",
		"resource.patch", "resource.delete", "resource.scale",
		"manifest.apply", "manifest.applyBatch", "manifest.applyMixed", "manifest.deleteBatch",
		"node.drain", "pod.debug", "cronjob.trigger", "deployment.rollback",
		"exec.open", "attach.open", "exec.stdin", "exec.stdin.close", "exec.resize", "portforward.open",
		"helm.rollback", "helm.uninstall", "helm.upgrade.plan", "helm.upgrade",
	}
	for _, operation := range protected {
		if !protectedReadOnlyOperation(operation) {
			t.Errorf("%q must be blocked by the read-only helper policy", operation)
		}
	}
	for _, operation := range []string{"policy.readOnly", "kubeconfig.status", "kubeconfig.reload", "context.select", "resource.listPage", "resource.get", "resource.events", "logs.open", "rollout.history", "helm.history", "helm.inspect"} {
		if protectedReadOnlyOperation(operation) {
			t.Errorf("%q must remain usable in read-only mode", operation)
		}
	}
}

func decodeEnvelopes(t *testing.T, output string) []protocol.Envelope {
	t.Helper()
	var result []protocol.Envelope
	scanner := bufio.NewScanner(strings.NewReader(output))
	for scanner.Scan() {
		var envelope protocol.Envelope
		if err := json.Unmarshal(scanner.Bytes(), &envelope); err != nil {
			t.Fatalf("invalid output line %q: %v", scanner.Text(), err)
		}
		result = append(result, envelope)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	return result
}

func envelopeByID(t *testing.T, values []protocol.Envelope, id string) protocol.Envelope {
	t.Helper()
	for _, value := range values {
		if value.ID == id {
			return value
		}
	}
	t.Fatalf("no envelope with id %q in %#v", id, values)
	return protocol.Envelope{}
}

func mustObject(t *testing.T, value any) map[string]any {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	var result map[string]any
	if err := json.Unmarshal(encoded, &result); err != nil {
		t.Fatal(err)
	}
	return result
}

func decodeResult[T any](t *testing.T, value any) T {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	var result T
	if err := json.Unmarshal(encoded, &result); err != nil {
		t.Fatal(err)
	}
	return result
}

func TestServerRejectsMalformedAndInvalidRequests(t *testing.T) {
	client := &fakeCluster{}
	input := strings.Join([]string{
		"not-json",
		`{"version":99,"id":"version","operation":"health"}`,
		`{"version":1,"operation":"health"}`,
		`{"version":1,"id":"no-operation"}`,
		`{"version":1,"id":"unknown","operation":"nope"}`,
		`{"version":1,"id":"bad-params","operation":"resource.get","params":{"resource":"pods","name":"p"}}`,
	}, "\n") + "\n"
	var output lockedBuffer
	if err := NewServer(client, strings.NewReader(input), &output).Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	got := decodeEnvelopes(t, output.String())
	if len(got) != 6 {
		t.Fatalf("response count = %d, want 6", len(got))
	}
	wantCodes := map[string]string{"": "invalid_request", "version": "unsupported_version", "no-operation": "invalid_request", "unknown": "unknown_operation", "bad-params": "invalid_params"}
	seen := map[string]int{}
	for _, envelope := range got {
		if envelope.Error == nil {
			t.Fatalf("expected error response, got %#v", envelope)
		}
		seen[envelope.Error.Code]++
		if envelope.ID != "" && wantCodes[envelope.ID] != envelope.Error.Code {
			t.Errorf("id %q error = %q, want %q", envelope.ID, envelope.Error.Code, wantCodes[envelope.ID])
		}
	}
	if seen["parse_error"] != 1 || seen["invalid_request"] != 2 {
		t.Fatalf("unexpected errors: %#v", seen)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.gets) != 0 {
		t.Errorf("invalid request reached cluster: %#v", client.gets)
	}
}

func TestServerContextAndReadOperations(t *testing.T) {
	object := &unstructured.Unstructured{Object: map[string]any{"apiVersion": "v1", "kind": "Pod", "metadata": map[string]any{"name": "api", "namespace": "demo"}}}
	client := &fakeCluster{
		contexts: []Context{
			{Name: "dev", Cluster: "dev-cluster", User: "alice", Active: true},
			{Name: "prod", Cluster: "prod-cluster", User: "alice", Active: false},
		},
		namespaces: []string{"default", "demo"},
		discovery:  []ResourceType{{Version: "v1", Resource: "pods", Kind: "Pod", Namespaced: true, ShortNames: []string{"po"}}},
		list:       []ResourceSummary{{APIVersion: "v1", Kind: "Pod", Namespace: "demo", Name: "api", Status: "Running"}},
		object:     object,
	}
	responses := runRequests(t, client,
		request("contexts", "context.list", nil),
		request("select", "context.select", map[string]any{"name": "prod"}),
		request("namespaces", "namespace.list", nil),
		request("discovery", "discovery.list", nil),
		request("list", "resource.list", map[string]any{"gvr": "v1/pods", "namespace": "demo", "selector": "app=api", "fieldSelector": "status.phase=Running"}),
		request("get", "resource.get", map[string]any{"group": "apps", "version": "v1", "resource": "deployments", "namespace": "demo", "name": "api"}),
	)
	if got := mustObject(t, envelopeByID(t, responses, "select").Result)["selected"]; got != "prod" {
		t.Errorf("selected = %#v", got)
	}
	if got := decodeResult[[]Context](t, envelopeByID(t, responses, "contexts").Result); len(got) != 2 || got[0].Name != "dev" || !got[0].Active || got[1].Name != "prod" {
		t.Errorf("context list = %#v", got)
	}
	if got := decodeResult[[]string](t, envelopeByID(t, responses, "namespaces").Result); len(got) != 2 || got[1] != "demo" {
		t.Errorf("namespace list = %#v", got)
	}
	if got := decodeResult[[]ResourceType](t, envelopeByID(t, responses, "discovery").Result); len(got) != 1 || got[0].Resource != "pods" || !got[0].Namespaced {
		t.Errorf("discovery list = %#v", got)
	}
	if got := decodeResult[[]ResourceSummary](t, envelopeByID(t, responses, "list").Result); len(got) != 1 || got[0].Name != "api" || got[0].Status != "Running" {
		t.Errorf("resource list = %#v", got)
	}
	if got := mustObject(t, envelopeByID(t, responses, "get").Result)["kind"]; got != "Pod" {
		t.Errorf("get kind = %#v", got)
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.selected) != 1 || client.selected[0] != "prod" {
		t.Errorf("selected = %#v", client.selected)
	}
	if len(client.lists) != 1 || client.lists[0].gvr != (schema.GroupVersionResource{Version: "v1", Resource: "pods"}) || client.lists[0].namespace != "demo" || client.lists[0].selector != "app=api" || client.lists[0].fieldSelector != "status.phase=Running" {
		t.Errorf("list call = %#v", client.lists)
	}
	if len(client.gets) != 1 || client.gets[0].gvr != (schema.GroupVersionResource{Group: "apps", Version: "v1", Resource: "deployments"}) || client.gets[0].name != "api" {
		t.Errorf("get call = %#v", client.gets)
	}
}

func TestServerContextInspectionIsReadOnlyAndAllowsActiveDefault(t *testing.T) {
	client := &fakeCluster{inspection: KubeconfigContextInspection{
		Context:     &Context{Name: "production", Cluster: "prod", User: "deploy", Active: true},
		Cluster:     KubeconfigReference{Name: "prod", Exists: true, UsedBy: []string{"production"}},
		AuthInfo:    KubeconfigReference{Name: "deploy", Exists: true, UsedBy: []string{"production", "staging"}},
		Diagnostics: []KubeconfigDiagnostic{{Code: "namespace_invalid", Severity: "warning", Message: "invalid namespace"}},
	}}
	responses := runRequests(t, client,
		request("active", "context.inspect", nil),
		request("named", "context.inspect", map[string]any{"name": " staging "}),
	)
	if got := envelopeByID(t, responses, "active").Error; got != nil {
		t.Errorf("active inspect = %#v", got)
	}
	result := mustObject(t, envelopeByID(t, responses, "named").Result)
	if context := mustObject(t, result["context"]); context["name"] != "production" || context["cluster"] != "prod" || context["user"] != "deploy" {
		t.Errorf("inspection context = %#v", context)
	}
	if cluster := mustObject(t, result["cluster"]); cluster["exists"] != true || cluster["name"] != "prod" {
		t.Errorf("inspection cluster = %#v", cluster)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	got := append([]string(nil), client.inspectedContexts...)
	sort.Strings(got)
	if want := []string{"", "staging"}; !reflect.DeepEqual(got, want) {
		t.Errorf("inspected contexts = %#v, want %#v", got, want)
	}
}

func TestServerResourceListPageIsBoundedAndReturnsWatchRevision(t *testing.T) {
	remaining := int64(73)
	client := &fakeCluster{listPage: ResourceListPage{
		Items:           []ResourceSummary{{APIVersion: "apps/v1", Kind: "Deployment", Namespace: "demo", Name: "api", UID: "uid-1", ResourceVersion: "42", Status: "Ready", Columns: map[string]string{"spec.replicas": "3"}}},
		ResourceVersion: "list-rv-42", Continue: "next-token", RemainingItemCount: &remaining,
	}}
	responses := runRequests(t, client,
		request("page", "resource.listPage", map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "limit": 250, "continue": "prior-token", "columns": []string{"spec.replicas"}}),
		request("too-large", "resource.listPage", map[string]any{"gvr": "apps/v1/deployments", "limit": 501}),
	)
	if got := envelopeByID(t, responses, "too-large").Error; got == nil || got.Code != "invalid_params" {
		t.Errorf("large page limit = %#v", got)
	}
	page := decodeResult[ResourceListPage](t, envelopeByID(t, responses, "page").Result)
	if page.ResourceVersion != "list-rv-42" || page.Continue != "next-token" || page.RemainingItemCount == nil || *page.RemainingItemCount != remaining {
		t.Errorf("page metadata = %#v", page)
	}
	if len(page.Items) != 1 || page.Items[0].Raw != nil || page.Items[0].Columns["spec.replicas"] != "3" {
		t.Errorf("page items = %#v", page.Items)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.lists) != 1 || client.lists[0].limit != 250 || client.lists[0].continueToken != "prior-token" {
		t.Errorf("list page call = %#v", client.lists)
	}
}

func TestServerRolloutHistoryRequiresExactAppsWorkloadIdentity(t *testing.T) {
	client := &fakeCluster{rolloutHistory: RolloutHistory{
		WorkloadKind: "Deployment", WorkloadName: "web", Namespace: "demo",
		Revisions: []RolloutRevision{{Kind: "ReplicaSet", Name: "web-old", UID: "rs-uid", Revision: "3", Status: "Inactive", RollbackEligible: true}},
	}}
	responses := runRequests(t, client,
		request("valid", "rollout.history", map[string]any{"group": "apps", "version": "v1", "resource": "deployments", "namespace": "demo", "name": "web", "expectedUID": "deployment-uid"}),
		request("bad", "rollout.history", map[string]any{"group": "", "version": "v1", "resource": "deployments", "namespace": "demo", "name": "web", "expectedUID": "deployment-uid"}),
	)
	if response := envelopeByID(t, responses, "bad"); response.Error == nil || response.Error.Code != "invalid_params" {
		t.Fatalf("invalid rollout request = %#v", response)
	}
	response := envelopeByID(t, responses, "valid")
	if response.Error != nil {
		t.Fatalf("rollout.history error = %#v", response.Error)
	}
	if len(client.rolloutHistories) != 1 || client.rolloutHistories[0].ExpectedUID != "deployment-uid" {
		t.Fatalf("history requests = %#v", client.rolloutHistories)
	}
	result := decodeResult[RolloutHistory](t, response.Result)
	if len(result.Revisions) != 1 || !result.Revisions[0].RollbackEligible {
		t.Fatalf("history = %#v", result)
	}
}

func TestManifestGetAndApplyUseCanonicalYAMLDryRunAndExplicitConfirm(t *testing.T) {
	object := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "apps/v1", "kind": "Deployment",
		"metadata": map[string]any{
			"name": "api", "namespace": "demo", "uid": "deployment-uid",
			"resourceVersion": "42", "generation": int64(7), "labels": map[string]any{"app": "api"},
		},
		"spec":   map[string]any{"replicas": int64(2)},
		"status": map[string]any{"readyReplicas": int64(2)},
	}}
	client := &fakeCluster{object: object}
	manifest := "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: api\n  namespace: demo\n  labels:\n    app: api\nspec:\n  replicas: 3\n"
	base := map[string]any{
		"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api",
		"expectedUID": "deployment-uid", "kind": "Deployment", "manifest": manifest,
	}
	responses := runRequests(t, client,
		request("get", "manifest.get", map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api"}),
		request("preview", "manifest.apply", base),
		request("apply", "manifest.apply", map[string]any{
			"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "expectedUID": "deployment-uid", "kind": "Deployment", "manifest": manifest, "confirm": true,
		}),
		request("changed-name", "manifest.apply", map[string]any{
			"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "expectedUID": "deployment-uid", "kind": "Deployment", "manifest": strings.Replace(manifest, "name: api", "name: other", 1),
		}),
	)
	get := decodeResult[ManifestDocument](t, envelopeByID(t, responses, "get").Result)
	if get.Identity.UID != "deployment-uid" || get.Identity.Kind != "Deployment" || get.Identity.Resource != "deployments" {
		t.Errorf("identity = %#v", get.Identity)
	}
	for _, forbidden := range []string{"status:", "resourceVersion:", "generation:", "uid:"} {
		if strings.Contains(get.YAML, forbidden) {
			t.Errorf("canonical YAML contains %q:\n%s", forbidden, get.YAML)
		}
	}
	preview := mustObject(t, envelopeByID(t, responses, "preview").Result)
	if preview["validated"] != true || preview["applied"] != false {
		t.Errorf("preview = %#v", preview)
	}
	confirmed := mustObject(t, envelopeByID(t, responses, "apply").Result)
	if confirmed["validated"] != true || confirmed["applied"] != true {
		t.Errorf("confirmed = %#v", confirmed)
	}
	if errorResult := envelopeByID(t, responses, "changed-name").Error; errorResult == nil || errorResult.Code != "invalid_params" {
		t.Errorf("changed identity error = %#v", errorResult)
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.manifests) != 1 || client.manifests[0].gvr != (schema.GroupVersionResource{Group: "apps", Version: "v1", Resource: "deployments"}) {
		t.Errorf("manifest reads = %#v", client.manifests)
	}
	if len(client.applyManifests) != 3 {
		t.Fatalf("apply calls = %d, want preview dry run plus confirmed dry run and write", len(client.applyManifests))
	}
	// Requests run concurrently by design, so their recording order is not a
	// protocol guarantee. The invariant is two dry-runs (preview + confirmed
	// validation) and one explicit write.
	dryRuns := 0
	for _, apply := range client.applyManifests {
		if apply.DryRun {
			dryRuns++
		}
	}
	if dryRuns != 2 || len(client.applyManifests)-dryRuns != 1 {
		t.Errorf("dry-run counts = %d dry / %d write: %#v", dryRuns, len(client.applyManifests)-dryRuns, client.applyManifests)
	}
}

func TestManifestApplyClassifiesIdentityAndServerValidationFailures(t *testing.T) {
	manifest := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: settings\n  namespace: demo\ndata:\n  theme: dark\n"
	params := map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "name": "settings", "expectedUID": "old", "kind": "ConfigMap", "manifest": manifest}
	identity := envelopeByID(t, runRequests(t, &fakeCluster{applyManifestErr: ErrManifestIdentityMismatch}, request("stale", "manifest.apply", params)), "stale")
	if identity.Error == nil || identity.Error.Code != "identity_mismatch" {
		t.Errorf("identity mismatch = %#v", identity.Error)
	}
	validation := envelopeByID(t, runRequests(t, &fakeCluster{applyManifestErr: errors.New("admission denied")}, request("invalid", "manifest.apply", params)), "invalid")
	if validation.Error == nil || validation.Error.Code != "manifest_validation_failed" {
		t.Errorf("validation failure = %#v", validation.Error)
	}
}

func TestManifestImportedDiffResolvesDiscoveryAndPinsFreshLiveUID(t *testing.T) {
	client := &fakeCluster{
		discovery: []ResourceType{{Version: "v1", Resource: "configmaps", Kind: "ConfigMap", Namespaced: true}},
		object: &unstructured.Unstructured{Object: map[string]any{
			"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "settings", "namespace": "demo", "uid": "live-uid"},
			"data": map[string]any{"theme": "light"},
		}},
	}
	manifest := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: settings\n  namespace: demo\ndata:\n  theme: dark\n"
	response := envelopeByID(t, runRequests(t, client, request("diff", "manifest.diffImported", map[string]any{"manifest": manifest})), "diff")
	if response.Error != nil {
		t.Fatalf("workspace diff error = %#v", response.Error)
	}
	result := decodeResult[ManifestDiffResult](t, response.Result)
	if !result.Changed || result.Identity.UID != "live-uid" {
		t.Errorf("workspace diff = %#v", result)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.manifests) != 2 || len(client.applyManifests) != 1 || !client.applyManifests[0].DryRun || client.applyManifests[0].Identity.UID != "live-uid" {
		t.Errorf("workspace diff calls = manifests=%#v applies=%#v", client.manifests, client.applyManifests)
	}
}

func TestManifestDiffPinsLiveUIDAndReturnsSemanticAndUnifiedPreview(t *testing.T) {
	live := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "v1", "kind": "ConfigMap",
		"metadata": map[string]any{"name": "settings", "namespace": "demo", "uid": "config-uid", "labels": map[string]any{"app": "web"}},
		"data":     map[string]any{"theme": "light", "unchanged": "yes"},
	}}
	manifest := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: settings\n  namespace: demo\n  labels:\n    app: web\ndata:\n  theme: dark\n  added: true\n"
	client := &fakeCluster{object: live}
	response := envelopeByID(t, runRequests(t, client, request("diff", "manifest.diff", map[string]any{
		"gvr": "v1/configmaps", "namespace": "demo", "name": "settings", "expectedUID": "config-uid", "kind": "ConfigMap", "manifest": manifest,
	})), "diff")
	if response.Error != nil {
		t.Fatalf("manifest diff error = %#v", response.Error)
	}
	diff := decodeResult[ManifestDiffResult](t, response.Result)
	if !diff.Changed || diff.Identity.UID != "config-uid" || !strings.Contains(diff.Diff, "-  theme: light") || !strings.Contains(diff.Diff, "+  theme: dark") {
		t.Fatalf("diff result = %#v", diff)
	}
	paths := make(map[string]ManifestDiffChange)
	for _, change := range diff.Changes {
		paths[change.Path] = change
	}
	if paths["$.data.theme"].Operation != "replace" || paths["$.data.added"].Operation != "add" || paths["$.data.unchanged"].Operation != "remove" {
		t.Errorf("semantic changes = %#v", diff.Changes)
	}
	stale := envelopeByID(t, runRequests(t, client, request("stale", "manifest.diff", map[string]any{
		"gvr": "v1/configmaps", "namespace": "demo", "name": "settings", "expectedUID": "old-uid", "kind": "ConfigMap", "manifest": manifest,
	})), "stale")
	if stale.Error == nil || stale.Error.Code != "identity_mismatch" {
		t.Errorf("stale diff = %#v", stale.Error)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.manifests) != 2 || len(client.applyManifests) != 1 || !client.applyManifests[0].DryRun {
		t.Errorf("manifest diff calls = reads %#v applies %#v", client.manifests, client.applyManifests)
	}
}

func TestManifestCreateRequiresExplicitCreateModeAndDryRuns(t *testing.T) {
	manifest := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: imported\n  namespace: demo\ndata:\n  mode: imported\n"
	client := &fakeCluster{object: &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "imported", "namespace": "demo", "uid": "created"}, "data": map[string]any{"mode": "imported"},
	}}}
	responses := runRequests(t, client,
		request("missing-create", "manifest.apply", map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "name": "imported", "kind": "ConfigMap", "manifest": manifest}),
		request("create", "manifest.apply", map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "name": "imported", "kind": "ConfigMap", "manifest": manifest, "create": true, "confirm": true}),
	)
	if got := envelopeByID(t, responses, "missing-create").Error; got == nil || got.Code != "invalid_params" {
		t.Errorf("missing create flag = %#v", got)
	}
	if got := envelopeByID(t, responses, "create").Error; got != nil {
		t.Errorf("create result = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	createDryRuns := 0
	for _, apply := range client.applyManifests {
		if apply.Create && apply.DryRun {
			createDryRuns++
		}
	}
	if len(client.applyManifests) != 2 || createDryRuns != 1 {
		t.Errorf("create apply calls = %#v", client.applyManifests)
	}
}

func TestManifestBatchApplyValidatesEveryDocumentBeforeAnyConfirmedWrite(t *testing.T) {
	manifests := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: first\n  namespace: demo\ndata:\n  mode: first\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: second\n  namespace: demo\ndata:\n  mode: second\n"
	params := map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "kind": "ConfigMap", "manifest": manifests}
	client := &fakeCluster{object: &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "returned", "namespace": "demo", "uid": "created"}, "data": map[string]any{},
	}}}
	responses := runRequests(t, client,
		request("preview", "manifest.applyBatch", params),
		request("apply", "manifest.applyBatch", map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "kind": "ConfigMap", "manifest": manifests, "confirm": true}),
	)
	preview := mustObject(t, envelopeByID(t, responses, "preview").Result)
	if preview["validated"] != true || preview["applied"] != false {
		t.Errorf("preview = %#v", preview)
	}
	if items, ok := preview["items"].([]any); !ok || len(items) != 2 {
		t.Errorf("preview items = %#v", preview["items"])
	}
	confirmed := mustObject(t, envelopeByID(t, responses, "apply").Result)
	if confirmed["validated"] != true || confirmed["applied"] != true {
		t.Errorf("confirmed = %#v", confirmed)
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.applyManifests) != 6 {
		t.Fatalf("apply calls = %d, want 4 dry runs plus 2 confirmed writes", len(client.applyManifests))
	}
	dryRuns := 0
	writes := 0
	names := map[string]bool{}
	for _, apply := range client.applyManifests {
		if apply.DryRun {
			dryRuns++
		} else {
			writes++
		}
		if apply.Object != nil {
			names[apply.Object.GetName()] = true
		}
		if !apply.Create {
			t.Errorf("batch item must use import/create semantics: %#v", apply)
		}
	}
	if dryRuns != 4 || writes != 2 || !names["first"] || !names["second"] {
		t.Errorf("batch calls = %#v", client.applyManifests)
	}
}

func TestManifestBatchMarksOnlyNewObjectsAsCreated(t *testing.T) {
	manifests := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: first\n  namespace: demo\n"
	apply := request("apply", "manifest.applyBatch", map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "kind": "ConfigMap", "manifest": manifests, "confirm": true})
	object := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "first", "namespace": "demo", "uid": "u1"},
	}}
	cases := []struct {
		name string
		err  error
		want bool
	}{
		{"existing object was only updated", nil, false},
		{"missing object was created", apierrors.NewNotFound(schema.GroupResource{Resource: "configmaps"}, "first"), true},
	}
	for _, tc := range cases {
		client := &fakeCluster{object: object, getErr: tc.err}
		result := mustObject(t, envelopeByID(t, runRequests(t, client, apply), "apply").Result)
		items, ok := result["items"].([]any)
		if !ok || len(items) != 1 {
			t.Fatalf("%s: items = %#v", tc.name, result["items"])
		}
		if got := mustObject(t, items[0])["created"]; got != tc.want {
			t.Errorf("%s: created = %v, want %v", tc.name, got, tc.want)
		}
	}
}

func TestManifestBatchRejectsDuplicateAndMismatchedDocumentsBeforeCallingCluster(t *testing.T) {
	duplicate := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: duplicate\n  namespace: demo\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: duplicate\n  namespace: demo\n"
	mismatch := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: config\n  namespace: demo\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: secret\n  namespace: demo\n"
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("duplicate", "manifest.applyBatch", map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "kind": "ConfigMap", "manifest": duplicate}),
		request("mismatch", "manifest.applyBatch", map[string]any{"gvr": "v1/configmaps", "namespace": "demo", "kind": "ConfigMap", "manifest": mismatch}),
	)
	for _, id := range []string{"duplicate", "mismatch"} {
		if got := envelopeByID(t, responses, id).Error; got == nil || got.Code != "invalid_params" {
			t.Errorf("%s error = %#v", id, got)
		}
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.applyManifests) != 0 {
		t.Errorf("invalid batch must not reach cluster: %#v", client.applyManifests)
	}
}

func TestManifestBatchDeletePreflightsEveryUIDAndAuthorizationBeforeDeleting(t *testing.T) {
	object := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "settings", "namespace": "demo", "uid": "uid-settings"},
	}}
	client := &fakeCluster{object: object, accessFn: func(check AccessCheck) AccessReview {
		return AccessReview{Allowed: check.Verb == "delete", Reason: "allowed by test"}
	}}
	item := map[string]any{"version": "v1", "resource": "configmaps", "namespaced": true, "namespace": "demo", "name": "settings", "uid": "uid-settings", "kind": "ConfigMap"}
	preview := envelopeByID(t, runRequests(t, client, request("preview", "manifest.deleteBatch", map[string]any{"items": []any{item}})), "preview")
	if preview.Error != nil {
		t.Fatalf("preview error = %#v", preview.Error)
	}
	result := decodeResult[ManifestBatchDeleteResult](t, preview.Result)
	if !result.Validated || result.Deleted || len(result.Items) != 1 {
		t.Errorf("preview = %#v", result)
	}
	client.mu.Lock()
	if len(client.manifestDeletes) != 0 || len(client.accesses) != 1 || len(client.manifests) != 1 {
		t.Errorf("preview must only preflight: deletes=%#v accesses=%#v manifests=%#v", client.manifestDeletes, client.accesses, client.manifests)
	}
	client.mu.Unlock()

	confirmed := envelopeByID(t, runRequests(t, client, request("confirmed", "manifest.deleteBatch", map[string]any{"items": []any{item}, "confirm": true})), "confirmed")
	if confirmed.Error != nil {
		t.Fatalf("confirmed deletion error = %#v", confirmed.Error)
	}
	client.mu.Lock()
	deletes := append([]ManifestIdentity(nil), client.manifestDeletes...)
	accesses, manifests := append([]AccessCheck(nil), client.accesses...), append([]resourceCall(nil), client.manifests...)
	client.mu.Unlock()
	if len(deletes) != 1 || deletes[0].UID != "uid-settings" || len(accesses) != 2 || len(manifests) != 2 {
		t.Errorf("confirmed batch boundary = deletes=%#v accesses=%#v manifests=%#v", deletes, accesses, manifests)
	}
}

func TestManifestBatchDeleteRejectsStaleOrUnauthorizedBatchesBeforeAnyDelete(t *testing.T) {
	item := map[string]any{"version": "v1", "resource": "configmaps", "namespaced": true, "namespace": "demo", "name": "settings", "uid": "old-uid", "kind": "ConfigMap"}
	stale := &fakeCluster{object: &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "settings", "namespace": "demo", "uid": "new-uid"},
	}}, accessFn: func(check AccessCheck) AccessReview { return AccessReview{Allowed: true} }}
	staleResponse := envelopeByID(t, runRequests(t, stale, request("stale", "manifest.deleteBatch", map[string]any{"items": []any{item}, "confirm": true})), "stale")
	if staleResponse.Error == nil || staleResponse.Error.Code != "identity_mismatch" {
		t.Errorf("stale response = %#v", staleResponse.Error)
	}
	stale.mu.Lock()
	staleDeletes := len(stale.manifestDeletes)
	stale.mu.Unlock()
	if staleDeletes != 0 {
		t.Errorf("stale target reached delete: %#v", stale.manifestDeletes)
	}

	denied := &fakeCluster{object: stale.object, accessFn: func(check AccessCheck) AccessReview { return AccessReview{Allowed: false, Reason: "no delete"} }}
	deniedResponse := envelopeByID(t, runRequests(t, denied, request("denied", "manifest.deleteBatch", map[string]any{"items": []any{item}, "confirm": true})), "denied")
	if deniedResponse.Error == nil || deniedResponse.Error.Code != "forbidden" {
		t.Errorf("denied response = %#v", deniedResponse.Error)
	}
	denied.mu.Lock()
	deniedDeletes, deniedReads := len(denied.manifestDeletes), len(denied.manifests)
	denied.mu.Unlock()
	if deniedDeletes != 0 || deniedReads != 0 {
		t.Errorf("unauthorized target should stop before identity read: deletes=%d reads=%d", deniedDeletes, deniedReads)
	}
}

func TestManifestMixedApplyResolvesLiveDiscoveryAndDryRunsBeforeWrites(t *testing.T) {
	manifests := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: settings\n  namespace: demo\ndata:\n  mode: safe\n---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: api\n  namespace: demo\nspec:\n  replicas: 2\n---\napiVersion: v1\nkind: Namespace\nmetadata:\n  name: preview\n"
	client := &fakeCluster{
		discovery: []ResourceType{
			{Version: "v1", Resource: "configmaps", Kind: "ConfigMap", Namespaced: true},
			{Group: "apps", Version: "v1", Resource: "deployments", Kind: "Deployment", Namespaced: true},
			{Version: "v1", Resource: "namespaces", Kind: "Namespace", Namespaced: false},
		},
		object: &unstructured.Unstructured{Object: map[string]any{
			"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[string]any{"name": "returned", "namespace": "demo", "uid": "created"}, "data": map[string]any{},
		}},
	}
	response := envelopeByID(t, runRequests(t, client,
		request("apply", "manifest.applyMixed", map[string]any{"manifest": manifests, "confirm": true}),
	), "apply")
	if response.Error != nil {
		t.Fatalf("mixed apply error = %#v", response.Error)
	}
	result := mustObject(t, response.Result)
	if result["validated"] != true || result["applied"] != true {
		t.Errorf("result = %#v", result)
	}
	if items, ok := result["items"].([]any); !ok || len(items) != 3 {
		t.Errorf("items = %#v", result["items"])
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.applyManifests) != 6 {
		t.Fatalf("apply calls = %d, want 3 dry runs then 3 writes", len(client.applyManifests))
	}
	for index, call := range client.applyManifests {
		if call.DryRun != (index < 3) || !call.Create {
			t.Errorf("call %d = %#v, want create dry=%t", index, call, index < 3)
		}
	}
	if got := client.applyManifests[0].Identity; got.Group != "" || got.Version != "v1" || got.Resource != "configmaps" || !got.Namespaced || got.Namespace != "demo" {
		t.Errorf("config map identity = %#v", got)
	}
	if got := client.applyManifests[1].Identity; got.Group != "apps" || got.Version != "v1" || got.Resource != "deployments" || !got.Namespaced {
		t.Errorf("deployment identity = %#v", got)
	}
	if got := client.applyManifests[2].Identity; got.Resource != "namespaces" || got.Namespaced || got.Namespace != "" {
		t.Errorf("namespace identity = %#v", got)
	}
}

func TestManifestMixedApplyRejectsUnknownOrDuplicateTargetsBeforeAnyApply(t *testing.T) {
	unknown := "apiVersion: example.com/v1\nkind: Widget\nmetadata:\n  name: no-such-resource\n"
	duplicates := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: same\n  namespace: demo\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: same\n  namespace: demo\n"
	client := &fakeCluster{discovery: []ResourceType{{Version: "v1", Resource: "configmaps", Kind: "ConfigMap", Namespaced: true}}}
	responses := runRequests(t, client,
		request("unknown", "manifest.applyMixed", map[string]any{"manifest": unknown}),
		request("duplicate", "manifest.applyMixed", map[string]any{"manifest": duplicates}),
	)
	for _, id := range []string{"unknown", "duplicate"} {
		if got := envelopeByID(t, responses, id).Error; got == nil || got.Code != "invalid_params" {
			t.Errorf("%s error = %#v", id, got)
		}
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.applyManifests) != 0 {
		t.Errorf("invalid mixed batch must not reach cluster apply: %#v", client.applyManifests)
	}
}

func TestManifestMixedApplyReportsDiscoveryFailureAsKubernetesError(t *testing.T) {
	manifest := "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: settings\n  namespace: demo\n"
	response := envelopeByID(t, runRequests(t, &fakeCluster{discoveryErr: errors.New("forbidden discovery")},
		request("mixed", "manifest.applyMixed", map[string]any{"manifest": manifest}),
	), "mixed")
	if response.Error == nil || response.Error.Code != "kubernetes_error" {
		t.Errorf("discovery response = %#v", response.Error)
	}
}

func TestResourceTypeSerializesMissingShortNamesAsArray(t *testing.T) {
	encoded, err := json.Marshal(ResourceType{Version: "v1", Resource: "pods", Kind: "Pod"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(encoded), `"shortNames":[]`) {
		t.Fatalf("short names must be an array for Swift decoding, got %s", encoded)
	}
}

func TestServerConfigSummaryAcceptsMissingAndPartialK9sConfiguration(t *testing.T) {
	directory := t.TempDir()
	if err := os.WriteFile(filepath.Join(directory, "aliases.yaml"), []byte("aliases:\n  po: v1/pods\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(directory, "views.yaml"), []byte("views:\n  v1/pods:\n    sortColumn: NAME:asc\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	responses := runRequests(t, &fakeCluster{}, request("config", "config.summary", map[string]any{"directory": directory}))
	response := envelopeByID(t, responses, "config")
	if response.Error != nil {
		t.Fatalf("config.summary error = %#v", response.Error)
	}
	result := mustObject(t, response.Result)
	if result["directory"] != directory {
		t.Errorf("directory = %#v, want %q", result["directory"], directory)
	}
	aliases := decodeResult[[]map[string]any](t, result["aliases"])
	if len(aliases) != 1 || aliases[0]["name"] != "po" || aliases[0]["target"] != "v1/pods" {
		t.Errorf("aliases = %#v", aliases)
	}
	files := decodeResult[map[string]map[string]any](t, result["files"])
	if files["aliases"]["present"] != true || files["hotkeys"]["present"] != false || files["plugins"]["present"] != false {
		t.Errorf("file statuses = %#v", files)
	}
}

func TestServerDeleteRequiresConfirmationAndScaleUsesMergePatch(t *testing.T) {
	client := &fakeCluster{object: &unstructured.Unstructured{Object: map[string]any{"kind": "Deployment", "spec": map[string]any{"replicas": int64(3)}}}}
	params := map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api"}
	responses := runRequests(t, client,
		request("unconfirmed", "resource.delete", params),
		request("confirmed", "resource.delete", map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "confirm": true}),
		request("patch", "resource.patch", map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "patch": map[string]any{"metadata": map[string]any{"labels": map[string]string{"team": "platform"}}}}),
		request("scale", "resource.scale", map[string]any{"gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "replicas": 3}),
	)
	if got := envelopeByID(t, responses, "unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed deletion = %#v", got)
	}
	if got := envelopeByID(t, responses, "confirmed").Result; mustObject(t, got)["deleted"] != true {
		t.Errorf("delete result = %#v", got)
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.deletes) != 1 || client.deletes[0].name != "api" {
		t.Errorf("deletes = %#v", client.deletes)
	}
	if len(client.patches) != 2 {
		t.Fatalf("patch calls = %#v", client.patches)
	}
	wantScale := map[string]any{"spec": map[string]any{"replicas": float64(3)}}
	var scalePatch map[string]any
	for _, call := range client.patches {
		candidate := mustObject(t, json.RawMessage(call.patch))
		if equalJSON(candidate, wantScale) {
			scalePatch = candidate
			break
		}
	}
	if scalePatch == nil {
		t.Errorf("scale patch not found in %#v", client.patches)
	}
}

func TestServerDrainRequiresExplicitSafetyFlagsAndConfirmation(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("unconfirmed", "node.drain", map[string]any{"node": "worker", "ignoreDaemonSets": true}),
		request("daemonsets", "node.drain", map[string]any{"node": "worker", "confirm": true}),
		request("drain", "node.drain", map[string]any{"node": "worker", "ignoreDaemonSets": true, "deleteEmptyDirData": true, "confirm": true}),
	)
	if got := envelopeByID(t, responses, "unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed drain = %#v", got)
	}
	if got := envelopeByID(t, responses, "daemonsets").Error; got == nil || got.Code != "invalid_params" {
		t.Errorf("daemonset drain = %#v", got)
	}
	if got := envelopeByID(t, responses, "drain").Error; got != nil {
		t.Errorf("confirmed drain = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.drains) != 1 || client.drains[0].Node != "worker" || !client.drains[0].DeleteEmptyDirData {
		t.Errorf("drains = %#v", client.drains)
	}
}

func TestServerNodeShellResolveRequiresAnExplicitTrustedDaemonSetTarget(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("missing", "node.shell.resolve", map[string]any{"node": "worker-a", "namespace": "ops", "daemonSet": "node-shell"}),
		request("resolve", "node.shell.resolve", map[string]any{"node": "worker-a", "namespace": "ops", "daemonSet": "node-shell", "container": "shell"}),
	)
	if got := envelopeByID(t, responses, "missing").Error; got == nil || got.Code != "invalid_params" {
		t.Errorf("missing target = %#v", got)
	}
	if got := envelopeByID(t, responses, "resolve").Error; got != nil {
		t.Errorf("resolve = %#v", got)
	}
	result := mustObject(t, envelopeByID(t, responses, "resolve").Result)
	if result["node"] != "worker-a" || result["namespace"] != "ops" || result["daemonSet"] != "node-shell" || result["container"] != "shell" || result["pod"] != "trusted-shell-node" {
		t.Errorf("resolved target = %#v", result)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if got := client.nodeShells; len(got) != 1 || got[0].Node != "worker-a" || got[0].Namespace != "ops" || got[0].DaemonSet != "node-shell" || got[0].Container != "shell" {
		t.Errorf("node shell calls = %#v", got)
	}
}

func TestServerContextUpdateRequiresConfirmation(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("unconfirmed", "context.update", map[string]any{"name": "stage", "namespace": "platform"}),
		request("confirmed", "context.update", map[string]any{"name": "stage", "namespace": "platform", "confirm": true}),
	)
	if got := envelopeByID(t, responses, "unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed context update = %#v", got)
	}
	if got := envelopeByID(t, responses, "confirmed").Error; got != nil {
		t.Errorf("confirmed context update = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.contextUpdates) != 1 || client.contextUpdates[0].Name != "stage" || client.contextUpdates[0].Namespace != "platform" {
		t.Errorf("context updates = %#v", client.contextUpdates)
	}
}

func TestServerContextRenameAndDeleteRequireConfirmation(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("rename-unconfirmed", "context.rename", map[string]any{"name": "stage", "newName": "production"}),
		request("rename", "context.rename", map[string]any{"name": "stage", "newName": "production", "confirm": true}),
		request("delete-unconfirmed", "context.delete", map[string]any{"name": "old"}),
		request("delete", "context.delete", map[string]any{"name": "old", "confirm": true}),
	)
	if got := envelopeByID(t, responses, "rename-unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed rename = %#v", got)
	}
	if got := envelopeByID(t, responses, "rename").Error; got != nil {
		t.Errorf("confirmed rename = %#v", got)
	}
	if got := envelopeByID(t, responses, "delete-unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed delete = %#v", got)
	}
	if got := envelopeByID(t, responses, "delete").Error; got != nil {
		t.Errorf("confirmed delete = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if got := client.contextRenames; len(got) != 1 || got[0] != [2]string{"stage", "production"} {
		t.Errorf("context renames = %#v", got)
	}
	if got := client.contextDeletes; len(got) != 1 || got[0] != "old" {
		t.Errorf("context deletes = %#v", got)
	}
}

func TestServerContextCopyRequiresConfirmation(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("missing", "context.copy", map[string]any{"source": "production", "newName": "staging", "namespace": "stage"}),
		request("copy", "context.copy", map[string]any{"source": "production", "newName": "staging", "namespace": "stage", "confirm": true}),
	)
	if got := envelopeByID(t, responses, "missing").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed context copy = %#v", got)
	}
	if got := envelopeByID(t, responses, "copy").Error; got != nil {
		t.Errorf("confirmed context copy = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if got, want := client.contextCopies, [][3]string{{"production", "staging", "stage"}}; len(got) != 1 || got[0] != want[0] {
		t.Errorf("context copies = %#v, want %#v", got, want)
	}
}

func TestServerDebugRequiresConfirmationAndDefaultsShell(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("unconfirmed", "pod.debug", map[string]any{"namespace": "demo", "pod": "api", "image": "busybox:1.36"}),
		request("debug", "pod.debug", map[string]any{"namespace": "demo", "pod": "api", "targetContainer": "app", "image": "busybox:1.36", "confirm": true}),
	)
	if got := envelopeByID(t, responses, "unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed debug = %#v", got)
	}
	if got := envelopeByID(t, responses, "debug").Error; got != nil {
		t.Errorf("debug response = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.debugs) != 1 || client.debugs[0].TargetContainer != "app" || len(client.debugs[0].Command) != 1 || client.debugs[0].Command[0] != "/bin/sh" {
		t.Errorf("debugs = %#v", client.debugs)
	}
}

func TestServerCronJobTriggerRequiresConfirmation(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("missing", "cronjob.trigger", map[string]any{"namespace": "demo", "cronJob": "nightly"}),
		request("confirmed", "cronjob.trigger", map[string]any{"namespace": "demo", "cronJob": "nightly", "confirm": true}),
	)
	if got := envelopeByID(t, responses, "missing").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed trigger = %#v", got)
	}
	if got := envelopeByID(t, responses, "confirmed").Error; got != nil {
		t.Errorf("confirmed trigger = %#v", got)
	}
	result := decodeResult[CronJobTriggerResult](t, envelopeByID(t, responses, "confirmed").Result)
	if result.Namespace != "demo" || result.CronJob != "nightly" || result.Job != "nightly-manual-abc" {
		t.Errorf("trigger result = %#v", result)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if got := client.cronJobTriggers; len(got) != 1 || got[0] != (CronJobTriggerRequest{Namespace: "demo", CronJob: "nightly"}) {
		t.Errorf("CronJob triggers = %#v", got)
	}
}

func TestServerDeploymentRollbackRequiresConfirmationAndPinsRevision(t *testing.T) {
	client := &fakeCluster{}
	params := map[string]any{"namespace": "demo", "replicaSet": "web-old", "expectedRSUID": "rs-uid"}
	confirmed := map[string]any{"namespace": "demo", "replicaSet": "web-old", "expectedRSUID": "rs-uid", "confirm": true}
	responses := runRequests(t, client,
		request("missing", "deployment.rollback", params),
		request("confirmed", "deployment.rollback", confirmed),
	)
	if got := envelopeByID(t, responses, "missing").Error; got == nil || got.Code != "confirmation_required" {
		t.Errorf("unconfirmed rollback = %#v", got)
	}
	if got := envelopeByID(t, responses, "confirmed").Error; got != nil {
		t.Errorf("confirmed rollback = %#v", got)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if got, want := client.rollbacks, []DeploymentRollbackRequest{{Namespace: "demo", ReplicaSet: "web-old", ExpectedRSUID: "rs-uid"}}; len(got) != 1 || got[0] != want[0] {
		t.Errorf("rollbacks = %#v, want %#v", got, want)
	}
}

func TestServerRBACCheckValidatesAndReturnsAuthorizationDecision(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client,
		request("allowed", "rbac.check", map[string]any{"verb": "get", "gvr": "apps/v1/deployments", "namespace": "demo", "name": "api", "subresource": "scale"}),
		request("denied", "rbac.check", map[string]any{"verb": "delete", "resource": "pods", "namespace": "demo"}),
		request("missing-verb", "rbac.check", map[string]any{"resource": "pods"}),
		request("missing-resource", "rbac.check", map[string]any{"verb": "get"}),
	)

	allowed := decodeResult[AccessReview](t, envelopeByID(t, responses, "allowed").Result)
	if !allowed.Allowed || allowed.Denied || allowed.Reason != "fake authorization decision" {
		t.Errorf("allowed review = %#v", allowed)
	}
	denied := decodeResult[AccessReview](t, envelopeByID(t, responses, "denied").Result)
	if denied.Allowed || denied.Denied || denied.Reason != "fake authorization decision" {
		t.Errorf("denied review = %#v", denied)
	}
	for _, id := range []string{"missing-verb", "missing-resource"} {
		if got := envelopeByID(t, responses, id).Error; got == nil || got.Code != "invalid_params" {
			t.Errorf("%s error = %#v", id, got)
		}
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.accesses) != 2 {
		t.Fatalf("access checks = %#v", client.accesses)
	}
	expected := map[AccessCheck]bool{
		{Verb: "get", Group: "apps", Version: "v1", Resource: "deployments", Subresource: "scale", Namespace: "demo", Name: "api"}: true,
		{Verb: "delete", Version: "v1", Resource: "pods", Namespace: "demo"}:                                                       true,
	}
	for _, check := range client.accesses {
		if !expected[check] {
			t.Errorf("unexpected access check %#v", check)
		}
		delete(expected, check)
	}
	if len(expected) != 0 {
		t.Errorf("missing access checks %#v", expected)
	}
}

func TestServerRBACCheckPropagatesKubernetesErrors(t *testing.T) {
	client := &fakeCluster{accessErr: os.ErrPermission}
	response := envelopeByID(t, runRequests(t, client, request("check", "rbac.check", map[string]any{"verb": "get", "resource": "pods"})), "check")
	if response.Error == nil || response.Error.Code != "kubernetes_error" {
		t.Errorf("error = %#v", response.Error)
	}
}

func TestServerEffectiveRBACValidatesSubjectAndReturnsStaticExplanation(t *testing.T) {
	client := &fakeCluster{effectiveRBAC: EffectiveRBACAnalysis{
		Subject: EffectiveRBACSubject{Kind: "ServiceAccount", Name: "api", Namespace: "demo"},
		Bindings: []EffectiveRBACBinding{{Kind: "RoleBinding", Name: "api-read", Namespace: "demo", RoleKind: "Role", RoleName: "read-pods", RoleResolved: true,
			Rules: []EffectiveRBACRule{{APIGroups: []string{""}, Resources: []string{"pods"}, Verbs: []string{"get", "list"}}}}},
		Warnings: []string{"Static RBAC explanation only"},
	}}
	responses := runRequests(t, client,
		request("service-account", "rbac.effective", map[string]any{"subjectKind": "ServiceAccount", "subjectName": "api", "subjectNamespace": "demo"}),
		request("user-scope", "rbac.effective", map[string]any{"subjectKind": "User", "subjectName": "alice", "bindingNamespace": "team-a"}),
		request("missing-sa-namespace", "rbac.effective", map[string]any{"subjectKind": "ServiceAccount", "subjectName": "api"}),
		request("invalid-kind", "rbac.effective", map[string]any{"subjectKind": "Robot", "subjectName": "api"}),
	)
	for _, id := range []string{"service-account", "user-scope"} {
		if response := envelopeByID(t, responses, id); response.Error != nil {
			t.Fatalf("%s error = %#v", id, response.Error)
		}
	}
	for _, id := range []string{"missing-sa-namespace", "invalid-kind"} {
		if response := envelopeByID(t, responses, id); response.Error == nil || response.Error.Code != "invalid_params" {
			t.Errorf("%s error = %#v", id, response.Error)
		}
	}
	result := decodeResult[EffectiveRBACAnalysis](t, envelopeByID(t, responses, "service-account").Result)
	if len(result.Bindings) != 1 || result.Bindings[0].RoleName != "read-pods" || len(result.Bindings[0].Rules) != 1 {
		t.Errorf("analysis = %#v", result)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	got := append([]EffectiveRBACRequest(nil), client.effectiveRBACs...)
	want := []EffectiveRBACRequest{
		{SubjectKind: "ServiceAccount", SubjectName: "api", SubjectNamespace: "demo"},
		{SubjectKind: "User", SubjectName: "alice", BindingNamespace: "team-a"},
	}
	sort.Slice(got, func(i, j int) bool {
		return got[i].SubjectKind+got[i].SubjectName < got[j].SubjectKind+got[j].SubjectName
	})
	sort.Slice(want, func(i, j int) bool {
		return want[i].SubjectKind+want[i].SubjectName < want[j].SubjectKind+want[j].SubjectName
	})
	if !reflect.DeepEqual(got, want) {
		t.Errorf("effective requests = %#v, want %#v", got, want)
	}
}

func TestServerMetricsListUsesVersionedPodAndNodeQueries(t *testing.T) {
	client := &fakeCluster{metricItems: []ResourceMetrics{{
		APIVersion: "metrics.k8s.io/v1beta1", Resource: "pods", Namespace: "demo", Name: "api",
		Usage: map[string]string{"cpu": "12m", "memory": "128Mi"}, Containers: []ContainerMetrics{{Name: "app", Usage: map[string]string{"cpu": "12m"}}},
	}}}
	responses := runRequests(t, client,
		request("pods", "metrics.list", map[string]any{"resource": "pods", "namespace": "demo", "name": "api"}),
		request("nodes", "metrics.list", map[string]any{"version": "v1beta1", "resource": "nodes", "name": "worker"}),
	)
	for _, id := range []string{"pods", "nodes"} {
		response := envelopeByID(t, responses, id)
		if response.Error != nil {
			t.Fatalf("%s error = %#v", id, response.Error)
		}
		result := mustObject(t, response.Result)
		if result["apiVersion"] != "metrics.k8s.io/v1beta1" {
			t.Errorf("%s apiVersion = %#v", id, result["apiVersion"])
		}
		if got := decodeResult[[]ResourceMetrics](t, result["items"]); len(got) != 1 || got[0].Usage["cpu"] != "12m" {
			t.Errorf("%s items = %#v", id, got)
		}
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	want := map[MetricsQuery]bool{
		{Version: "v1beta1", Resource: "pods", Namespace: "demo", Name: "api"}: true,
		{Version: "v1beta1", Resource: "nodes", Name: "worker"}:                true,
	}
	if len(client.metrics) != len(want) {
		t.Fatalf("metrics calls = %#v", client.metrics)
	}
	for _, got := range client.metrics {
		if !want[got] {
			t.Errorf("unexpected metrics call %#v", got)
		}
		delete(want, got)
	}
	if len(want) != 0 {
		t.Errorf("missing metrics calls %#v", want)
	}
}

func TestServerMetricsDistinguishesUnavailableFromInvalidAndKubernetesErrors(t *testing.T) {
	unavailable := &MetricsUnavailableError{Err: os.ErrNotExist}
	responses := runRequests(t, &fakeCluster{metricsErr: unavailable},
		request("unavailable", "metrics.list", map[string]any{"resource": "pods"}),
		request("bad-resource", "metrics.list", map[string]any{"resource": "deployments"}),
		request("bad-version", "metrics.list", map[string]any{"resource": "nodes", "version": "v1"}),
		request("node-namespace", "metrics.list", map[string]any{"resource": "nodes", "namespace": "default"}),
	)
	if got := envelopeByID(t, responses, "unavailable").Error; got == nil || got.Code != "metrics_unavailable" {
		t.Errorf("unavailable = %#v", got)
	}
	for _, id := range []string{"bad-resource", "bad-version", "node-namespace"} {
		if got := envelopeByID(t, responses, id).Error; got == nil || got.Code != "invalid_params" {
			t.Errorf("%s = %#v", id, got)
		}
	}

	response := envelopeByID(t, runRequests(t, &fakeCluster{metricsErr: os.ErrPermission}, request("forbidden", "metrics.list", map[string]any{"resource": "pods"})), "forbidden")
	if response.Error == nil || response.Error.Code != "kubernetes_error" {
		t.Errorf("ordinary metrics error = %#v", response.Error)
	}
}

func TestServerLogsApplyBoundedHistoryOptions(t *testing.T) {
	client := &fakeCluster{}
	responses := runRequests(t, client, request("logs", "logs.open", map[string]any{
		"streamID": "pod-logs", "namespace": "demo", "pod": "api", "container": "web",
		"follow": false, "timestamps": true, "tailLines": 2_000, "sinceSeconds": 900, "limitBytes": 1 << 20,
	}))
	if response := envelopeByID(t, responses, "logs"); response.Error != nil {
		t.Fatalf("logs.open error = %#v", response.Error)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.logs) != 1 {
		t.Fatalf("log calls = %#v", client.logs)
	}
	if got, want := client.logs[0], (PodLogRequest{
		Namespace: "demo", Pod: "api", Container: "web", Follow: false, Timestamps: true,
		TailLines: 2_000, SinceSeconds: 900, LimitBytes: 1 << 20,
	}); got != want {
		t.Errorf("log request = %#v, want %#v", got, want)
	}
}

func TestServerLogsRejectUnboundedHistoryControls(t *testing.T) {
	responses := runRequests(t, &fakeCluster{},
		request("tail", "logs.open", map[string]any{"streamID": "tail", "namespace": "demo", "pod": "api", "tailLines": maxLogTailLines + 1}),
		request("since", "logs.open", map[string]any{"streamID": "since", "namespace": "demo", "pod": "api", "sinceSeconds": maxLogSinceSeconds + 1}),
		request("bytes", "logs.open", map[string]any{"streamID": "bytes", "namespace": "demo", "pod": "api", "limitBytes": maxLogLimitBytes + 1}),
	)
	for _, id := range []string{"tail", "since", "bytes"} {
		if response := envelopeByID(t, responses, id); response.Error == nil || response.Error.Code != "invalid_params" {
			t.Errorf("%s response = %#v, want invalid_params", id, response)
		}
	}
}

func TestServerWatchEmitsEventsAndCancellationClosesStream(t *testing.T) {
	client := &fakeCluster{watcher: newContextWatch()}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "watch", Operation: "resource.watch", StreamID: "pods", Params: json.RawMessage(`{"gvr":"v1/pods","namespace":"demo"}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "watch", "response") && hasEnvelope(values, "", "resource.watch.started")
	})
	client.watcher.send(watch.Event{Type: watch.Added, Object: &unstructured.Unstructured{Object: map[string]any{"apiVersion": "v1", "kind": "Pod", "metadata": map[string]any{"name": "api", "namespace": "demo"}, "status": map[string]any{"phase": "Running"}}}})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "", "resource.added") })
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "cancel", Operation: "stream.cancel", StreamID: "pods"})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "cancel", "response") && hasEnvelope(values, "", "resource.watch.closed")
	})
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop after input closed")
	}
	values := decodeEnvelopes(t, output.String())
	for _, value := range values {
		if value.Type == "resource.watch.closed" && mustObject(t, value.Result)["reason"] != "cancelled" {
			t.Errorf("close result = %#v", value.Result)
		}
	}
}

func TestServerCompactWatchUsesListResourceVersionAndLeanSummaries(t *testing.T) {
	client := &fakeCluster{watcher: newContextWatch()}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "watch", Operation: "resource.watch", StreamID: "deployments", Params: json.RawMessage(`{"gvr":"apps/v1/deployments","namespace":"demo","resourceVersion":"list-rv-42","compact":true,"columns":["spec.replicas"]}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "watch", "response") })
	client.watcher.send(watch.Event{Type: watch.Modified, Object: &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "apps/v1", "kind": "Deployment", "metadata": map[string]any{"name": "api", "namespace": "demo", "resourceVersion": "43"},
		"spec": map[string]any{"replicas": int64(3)}, "status": map[string]any{"readyReplicas": int64(3)},
	}}})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "", "resource.modified") })
	values := decodeEnvelopes(t, output.String())
	var updated protocol.Envelope
	for _, value := range values {
		if value.Type == "resource.modified" {
			updated = value
			break
		}
	}
	if updated.Type == "" {
		t.Fatalf("resource.modified event missing from %#v", values)
	}
	summary := decodeResult[ResourceSummary](t, updated.Result)
	if summary.Status != "Ready" || summary.Raw != nil || summary.Columns["spec.replicas"] != "3" || summary.ResourceVersion != "43" {
		t.Errorf("compact summary = %#v", summary)
	}
	client.mu.Lock()
	if len(client.watches) != 1 || client.watches[0].resourceVersion != "list-rv-42" {
		client.mu.Unlock()
		t.Errorf("watch call = %#v", client.watches)
	} else {
		client.mu.Unlock()
	}
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "cancel", Operation: "stream.cancel", StreamID: "deployments"})
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop")
	}
}

func TestServerPortForwardReportsReadyAndCancellation(t *testing.T) {
	client := &fakeCluster{}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "forward", Operation: "portforward.open", StreamID: "web", Params: json.RawMessage(`{"namespace":"demo","pod":"api-0","remotePort":8080}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "forward", "response") && hasEnvelope(values, "", "portforward.ready")
	})
	values := decodeEnvelopes(t, output.String())
	response := mustObject(t, envelopeByID(t, values, "forward").Result)
	if got, want := response["status"], "ready"; got != want {
		t.Errorf("status = %#v, want %#v", got, want)
	}
	if got, want := response["localPort"], float64(45123); got != want {
		t.Errorf("localPort = %#v, want %#v", got, want)
	}
	if got, want := response["localAddress"], "127.0.0.1"; got != want {
		t.Errorf("localAddress = %#v, want %#v", got, want)
	}
	client.mu.Lock()
	if got, want := client.forwards, []PortForwardRequest{{Namespace: "demo", Pod: "api-0", LocalPort: 0, RemotePort: 8080, LocalAddress: "127.0.0.1"}}; len(got) != 1 || got[0] != want[0] {
		client.mu.Unlock()
		t.Errorf("forwards = %#v, want %#v", got, want)
	} else {
		client.mu.Unlock()
	}

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "cancel", Operation: "stream.cancel", StreamID: "web"})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "cancel", "response") && hasEnvelope(values, "", "portforward.closed")
	})
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop after input closed")
	}
	for _, value := range decodeEnvelopes(t, output.String()) {
		if value.Type == "portforward.closed" && mustObject(t, value.Result)["reason"] != "cancelled" {
			t.Errorf("close result = %#v", value.Result)
		}
	}
}

func TestServerPortForwardValidationAndStartupError(t *testing.T) {
	client := &fakeCluster{portForwardErr: os.ErrPermission}
	inputReader, inputWriter := io.Pipe()
	defer inputWriter.Close()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	for _, request := range []protocol.Request{
		request("bad-address", "portforward.open", map[string]any{"streamID": "bad", "namespace": "demo", "pod": "api", "remotePort": 80, "localAddress": "0.0.0.0"}),
		request("bad-port", "portforward.open", map[string]any{"streamID": "bad-port", "namespace": "demo", "pod": "api", "remotePort": 0}),
		request("startup", "portforward.open", map[string]any{"streamID": "fail", "namespace": "demo", "pod": "api", "remotePort": 80}),
	} {
		writeRequest(t, inputWriter, request)
	}
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "bad-address", "response") &&
			hasEnvelope(values, "bad-port", "response") &&
			hasEnvelope(values, "startup", "response")
	})

	responses := decodeEnvelopes(t, output.String())
	for id, wantCode := range map[string]string{
		"bad-address": "invalid_params",
		"bad-port":    "invalid_params",
		"startup":     "kubernetes_error",
	} {
		response := envelopeByID(t, responses, id)
		if response.Error == nil {
			t.Errorf("%s unexpectedly succeeded: %#v", id, response)
			continue
		}
		if got := response.Error.Code; got != wantCode {
			t.Errorf("%s code = %q, want %q", id, got, wantCode)
		}
	}

	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop after input closed")
	}
}

func TestServerExecStreamsInteractiveBytesResizeAndCancellation(t *testing.T) {
	initialSize := make(chan [2]uint16, 1)
	resizeSize := make(chan [2]uint16, 1)
	client := &fakeCluster{execFn: func(ctx context.Context, request PodExecRequest, streams PodExecStreams) error {
		if request.Namespace != "demo" || request.Pod != "shell" || request.Container != "app" || !request.TTY || !request.Stdin {
			t.Errorf("exec request = %#v", request)
		}
		initial := streams.TerminalSizeQueue.Next()
		if initial == nil {
			t.Fatal("missing initial terminal size")
		}
		initialSize <- [2]uint16{initial.Width, initial.Height}
		if _, err := streams.Stdout.Write([]byte("ready\\n")); err != nil {
			return err
		}
		input := make([]byte, 64)
		n, err := streams.Stdin.Read(input)
		if err != nil {
			return err
		}
		if got, want := string(input[:n]), "echo hi\\r"; got != want {
			t.Errorf("stdin = %q, want %q", got, want)
		}
		if _, err := streams.Stdout.Write([]byte{0xff, 0x00}); err != nil {
			return err
		}
		resized := streams.TerminalSizeQueue.Next()
		if resized == nil {
			t.Fatal("missing resize")
		}
		resizeSize <- [2]uint16{resized.Width, resized.Height}
		<-ctx.Done()
		return nil
	}}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "open", Operation: "exec.open", StreamID: "terminal", Params: json.RawMessage(`{"namespace":"demo","pod":"shell","container":"app","command":["/bin/sh"],"initialColumns":120,"initialRows":40}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "open", "response") && hasEnvelope(values, "", "exec.started") && hasEnvelope(values, "", "exec.stdout")
	})
	select {
	case got := <-initialSize:
		if got != [2]uint16{120, 40} {
			t.Errorf("initial size = %#v", got)
		}
	case <-time.After(time.Second):
		t.Fatal("exec did not receive initial terminal size")
	}
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "input", Operation: "exec.stdin", StreamID: "terminal", Params: json.RawMessage(`{"data":"echo hi\\r"}`)})
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "resize", Operation: "exec.resize", StreamID: "terminal", Params: json.RawMessage(`{"columns":160,"rows":50}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "input", "response") && hasEnvelope(values, "resize", "response") && countEnvelopes(values, "exec.stdout") >= 2
	})
	select {
	case got := <-resizeSize:
		if got != [2]uint16{160, 50} {
			t.Errorf("resize = %#v", got)
		}
	case <-time.After(time.Second):
		t.Fatal("exec did not receive resize")
	}

	values := decodeEnvelopes(t, output.String())
	var sawBinary bool
	for _, value := range values {
		if value.Type != "exec.stdout" {
			continue
		}
		payload := mustObject(t, value.Result)
		if payload["encoding"] != "base64" {
			t.Errorf("stdout encoding = %#v", payload)
		}
		if encoded, _ := payload["dataBase64"].(string); encoded == "/wA=" {
			sawBinary = true
		}
	}
	if !sawBinary {
		t.Errorf("missing binary stdout event: %#v", values)
	}

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "cancel", Operation: "stream.cancel", StreamID: "terminal"})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "cancel", "response") && hasEnvelope(values, "", "exec.closed")
	})
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop")
	}
	for _, value := range decodeEnvelopes(t, output.String()) {
		if value.Type == "exec.closed" && mustObject(t, value.Result)["reason"] != "cancelled" {
			t.Errorf("close = %#v", value.Result)
		}
	}
}

func TestServerAttachStartsTerminalWithoutCommand(t *testing.T) {
	client := &fakeCluster{execFn: func(_ context.Context, request PodExecRequest, streams PodExecStreams) error {
		if !request.Attach || request.Namespace != "demo" || request.Pod != "api" || request.Container != "app" || !request.TTY || !request.Stdin || len(request.Command) != 0 {
			t.Errorf("attach request = %#v", request)
		}
		_, err := streams.Stdout.Write([]byte("attached\\n"))
		return err
	}}
	responses := runRequests(t, client, request("attach", "attach.open", map[string]any{"streamID": "attach-stream", "namespace": "demo", "pod": "api", "container": "app"}))
	if got := envelopeByID(t, responses, "attach"); got.Error != nil {
		t.Errorf("attach response = %#v", got)
	}
	if !hasEnvelope(responses, "", "exec.started") || !hasEnvelope(responses, "", "exec.stdout") || !hasEnvelope(responses, "", "exec.closed") {
		t.Errorf("attach lifecycle missing from %#v", responses)
	}
	client.mu.Lock()
	defer client.mu.Unlock()
	if len(client.execs) != 1 || !client.execs[0].Attach {
		t.Errorf("attach calls = %#v", client.execs)
	}
}

func TestServerExecInputCloseDeliversEOFWithoutCancellingRemoteCommand(t *testing.T) {
	received := make(chan []byte, 1)
	client := &fakeCluster{execFn: func(_ context.Context, request PodExecRequest, streams PodExecStreams) error {
		if request.TTY || !request.Stdin {
			t.Errorf("transfer exec request = %#v", request)
		}
		payload, err := io.ReadAll(streams.Stdin)
		if err != nil {
			return err
		}
		received <- payload
		_, err = streams.Stdout.Write([]byte("extracted"))
		return err
	}}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "open", Operation: "exec.open", StreamID: "transfer", Params: json.RawMessage(`{"namespace":"demo","pod":"api","command":["tar","-x","-f","-"],"tty":false,"stdin":true}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "open", "response") })
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "bytes", Operation: "exec.stdin", StreamID: "transfer", Params: json.RawMessage(`{"dataBase64":"AP8B"}`)})
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "eof", Operation: "exec.stdin.close", StreamID: "transfer", Params: json.RawMessage(`{}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "bytes", "response") && hasEnvelope(values, "eof", "response") && hasEnvelope(values, "", "exec.closed")
	})
	select {
	case got := <-received:
		if !bytes.Equal(got, []byte{0x00, 0xff, 0x01}) {
			t.Errorf("stdin bytes = %x", got)
		}
	case <-time.After(time.Second):
		t.Fatal("transfer command did not receive EOF")
	}
	for _, value := range decodeEnvelopes(t, output.String()) {
		if value.Type == "exec.closed" && mustObject(t, value.Result)["reason"] != "completed" {
			t.Errorf("close = %#v", value.Result)
		}
	}
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestServerExecReportsRemoteExitAndRejectsBadFrames(t *testing.T) {
	client := &fakeCluster{execErr: kubeexec.CodeExitError{Err: errors.New("command terminated with exit code 7"), Code: 7}}
	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "open", Operation: "exec.open", StreamID: "failure", Params: json.RawMessage(`{"namespace":"demo","pod":"job","command":["false"],"tty":false}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "open", "response") && hasEnvelope(values, "", "exec.error") && hasEnvelope(values, "", "exec.closed")
	})
	values := decodeEnvelopes(t, output.String())
	for _, event := range values {
		if event.Type == "exec.error" {
			if got := mustObject(t, event.Result)["exitCode"]; got != float64(7) {
				t.Errorf("exitCode = %#v", got)
			}
		}
	}
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "missing", Operation: "exec.stdin", StreamID: "missing", Params: json.RawMessage(`{"data":"x"}`)})
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "bad", Operation: "exec.open", StreamID: "bad", Params: json.RawMessage(`{"namespace":"demo","pod":"job","command":[]}`)})
	writeRequest(t, inputWriter, protocol.Request{Version: protocol.Version, ID: "bad-data", Operation: "exec.stdin", StreamID: "missing", Params: json.RawMessage(`{"data":"x","dataBase64":"eA=="}`)})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "missing", "response") && hasEnvelope(values, "bad", "response") && hasEnvelope(values, "bad-data", "response")
	})
	values = decodeEnvelopes(t, output.String())
	if got := envelopeByID(t, values, "missing").Error; got == nil || got.Code != "stream_not_found" {
		t.Errorf("missing stdin = %#v", got)
	}
	for _, id := range []string{"bad", "bad-data"} {
		if got := envelopeByID(t, values, id).Error; got == nil || got.Code != "invalid_params" {
			t.Errorf("%s = %#v", id, got)
		}
	}
	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestServerSerializesConcurrentResponsesAsCompleteJSONLines(t *testing.T) {
	client := &fakeCluster{}
	var input strings.Builder
	const count = 64
	for i := 0; i < count; i++ {
		encoded, err := json.Marshal(protocol.Request{Version: protocol.Version, ID: string(rune('a' + i)), Operation: "health"})
		if err != nil {
			t.Fatal(err)
		}
		input.Write(encoded)
		input.WriteByte('\n')
	}
	output := &fragmentingWriter{}
	if err := NewServer(client, strings.NewReader(input.String()), output).Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	values := decodeEnvelopes(t, output.String())
	if len(values) != count {
		t.Fatalf("complete JSON envelopes = %d, want %d; raw=%q", len(values), count, output.String())
	}
	seen := map[string]bool{}
	for _, value := range values {
		if value.Type != "response" || value.Error != nil {
			t.Errorf("unexpected envelope %#v", value)
		}
		seen[value.ID] = true
	}
	if len(seen) != count {
		t.Errorf("unique response ids = %d, want %d", len(seen), count)
	}
}

// fragmentingWriter yields between bytes.  Without Server.write's mutex,
// concurrently-dispatched health requests deterministically tend to interleave.
type fragmentingWriter struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (w *fragmentingWriter) Write(p []byte) (int, error) {
	for _, value := range p {
		w.mu.Lock()
		err := w.b.WriteByte(value)
		w.mu.Unlock()
		if err != nil {
			return 0, err
		}
		runtime.Gosched()
	}
	return len(p), nil
}
func (w *fragmentingWriter) String() string { w.mu.Lock(); defer w.mu.Unlock(); return w.b.String() }

func writeRequest(t *testing.T, writer io.Writer, value protocol.Request) {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := writer.Write(append(encoded, '\n')); err != nil {
		t.Fatal(err)
	}
}

func waitFor(t *testing.T, output *lockedBuffer, predicate func([]protocol.Envelope) bool) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		values := decodeEnvelopes(t, output.String())
		if predicate(values) {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("timed out waiting for output: %s", output.String())
}

func hasEnvelope(values []protocol.Envelope, id, typ string) bool {
	for _, value := range values {
		if value.ID == id && value.Type == typ {
			return true
		}
	}
	return false
}

func countEnvelopes(values []protocol.Envelope, typ string) int {
	count := 0
	for _, value := range values {
		if value.Type == typ {
			count++
		}
	}
	return count
}

func equalJSON(left, right any) bool {
	a, errA := json.Marshal(left)
	b, errB := json.Marshal(right)
	return errA == nil && errB == nil && bytes.Equal(a, b)
}

func TestServerKubeconfigStatusAndReloadCancelStreams(t *testing.T) {
	cancelled := make(chan string, 2)
	client := &fakeCluster{
		kubeStatus: KubeconfigStatus{
			State:         "ready",
			Source:        "explicit",
			ActiveContext: "dev",
			ContextCount:  1,
			Paths:         []KubeconfigFileStatus{{Path: "/tmp/synth.yaml", Exists: true, Readable: true}},
		},
	}
	var output lockedBuffer
	server := NewServer(client, strings.NewReader(""), &output)
	for _, id := range []string{"watch-1", "logs-1"} {
		streamID := id
		if _, got := server.registerStreamWithToken(streamID, streamID, func() { cancelled <- streamID }); got != streamRegistered {
			t.Fatalf("register %q = %v", streamID, got)
		}
	}

	statusResult, opErr := server.handle(context.Background(), request("status", "kubeconfig.status", nil))
	if opErr != nil {
		t.Fatalf("kubeconfig.status error = %#v", opErr)
	}
	status, ok := statusResult.(KubeconfigStatus)
	if !ok || status.State != "ready" || status.ActiveContext != "dev" {
		t.Fatalf("kubeconfig.status = %#v", statusResult)
	}

	reloadResult, reloadErr := server.handle(context.Background(), request("reload", "kubeconfig.reload", map[string]any{"path": "/tmp/synth.yaml"}))
	if reloadErr != nil {
		t.Fatalf("kubeconfig.reload error = %#v", reloadErr)
	}
	if _, ok := reloadResult.(KubeconfigStatus); !ok {
		t.Fatalf("kubeconfig.reload result = %#v", reloadResult)
	}
	if len(cancelled) != 2 {
		t.Fatalf("kubeconfig.reload cancelled %d streams, want 2", len(cancelled))
	}
	if len(client.kubeReloaded) != 1 || client.kubeReloaded[0].Path != "/tmp/synth.yaml" {
		t.Fatalf("kubeReloaded = %#v", client.kubeReloaded)
	}
	if _, bothErr := server.handle(context.Background(), request("bad", "kubeconfig.reload", map[string]any{"path": "/tmp/a", "useDefault": true})); bothErr == nil || bothErr.code != "invalid_params" {
		t.Fatalf("conflicting reload params = %#v, want invalid_params", bothErr)
	}
}

func TestServerClassifiesPermissionAndAuthErrorsWithStructuredDetails(t *testing.T) {
	forbiddenPods := apierrors.NewForbidden(schema.GroupResource{Resource: "pods"}, "", errors.New("cluster pods denied"))
	forbiddenPodGet := apierrors.NewForbidden(schema.GroupResource{Resource: "pods"}, "web-0", errors.New("pod get denied"))
	forbiddenEvents := apierrors.NewForbidden(schema.GroupResource{Resource: "events"}, "", errors.New("events denied"))
	forbiddenLogs := apierrors.NewForbidden(schema.GroupResource{Resource: "pods"}, "web-0", errors.New("pods/log denied"))
	forbiddenRS := apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "replicasets"}, "", errors.New("replicasets denied"))
	unauthorized := apierrors.NewUnauthorized("token expired")

	client := &fakeCluster{
		namespacesErr:     apierrors.NewForbidden(schema.GroupResource{Resource: "namespaces"}, "", errors.New("namespaces denied")),
		listErr:           forbiddenPods,
		getErr:            forbiddenPodGet,
		eventsErr:         forbiddenEvents,
		logsErr:           forbiddenLogs,
		rolloutHistoryErr: forbiddenRS,
		discoveryErr:      unauthorized,
	}

	responses := runRequests(t, client,
		request("ns", "namespace.list", map[string]any{}),
		request("disc", "discovery.list", map[string]any{}),
		request("list", "resource.listPage", map[string]any{"gvr": "v1/pods", "namespaced": true, "namespace": ""}),
		request("get", "resource.get", map[string]any{"gvr": "v1/pods", "namespaced": true, "namespace": "team-a", "name": "web-0"}),
		request("events", "resource.events", map[string]any{"namespace": "team-a", "uid": "pod-uid"}),
		request("logs", "logs.open", map[string]any{"streamID": "s-logs", "namespace": "team-a", "pod": "web-0"}),
		request("rollout", "rollout.history", map[string]any{"group": "apps", "version": "v1", "resource": "deployments", "namespace": "team-a", "name": "web", "expectedUID": "dep-uid"}),
	)

	assertDetail := func(id, wantCategory, wantVerb, wantResource, wantSubresource, wantScope string) {
		t.Helper()
		env := envelopeByID(t, responses, id)
		if env.Error == nil {
			t.Fatalf("%s unexpectedly succeeded", id)
		}
		if env.Error.Code != "kubernetes_error" {
			t.Errorf("%s code = %q, want kubernetes_error", id, env.Error.Code)
		}
		details, ok := env.Error.Details.(map[string]any)
		if !ok {
			t.Fatalf("%s missing structured details: %#v", id, env.Error)
		}
		if details["category"] != wantCategory {
			t.Errorf("%s category = %v, want %q", id, details["category"], wantCategory)
		}
		if wantVerb != "" && details["verb"] != wantVerb {
			t.Errorf("%s verb = %v, want %q", id, details["verb"], wantVerb)
		}
		if wantResource != "" && details["resource"] != wantResource {
			t.Errorf("%s resource = %v, want %q", id, details["resource"], wantResource)
		}
		if wantSubresource != "" && details["subresource"] != wantSubresource {
			t.Errorf("%s subresource = %v, want %q", id, details["subresource"], wantSubresource)
		}
		if wantScope != "" && details["scope"] != wantScope {
			t.Errorf("%s scope = %v, want %q", id, details["scope"], wantScope)
		}
	}

	assertDetail("ns", "forbidden", "list", "namespaces", "", "cluster")
	assertDetail("disc", "unauthorized", "get", "discovery", "", "cluster")
	assertDetail("list", "forbidden", "list", "pods", "", "cluster")
	assertDetail("get", "forbidden", "get", "pods", "", "namespace")
	assertDetail("events", "forbidden", "list", "events", "", "namespace")
	assertDetail("logs", "forbidden", "get", "pods", "log", "namespace")
	assertDetail("rollout", "forbidden", "list", "replicasets", "", "namespace")
}

func TestServerRolloutHistoryDistinguishesGetWorkloadFromListRevisions403(t *testing.T) {
	t.Run("get deployment 403 emits verb get and target name", func(t *testing.T) {
		client := &fakeCluster{
			rolloutHistoryErr: &ResourceActionError{
				Verb:      "get",
				Group:     "apps",
				Version:   "v1",
				Resource:  "deployments",
				Namespace: "team-a",
				Name:      "web",
				Err:       apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "deployments"}, "web", errors.New("get deployment denied")),
			},
		}
		responses := runRequests(t, client,
			request("rollout-get", "rollout.history", map[string]any{
				"group": "apps", "version": "v1", "resource": "deployments",
				"namespace": "team-a", "name": "web", "expectedUID": "dep-uid",
			}),
		)
		env := envelopeByID(t, responses, "rollout-get")
		if env.Error == nil || env.Error.Code != "kubernetes_error" {
			t.Fatalf("rollout-get error = %#v, want kubernetes_error", env.Error)
		}
		details, ok := env.Error.Details.(map[string]any)
		if !ok {
			t.Fatalf("rollout-get missing details: %#v", env.Error)
		}
		if details["category"] != "forbidden" || details["verb"] != "get" || details["resource"] != "deployments" || details["name"] != "web" || details["namespace"] != "team-a" {
			t.Fatalf("rollout-get details = %#v, want forbidden/get/deployments/web/team-a", details)
		}
	})

	t.Run("list replicasets 403 emits verb list and empty name", func(t *testing.T) {
		client := &fakeCluster{
			rolloutHistoryErr: &ResourceActionError{
				Verb:      "list",
				Group:     "apps",
				Version:   "v1",
				Resource:  "replicasets",
				Namespace: "team-a",
				Name:      "",
				Err:       apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "replicasets"}, "", errors.New("list replicasets denied")),
			},
		}
		responses := runRequests(t, client,
			request("rollout-list", "rollout.history", map[string]any{
				"group": "apps", "version": "v1", "resource": "deployments",
				"namespace": "team-a", "name": "web", "expectedUID": "dep-uid",
			}),
		)
		env := envelopeByID(t, responses, "rollout-list")
		if env.Error == nil || env.Error.Code != "kubernetes_error" {
			t.Fatalf("rollout-list error = %#v, want kubernetes_error", env.Error)
		}
		details, ok := env.Error.Details.(map[string]any)
		if !ok {
			t.Fatalf("rollout-list missing details: %#v", env.Error)
		}
		if details["category"] != "forbidden" || details["verb"] != "list" || details["resource"] != "replicasets" || details["namespace"] != "team-a" {
			t.Fatalf("rollout-list details = %#v, want forbidden/list/replicasets/team-a", details)
		}
		if name, exists := details["name"]; exists && name != "" {
			t.Fatalf("rollout-list details.name = %#v, want empty/omitted", name)
		}
	})
}

type errAfterLineReader struct {
	line []byte
	read bool
	err  error
}

func (r *errAfterLineReader) Read(p []byte) (int, error) {
	if !r.read {
		r.read = true
		return copy(p, r.line), nil
	}
	return 0, r.err
}

func (r *errAfterLineReader) Close() error { return nil }

func TestServerLogsStreamReattachAfterCompletionAndCancel(t *testing.T) {
	var (
		mu      sync.Mutex
		attempt int
	)
	var pipeWriter *io.PipeWriter
	t.Cleanup(func() {
		mu.Lock()
		pw := pipeWriter
		mu.Unlock()
		if pw != nil {
			_ = pw.Close()
		}
	})

	client := &fakeCluster{
		logsFn: func(_ context.Context, req PodLogRequest) (io.ReadCloser, error) {
			mu.Lock()
			attempt++
			current := attempt
			mu.Unlock()
			switch current {
			case 1:
				if req.Follow {
					t.Errorf("attempt 1 follow = true, want false")
				}
				return io.NopCloser(strings.NewReader("2026-12-16T00:00:01Z boot\n2026-12-16T00:00:02Z ready\n")), nil
			case 2:
				if !req.Follow {
					t.Errorf("attempt 2 follow = false, want true")
				}
				pr, pw := io.Pipe()
				mu.Lock()
				pipeWriter = pw
				mu.Unlock()
				go func() {
					_, _ = io.WriteString(pw, "2026-12-16T00:00:03Z live-tick\n")
				}()
				return pr, nil
			default:
				return io.NopCloser(strings.NewReader("2026-12-16T00:00:04Z reattached\n")), nil
			}
		},
	}

	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	// 1. Initial non-following snapshot streams 2 lines and completes.
	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-1", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","container":"web","follow":false,"timestamps":true}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-1", "response") &&
			countEnvelopes(values, "logs.data") >= 2 &&
			countEnvelopes(values, "logs.closed") >= 1
	})

	// 2. Immediate reattach with the same streamID enters live follow, emits a
	// line, and unblocks cleanly when cancelled.
	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-2", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","container":"web","follow":true,"timestamps":true}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-2", "response") && countEnvelopes(values, "logs.data") >= 3
	})
	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "cancel-2", Operation: "stream.cancel", StreamID: "pod-logs",
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "cancel-2", "response") && countEnvelopes(values, "logs.closed") >= 2
	})

	// 3. Reattach again with the same streamID immediately after cancellation.
	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-3", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","container":"web","follow":false,"timestamps":true}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-3", "response") &&
			countEnvelopes(values, "logs.data") >= 4 &&
			countEnvelopes(values, "logs.closed") >= 3
	})

	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("server did not stop after input closed")
	}

	values := decodeEnvelopes(t, output.String())
	for _, id := range []string{"logs-1", "logs-2", "logs-3"} {
		if resp := envelopeByID(t, values, id); resp.Error != nil {
			t.Fatalf("%s unexpectedly failed: %#v", id, resp.Error)
		}
	}
	if cancelResp := mustObject(t, envelopeByID(t, values, "cancel-2").Result); cancelResp["cancelled"] != true {
		t.Fatalf("cancel-2 result = %#v, want cancelled=true", cancelResp)
	}
	if countEnvelopes(values, "logs.error") != 0 {
		t.Fatalf("cancelled/completed log streams emitted unexpected logs.error: %#v", values)
	}
	var lines []string
	var closeReasons []string
	for _, env := range values {
		switch env.Type {
		case "logs.data":
			line, _ := mustObject(t, env.Result)["line"].(string)
			lines = append(lines, line)
		case "logs.closed":
			reason, _ := mustObject(t, env.Result)["reason"].(string)
			closeReasons = append(closeReasons, reason)
		}
	}
	wantLines := []string{
		"2026-12-16T00:00:01Z boot",
		"2026-12-16T00:00:02Z ready",
		"2026-12-16T00:00:03Z live-tick",
		"2026-12-16T00:00:04Z reattached",
	}
	if !reflect.DeepEqual(lines, wantLines) {
		t.Fatalf("streamed lines = %#v, want %#v", lines, wantLines)
	}
	wantReasons := []string{"completed", "cancelled", "completed"}
	if !reflect.DeepEqual(closeReasons, wantReasons) {
		t.Fatalf("close reasons = %#v, want %#v", closeReasons, wantReasons)
	}
	if got := testActiveStreamCount(server); got != 0 {
		t.Fatalf("activeStreamCount = %d, want 0", got)
	}
}

func TestServerLogsMidStreamReadErrorEmitsLogsErrorAndAllowsReattach(t *testing.T) {
	var (
		mu      sync.Mutex
		attempt int
	)
	client := &fakeCluster{
		logsFn: func(_ context.Context, _ PodLogRequest) (io.ReadCloser, error) {
			mu.Lock()
			attempt++
			current := attempt
			mu.Unlock()
			if current == 1 {
				return &errAfterLineReader{
					line: []byte("before-drop\n"),
					err:  errors.New("stream reset by peer"),
				}, nil
			}
			return io.NopCloser(strings.NewReader("recovered-line\n")), nil
		},
	}

	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-drop", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","follow":true}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-drop", "response") &&
			hasEnvelope(values, "", "logs.error") &&
			countEnvelopes(values, "logs.closed") >= 1
	})

	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-reattach", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","follow":false}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-reattach", "response") &&
			countEnvelopes(values, "logs.data") >= 2 &&
			countEnvelopes(values, "logs.closed") >= 2
	})

	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatalf("Run() error = %v", err)
	}

	values := decodeEnvelopes(t, output.String())
	if resp := envelopeByID(t, values, "logs-reattach"); resp.Error != nil {
		t.Fatalf("reattach after mid-stream error failed: %#v", resp.Error)
	}
	var sawResetError bool
	var closeReasons []string
	for _, env := range values {
		if env.Type == "logs.error" {
			msg, _ := mustObject(t, env.Result)["message"].(string)
			if strings.Contains(msg, "stream reset by peer") {
				sawResetError = true
			}
		}
		if env.Type == "logs.closed" {
			reason, _ := mustObject(t, env.Result)["reason"].(string)
			closeReasons = append(closeReasons, reason)
		}
	}
	if !sawResetError {
		t.Fatalf("missing mid-stream logs.error event: %#v", values)
	}
	if want := []string{"error", "completed"}; !reflect.DeepEqual(closeReasons, want) {
		t.Fatalf("close reasons = %#v, want %#v", closeReasons, want)
	}
	if got := testActiveStreamCount(server); got != 0 {
		t.Fatalf("activeStreamCount = %d, want 0", got)
	}
}

func TestServerLogsRBAC403ReleasesSlotAndAllowsRecoveryReattach(t *testing.T) {
	var (
		mu     sync.Mutex
		denied = true
	)
	client := &fakeCluster{
		logsFn: func(_ context.Context, _ PodLogRequest) (io.ReadCloser, error) {
			mu.Lock()
			isDenied := denied
			mu.Unlock()
			if isDenied {
				return nil, apierrors.NewForbidden(schema.GroupResource{Resource: "pods"}, "web-0", errors.New("pods/log denied"))
			}
			return io.NopCloser(strings.NewReader("recovered after rbac\n")), nil
		},
	}

	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-403", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","container":"web","follow":false}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-403", "response")
	})

	deniedResp := envelopeByID(t, decodeEnvelopes(t, output.String()), "logs-403")
	if deniedResp.Error == nil || deniedResp.Error.Code != "kubernetes_error" {
		t.Fatalf("logs-403 response = %#v, want kubernetes_error", deniedResp)
	}
	details, ok := deniedResp.Error.Details.(map[string]any)
	if !ok {
		t.Fatalf("logs-403 missing details: %#v", deniedResp.Error)
	}
	if details["category"] != "forbidden" || details["verb"] != "get" || details["resource"] != "pods" || details["subresource"] != "log" || details["namespace"] != "team-a" || details["name"] != "web-0" || details["scope"] != "namespace" {
		t.Fatalf("logs-403 details = %#v", details)
	}
	if got := testActiveStreamCount(server); got != 0 {
		t.Fatalf("activeStreamCount after 403 = %d, want 0", got)
	}

	mu.Lock()
	denied = false
	mu.Unlock()

	writeRequest(t, inputWriter, protocol.Request{
		Version: protocol.Version, ID: "logs-ok", Operation: "logs.open", StreamID: "pod-logs",
		Params: json.RawMessage(`{"namespace":"team-a","pod":"web-0","container":"web","follow":false}`),
	})
	waitFor(t, &output, func(values []protocol.Envelope) bool {
		return hasEnvelope(values, "logs-ok", "response") &&
			hasEnvelope(values, "", "logs.data") &&
			hasEnvelope(values, "", "logs.closed")
	})

	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	values := decodeEnvelopes(t, output.String())
	if resp := envelopeByID(t, values, "logs-ok"); resp.Error != nil {
		t.Fatalf("logs-ok unexpectedly failed: %#v", resp.Error)
	}
	var sawRecoveredLine, sawCompletedClose bool
	for _, env := range values {
		if env.Type == "logs.data" && mustObject(t, env.Result)["line"] == "recovered after rbac" {
			sawRecoveredLine = true
		}
		if env.Type == "logs.closed" && mustObject(t, env.Result)["reason"] == "completed" {
			sawCompletedClose = true
		}
	}
	if !sawRecoveredLine || !sawCompletedClose {
		t.Fatalf("missing recovered log stream lifecycle (line=%t closed=%t): %#v", sawRecoveredLine, sawCompletedClose, values)
	}
	if got := testActiveStreamCount(server); got != 0 {
		t.Fatalf("activeStreamCount after recovery = %d, want 0", got)
	}
}

func TestServerRolloutHistoryAndReadOnlyRollbackGuard(t *testing.T) {
	client := &fakeCluster{
		rolloutHistory: RolloutHistory{
			WorkloadKind: "Deployment", WorkloadName: "web", Namespace: "team-a", CurrentRevision: "2",
			Revisions: []RolloutRevision{
				{Kind: "ReplicaSet", Name: "web-rev2", UID: "rs-uid-2", Revision: "2", Status: "Active", Active: true, RollbackEligible: false},
				{Kind: "ReplicaSet", Name: "web-rev1", UID: "rs-uid-1", Revision: "1", Status: "Inactive", Active: false, RollbackEligible: true},
			},
		},
	}

	inputReader, inputWriter := io.Pipe()
	var output lockedBuffer
	server := NewServer(client, inputReader, &output)
	done := make(chan error, 1)
	go func() { done <- server.Run(context.Background()) }()

	writeRequest(t, inputWriter, request("ro-on", "policy.readOnly", map[string]any{"enabled": true}))
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "ro-on", "response") })

	writeRequest(t, inputWriter, request("history", "rollout.history", map[string]any{
		"group": "apps", "version": "v1", "resource": "deployments",
		"namespace": "team-a", "name": "web", "expectedUID": "dep-uid-1",
	}))
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "history", "response") })

	writeRequest(t, inputWriter, request("rollback-ro", "deployment.rollback", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1", "confirm": true,
	}))
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "rollback-ro", "response") })

	writeRequest(t, inputWriter, request("ro-off", "policy.readOnly", map[string]any{"enabled": false}))
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "ro-off", "response") })

	writeRequest(t, inputWriter, request("rollback-unconfirmed", "deployment.rollback", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1",
	}))
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "rollback-unconfirmed", "response") })

	writeRequest(t, inputWriter, request("rollback-ok", "deployment.rollback", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1", "confirm": true,
	}))
	waitFor(t, &output, func(values []protocol.Envelope) bool { return hasEnvelope(values, "rollback-ok", "response") })

	if err := inputWriter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatalf("Run() error = %v", err)
	}

	values := decodeEnvelopes(t, output.String())
	historyResp := envelopeByID(t, values, "history")
	if historyResp.Error != nil {
		t.Fatalf("rollout.history in read-only mode failed: %#v", historyResp.Error)
	}
	history := decodeResult[RolloutHistory](t, historyResp.Result)
	if history.CurrentRevision != "2" || len(history.Revisions) != 2 || !history.Revisions[0].Active || !history.Revisions[1].RollbackEligible {
		t.Fatalf("history = %#v", history)
	}
	if got := envelopeByID(t, values, "rollback-ro").Error; got == nil || got.Code != "read_only" {
		t.Fatalf("read-only rollback error = %#v, want read_only", got)
	}
	if got := envelopeByID(t, values, "rollback-unconfirmed").Error; got == nil || got.Code != "confirmation_required" {
		t.Fatalf("unconfirmed rollback error = %#v, want confirmation_required", got)
	}
	if got := envelopeByID(t, values, "rollback-ok").Error; got != nil {
		t.Fatalf("confirmed rollback error = %#v", got)
	}
	client.mu.Lock()
	rollbacks := append([]DeploymentRollbackRequest(nil), client.rollbacks...)
	client.mu.Unlock()
	if want := []DeploymentRollbackRequest{{Namespace: "team-a", ReplicaSet: "web-rev1", ExpectedRSUID: "rs-uid-1"}}; !reflect.DeepEqual(rollbacks, want) {
		t.Fatalf("rollbacks = %#v, want %#v", rollbacks, want)
	}

	forbiddenClient := &fakeCluster{
		rollbackDeploymentErr: apierrors.NewForbidden(schema.GroupResource{Group: "apps", Resource: "deployments"}, "web", errors.New("deployments update denied")),
	}
	forbiddenResp := envelopeByID(t, runRequests(t, forbiddenClient, request("rollback-403", "deployment.rollback", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1", "confirm": true,
	})), "rollback-403")
	if forbiddenResp.Error == nil || forbiddenResp.Error.Code != "kubernetes_error" {
		t.Fatalf("rollback-403 error = %#v, want kubernetes_error", forbiddenResp.Error)
	}
	details, ok := forbiddenResp.Error.Details.(map[string]any)
	if !ok || details["category"] != "forbidden" || details["verb"] != "update" || details["group"] != "apps" || details["resource"] != "deployments" || details["name"] != "web" || details["namespace"] != "team-a" {
		t.Fatalf("rollback-403 details = %#v", forbiddenResp.Error.Details)
	}
}

var _ ClusterClient = (*fakeCluster)(nil)
var _ watch.Interface = (*contextWatch)(nil)

func TestStreamErrorEventsAreRedacted(t *testing.T) {
	t.Parallel()

	client := &fakeCluster{execErr: errors.New("upgrade failed: Authorization: Bearer stream-secret-tok reading /Users/alice/.kube/config")}
	encoded, err := json.Marshal(request("exec-leak", "exec.open", map[string]any{"streamID": "s1", "namespace": "demo", "pod": "api", "command": []string{"true"}}))
	if err != nil {
		t.Fatal(err)
	}
	// Keep stdin open until the stream closes: EOF shuts the server down, and a
	// stream cancelled that way reports "cancelled" instead of its error.
	input, requests := io.Pipe()
	var output lockedBuffer
	done := make(chan error, 1)
	go func() { done <- NewServer(client, input, &output).Run(context.Background()) }()
	if _, err := requests.Write(append(encoded, '\n')); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(5 * time.Second); !strings.Contains(output.String(), `"exec.closed"`); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("exec.closed never arrived: %s", output.String())
		}
	}
	if err := requests.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	wire := output.String()
	if !strings.Contains(wire, "upgrade failed") {
		t.Fatalf("exec error event missing: %s", wire)
	}
	for _, secret := range []string{"stream-secret-tok", "/Users/alice"} {
		if strings.Contains(wire, secret) {
			t.Errorf("stream events leaked %q: %s", secret, wire)
		}
	}
}
