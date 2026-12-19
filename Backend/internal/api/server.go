package api

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"reflect"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/k9k-app/k9k/backend/internal/config"
	"github.com/k9k-app/k9k/backend/internal/protocol"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/tools/remotecommand"
	kubeexec "k8s.io/client-go/util/exec"
	"sigs.k8s.io/yaml"
)

const maxRequestBytes = 16 << 20

const (
	maxExecInputChunkBytes  = 64 << 10
	maxExecInputQueueChunks = 32
	maxExecOutputChunkBytes = 64 << 10
)

// ClusterClient is the narrow Kubernetes surface used by the IPC server. It is
// intentionally an interface so the protocol can be exercised without a live
// cluster.
type ClusterClient interface {
	KubeconfigStatus() (KubeconfigStatus, error)
	ReloadKubeconfig(KubeconfigReloadRequest) (KubeconfigStatus, error)
	Contexts() ([]Context, error)
	InspectContext(name string) (KubeconfigContextInspection, error)
	SelectContext(name string) error
	UpdateContextNamespace(name, namespace string) error
	RenameContext(name, newName string) error
	CopyContext(source, newName, namespace string) error
	DeleteContext(name string) error
	Namespaces(context.Context) ([]string, error)
	Discovery(context.Context) ([]ResourceType, error)
	List(context.Context, schema.GroupVersionResource, string, bool, string, string) ([]ResourceSummary, error)
	ListPage(context.Context, schema.GroupVersionResource, string, bool, ResourceListQuery) (ResourceListPage, error)
	RolloutHistory(context.Context, RolloutHistoryRequest) (RolloutHistory, error)
	Get(context.Context, schema.GroupVersionResource, string, string, bool) (*unstructured.Unstructured, error)
	Watch(context.Context, schema.GroupVersionResource, string, bool, string, string, string) (watch.Interface, error)
	Delete(context.Context, schema.GroupVersionResource, string, string, bool) error
	// DeleteManifest performs a UID-preconditioned delete for the manifest
	// directory flow. It prevents a recreated name from being deleted after a
	// successful batch preflight.
	DeleteManifest(context.Context, ManifestIdentity) error
	Patch(context.Context, schema.GroupVersionResource, string, string, bool, []byte) (*unstructured.Unstructured, error)
	Manifest(context.Context, schema.GroupVersionResource, string, string, bool) (ManifestDocument, error)
	ApplyManifest(context.Context, ManifestApplyRequest) (*unstructured.Unstructured, error)
	PodLogs(context.Context, PodLogRequest) (io.ReadCloser, error)
	Events(context.Context, string, string) ([]ClusterEvent, error)
	Metrics(context.Context, MetricsQuery) ([]ResourceMetrics, error)
	DrainNode(context.Context, NodeDrainRequest) (NodeDrainResult, error)
	ResolveNodeShell(context.Context, string, string, string, string) (NodeShellTarget, error)
	DebugPod(context.Context, PodDebugRequest) (PodDebugResult, error)
	TriggerCronJob(context.Context, CronJobTriggerRequest) (CronJobTriggerResult, error)
	RollbackDeployment(context.Context, DeploymentRollbackRequest) (DeploymentRollbackResult, error)
	RollbackHelm(context.Context, HelmRollbackRequest) (HelmRollbackResult, error)
	UninstallHelm(context.Context, HelmUninstallRequest) (HelmUninstallResult, error)
	PlanHelmUpgrade(context.Context, HelmUpgradeRequest) (HelmUpgradePlan, error)
	UpgradeHelm(context.Context, HelmUpgradeRequest) (HelmUpgradeResult, error)
	CheckAccess(context.Context, AccessCheck) (AccessReview, error)
	EffectiveRBAC(context.Context, EffectiveRBACRequest) (EffectiveRBACAnalysis, error)
	PortForward(context.Context, PortForwardRequest, func(PortForwardBinding)) error
	PodExec(context.Context, PodExecRequest, PodExecStreams) error
}

// Server dispatches K9k's newline-delimited JSON protocol. Concurrent request
// handling keeps cancellation responsive while writeMu guarantees each emitted
// envelope remains one complete JSON line.
type Server struct {
	cluster ClusterClient
	in      io.Reader
	out     io.Writer

	writeMu         sync.Mutex
	streamMu        sync.Mutex
	streams         map[string]streamEntry
	nextStreamToken uint64
	// Context selection is a stream barrier.  A stream captures the current
	// generation at registration; once a switch starts, old generations cannot
	// emit events while the next Kubernetes clients are being installed.
	contextMu              sync.RWMutex
	contextSelectMu        sync.Mutex
	contextGeneration      uint64
	contextSwitching       bool
	contextSwitchesPending int
	execMu                 sync.Mutex
	execs                  map[string]*execSession
	policyMu               sync.RWMutex
	readOnly               bool
	work                   sync.WaitGroup
}

func NewServer(cluster ClusterClient, input io.Reader, output io.Writer) *Server {
	return &Server{
		cluster: cluster,
		in:      input,
		out:     output,
		streams: make(map[string]streamEntry),
		execs:   make(map[string]*execSession),
	}
}

// Run returns only after input closes and every in-flight operation has exited.
// A bad request is reported to the peer without terminating the backend.
func (s *Server) Run(ctx context.Context) error {
	if s.cluster == nil {
		return errors.New("Kubernetes client is required")
	}
	if s.in == nil || s.out == nil {
		return errors.New("stdin and stdout are required")
	}

	readErr := make(chan error, 1)
	go func() { readErr <- s.readRequests(ctx) }()

	select {
	case err := <-readErr:
		s.cancelAllStreams()
		s.work.Wait()
		return err
	case <-ctx.Done():
		s.cancelAllStreams()
		s.work.Wait()
		return nil
	}
}

func (s *Server) readRequests(ctx context.Context) error {
	scanner := bufio.NewScanner(s.in)
	scanner.Buffer(make([]byte, 64*1024), maxRequestBytes)
	for scanner.Scan() {
		var raw json.RawMessage
		if err := json.Unmarshal(scanner.Bytes(), &raw); err != nil {
			s.writeFailure("", "parse_error", err, nil)
			continue
		}

		var request protocol.Request
		if err := json.Unmarshal(raw, &request); err != nil {
			s.writeFailure("", "parse_error", err, nil)
			continue
		}
		if request.Version != protocol.Version {
			s.writeFailure(request.ID, "unsupported_version", fmt.Errorf("unsupported protocol version %d", request.Version), map[string]any{"supported": protocol.Version})
			continue
		}
		if request.ID == "" {
			s.writeFailure("", "invalid_request", errors.New("request id is required"), nil)
			continue
		}
		if request.Operation == "" {
			s.writeFailure(request.ID, "invalid_request", errors.New("operation is required"), nil)
			continue
		}

		// Input and resize frames must retain their NDJSON arrival order. Both
		// operations are bounded/non-blocking, so handling them on the reader
		// goroutine cannot stall cancellation or ordinary API requests.
		if request.Operation == "exec.stdin" || request.Operation == "exec.stdin.close" || request.Operation == "exec.resize" {
			s.dispatch(ctx, request)
			continue
		}

		s.work.Add(1)
		go func(request protocol.Request) {
			defer s.work.Done()
			s.dispatch(ctx, request)
		}(request)
	}
	if err := scanner.Err(); err != nil {
		s.writeFailure("", "parse_error", err, nil)
		return err
	}
	return nil
}

func (s *Server) dispatch(ctx context.Context, request protocol.Request) {
	if s.isReadOnly() && protectedReadOnlyOperation(request.Operation) {
		s.writeFailure(request.ID, "read_only", errors.New("K9k is in read-only mode; disable it explicitly before performing this operation"), nil)
		return
	}
	if request.Operation == "resource.watch" {
		s.startWatch(ctx, request)
		return
	}
	if request.Operation == "logs.open" {
		s.startLogs(ctx, request)
		return
	}
	if request.Operation == "portforward.open" {
		s.startPortForward(ctx, request)
		return
	}
	if request.Operation == "exec.open" {
		s.startExec(ctx, request)
		return
	}
	if request.Operation == "attach.open" {
		s.startAttach(ctx, request)
		return
	}

	result, opErr := s.handle(ctx, request)
	if opErr != nil {
		s.writeFailure(request.ID, opErr.code, opErr.err, opErr.details)
		return
	}
	s.write(protocol.Response(request.ID, result))
}

func (s *Server) isReadOnly() bool       { s.policyMu.RLock(); defer s.policyMu.RUnlock(); return s.readOnly }
func (s *Server) setReadOnly(value bool) { s.policyMu.Lock(); s.readOnly = value; s.policyMu.Unlock() }

// registerContextStream reserves a stream only while the selected Kubernetes
// context is stable.  A request that races a context switch gets a structured
// failure instead of attaching to clients that are about to be replaced.
func (s *Server) registerContextStream(requestID, streamID string, cancel context.CancelFunc) (uint64, uint64, bool) {
	s.contextMu.RLock()
	defer s.contextMu.RUnlock()
	if s.contextSwitching {
		cancel()
		s.writeFailure(requestID, "context_switching", errors.New("Kubernetes context is changing; retry the stream after the switch completes"), nil)
		return 0, 0, true
	}
	token, rejected := s.registerStreamFailureWithToken(requestID, streamID, cancel)
	if rejected {
		return 0, 0, true
	}
	return token, s.contextGeneration, false
}

// selectContext serializes the complete stream-barrier and client-replacement
// interval. A second requested switch keeps the barrier closed while waiting
// for the first to finish, so no stream can attach to transient A clients
// between A and B selections.
func (s *Server) selectContext(name string) error {
	s.contextMu.Lock()
	s.contextSwitching = true
	s.contextSwitchesPending++
	s.contextGeneration++
	s.cancelAllStreams()
	s.contextMu.Unlock()

	s.contextSelectMu.Lock()
	err := s.cluster.SelectContext(name)
	s.contextSelectMu.Unlock()

	s.contextMu.Lock()
	s.contextSwitchesPending--
	if s.contextSwitchesPending == 0 {
		s.contextSwitching = false
	}
	s.contextMu.Unlock()
	return err
}

// reloadKubeconfig shares the same stream barrier as selectContext so no
// active watch, log, exec, attach, or port-forward stream can outlive a
// kubeconfig reload or explicit file switch.
func (s *Server) reloadKubeconfig(request KubeconfigReloadRequest) (KubeconfigStatus, error) {
	s.contextMu.Lock()
	s.contextSwitching = true
	s.contextSwitchesPending++
	s.contextGeneration++
	s.cancelAllStreams()
	s.contextMu.Unlock()

	s.contextSelectMu.Lock()
	status, err := s.cluster.ReloadKubeconfig(request)
	s.contextSelectMu.Unlock()

	s.contextMu.Lock()
	s.contextSwitchesPending--
	if s.contextSwitchesPending == 0 {
		s.contextSwitching = false
	}
	s.contextMu.Unlock()
	return status, err
}

func (s *Server) writeStreamResponse(requestID, streamID string, generation uint64, result any) bool {
	s.contextMu.RLock()
	current := !s.contextSwitching && generation == s.contextGeneration
	if current {
		s.write(protocol.Response(requestID, result))
	}
	s.contextMu.RUnlock()
	if !current {
		s.writeFailure(requestID, "context_switched", fmt.Errorf("stream %q was cancelled because the Kubernetes context changed", streamID), nil)
	}
	return current
}

func (s *Server) writeStreamEvent(streamID string, generation uint64, event string, result any) {
	s.contextMu.RLock()
	if !s.contextSwitching && generation == s.contextGeneration {
		s.write(protocol.Event(streamID, event, result))
	}
	s.contextMu.RUnlock()
}

// closeStreamWithEvent atomically releases the stream slot and emits the
// terminal closed event in the global contextMu -> streamMu -> writeMu order.
// That guarantees a client reattaching immediately upon receiving *.closed
// never races stream_exists and never receives a stale closed event after
// the replacement stream starts.
func (s *Server) closeStreamWithEvent(streamID string, token, generation uint64, event string, result any) {
	s.contextMu.RLock()
	defer s.contextMu.RUnlock()
	s.streamMu.Lock()
	if entry, exists := s.streams[streamID]; exists && entry.token == token {
		delete(s.streams, streamID)
	}
	if !s.contextSwitching && generation == s.contextGeneration {
		s.write(protocol.Event(streamID, event, result))
	}
	s.streamMu.Unlock()
}

// protectedReadOnlyOperation blocks configuration/kubeconfig writes, cluster
// mutations, and interactive pod transports. Read-only in-memory context
// selection and kubeconfig reloads remain allowed so operators can safely
// inspect clusters or recover from broken configs without disabling read-only.
func protectedReadOnlyOperation(operation string) bool {
	switch operation {
	case "context.update", "context.rename", "context.copy", "context.delete", "config.write",
		"resource.patch", "resource.delete", "resource.scale", "manifest.apply", "manifest.applyBatch", "manifest.applyMixed", "manifest.deleteBatch",
		"node.drain", "pod.debug", "cronjob.trigger", "deployment.rollback", "exec.open", "attach.open", "portforward.open",
		"helm.rollback", "helm.uninstall", "helm.upgrade":
		return true
	default:
		return false
	}
}

type operationError struct {
	code    string
	err     error
	details any
}

// ResourceActionError wraps a Kubernetes API error with the exact verb and
// resource target that failed, allowing multi-step operations such as rollout
// history (GET workload followed by LIST revision objects) to report accurate
// RBAC recovery details.
type ResourceActionError struct {
	Verb      string
	Group     string
	Version   string
	Resource  string
	Namespace string
	Name      string
	Err       error
}

func (e *ResourceActionError) Error() string {
	if e == nil || e.Err == nil {
		return ""
	}
	return e.Err.Error()
}

func (e *ResourceActionError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

func invalidParams(err error) *operationError {
	return &operationError{code: "invalid_params", err: err}
}
func kubeError(err error) *operationError {
	return &operationError{code: "kubernetes_error", err: err, details: classifyKubeError(err)}
}

// execInput is a bounded, cancellable Reader for interactive terminal bytes.
// Requests are accepted by the scanner in wire order, then remotecommand pulls
// them as the API server is ready. The finite queue keeps a disconnected or
// slow pod from allowing unbounded helper memory growth.
type execInput struct {
	chunks  chan []byte
	done    chan struct{}
	once    sync.Once
	pending []byte
}

func newExecInput() *execInput {
	return &execInput{
		chunks: make(chan []byte, maxExecInputQueueChunks),
		done:   make(chan struct{}),
	}
}

func (in *execInput) Read(destination []byte) (int, error) {
	for len(in.pending) == 0 {
		select {
		case chunk := <-in.chunks:
			in.pending = chunk
		case <-in.done:
			return 0, io.EOF
		}
	}
	n := copy(destination, in.pending)
	in.pending = in.pending[n:]
	return n, nil
}

func (in *execInput) Enqueue(data []byte) error {
	if len(data) > maxExecInputChunkBytes {
		return fmt.Errorf("exec input must not exceed %d bytes", maxExecInputChunkBytes)
	}
	copyOfData := append([]byte(nil), data...)
	select {
	case <-in.done:
		return io.ErrClosedPipe
	default:
	}
	select {
	case <-in.done:
		return io.ErrClosedPipe
	case in.chunks <- copyOfData:
		return nil
	default:
		return errExecInputBackpressure
	}
}

func (in *execInput) Close() { in.once.Do(func() { close(in.done) }) }

var errExecInputBackpressure = errors.New("exec input queue is full; wait for the terminal to drain")

// resizeQueue follows the client-go TerminalSizeQueue contract. It begins
// with an explicit initial size and coalesces later resizes: terminal programs
// only need the current dimensions, not every intermediate drag position.
type resizeQueue struct {
	sizes chan remotecommand.TerminalSize
	done  chan struct{}
	once  sync.Once
}

func newResizeQueue(columns, rows uint16) *resizeQueue {
	queue := &resizeQueue{sizes: make(chan remotecommand.TerminalSize, 1), done: make(chan struct{})}
	queue.sizes <- remotecommand.TerminalSize{Width: columns, Height: rows}
	return queue
}

func (q *resizeQueue) Next() *remotecommand.TerminalSize {
	select {
	case size := <-q.sizes:
		return &size
	case <-q.done:
		return nil
	}
}

func (q *resizeQueue) Resize(columns, rows uint16) error {
	if columns == 0 || rows == 0 {
		return errors.New("columns and rows must be positive")
	}
	select {
	case <-q.done:
		return io.ErrClosedPipe
	default:
	}
	size := remotecommand.TerminalSize{Width: columns, Height: rows}
	select {
	case q.sizes <- size:
		return nil
	default:
		// There is one queued resize. Replace it with the current dimensions.
		select {
		case <-q.sizes:
		default:
		}
		select {
		case <-q.done:
			return io.ErrClosedPipe
		case q.sizes <- size:
			return nil
		default:
			return nil
		}
	}
}

func (q *resizeQueue) Close() { q.once.Do(func() { close(q.done) }) }

type execSession struct {
	input  *execInput
	resize *resizeQueue
	stdin  bool
}

// execEventWriter preserves every remote byte using base64, including ANSI
// escape sequences and non-UTF-8 output. The GUI can therefore feed the
// decoded bytes directly to a terminal emulator without newline heuristics.
type execEventWriter struct {
	server     *Server
	streamID   string
	generation uint64
	event      string
}

func (w execEventWriter) Write(data []byte) (int, error) {
	written := len(data)
	for len(data) > 0 {
		length := len(data)
		if length > maxExecOutputChunkBytes {
			length = maxExecOutputChunkBytes
		}
		w.server.writeStreamEvent(w.streamID, w.generation, w.event, map[string]any{
			"encoding": "base64", "dataBase64": base64.StdEncoding.EncodeToString(data[:length]),
		})
		data = data[length:]
	}
	return written, nil
}

func (s *Server) handle(ctx context.Context, request protocol.Request) (any, *operationError) {
	switch request.Operation {
	case "health", "health.ping", "ping":
		return map[string]any{"status": "ok", "protocolVersion": protocol.Version}, nil
	case "policy.readOnly":
		var params struct {
			Enabled bool `json:"enabled"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		s.setReadOnly(params.Enabled)
		return map[string]any{"enabled": params.Enabled}, nil
	case "config.summary":
		var params struct {
			Directory string `json:"directory"`
		}
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		result, err := config.LoadSummary(params.Directory)
		if err != nil {
			return nil, &operationError{code: "config_error", err: err}
		}
		return result, nil
	case "config.document":
		var params struct {
			Directory string `json:"directory"`
			Name      string `json:"name"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		result, err := config.LoadDocument(params.Directory, params.Name)
		if err != nil {
			return nil, &operationError{code: "config_error", err: err}
		}
		return result, nil
	case "config.write":
		var params struct {
			Directory      string `json:"directory"`
			Name           string `json:"name"`
			ExpectedSHA256 string `json:"expectedSHA256"`
			Content        string `json:"content"`
			Confirm        bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("configuration write requires confirm: true")}
		}
		result, err := config.SaveDocument(params.Directory, params.Name, params.ExpectedSHA256, params.Content)
		if err != nil {
			return nil, &operationError{code: "config_error", err: err}
		}
		return result, nil
	case "kubeconfig.status":
		result, err := s.cluster.KubeconfigStatus()
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case "kubeconfig.reload":
		var params KubeconfigReloadRequest
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		params.Path = strings.TrimSpace(params.Path)
		if params.Path != "" && params.UseDefault {
			return nil, invalidParams(errors.New("provide either path or useDefault, not both"))
		}
		result, err := s.reloadKubeconfig(params)
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case "context.list":
		result, err := s.cluster.Contexts()
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case "context.inspect":
		var params struct {
			Name string `json:"name"`
		}
		if len(request.Params) != 0 && string(request.Params) != "null" {
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return nil, invalidParams(fmt.Errorf("decode params: %w", err))
			}
		}
		result, err := s.cluster.InspectContext(strings.TrimSpace(params.Name))
		if err != nil {
			return nil, kubeError(err)
		}
		return result, nil
	case "context.select":
		var params struct {
			Name string `json:"name"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if params.Name == "" {
			return nil, invalidParams(errors.New("name is required"))
		}
		// Streams own clients captured at open time.  Fence and cancel every
		// one before replacing those clients so an old-cluster terminal, log,
		// watch, or tunnel can never outlive the selected context.
		err := s.selectContext(params.Name)
		if err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"selected": params.Name}, nil
	case "context.update":
		var params struct {
			Name      string `json:"name"`
			Namespace string `json:"namespace"`
			Confirm   bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		params.Namespace = strings.TrimSpace(params.Namespace)
		if params.Name == "" {
			return nil, invalidParams(errors.New("context name is required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("kubeconfig context update requires confirm: true")}
		}
		if err := s.cluster.UpdateContextNamespace(params.Name, params.Namespace); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"name": params.Name, "namespace": params.Namespace, "updated": true}, nil
	case "context.rename":
		var params struct {
			Name    string `json:"name"`
			NewName string `json:"newName"`
			Confirm bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		params.NewName = strings.TrimSpace(params.NewName)
		if params.Name == "" || params.NewName == "" {
			return nil, invalidParams(errors.New("context name and newName are required"))
		}
		if params.Name == params.NewName {
			return nil, invalidParams(errors.New("new context name must be different"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("kubeconfig context rename requires confirm: true")}
		}
		if err := s.cluster.RenameContext(params.Name, params.NewName); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"name": params.Name, "newName": params.NewName, "renamed": true}, nil
	case "context.copy":
		var params struct {
			Source    string `json:"source"`
			NewName   string `json:"newName"`
			Namespace string `json:"namespace"`
			Confirm   bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Source, params.NewName, params.Namespace = strings.TrimSpace(params.Source), strings.TrimSpace(params.NewName), strings.TrimSpace(params.Namespace)
		if params.Source == "" || params.NewName == "" {
			return nil, invalidParams(errors.New("source and newName are required"))
		}
		if params.Source == params.NewName {
			return nil, invalidParams(errors.New("new context name must be different"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("kubeconfig context copy requires confirm: true")}
		}
		if err := s.cluster.CopyContext(params.Source, params.NewName, params.Namespace); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"source": params.Source, "name": params.NewName, "namespace": params.Namespace, "copied": true}, nil
	case "context.delete":
		var params struct {
			Name    string `json:"name"`
			Confirm bool   `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Name = strings.TrimSpace(params.Name)
		if params.Name == "" {
			return nil, invalidParams(errors.New("context name is required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("kubeconfig context deletion requires confirm: true")}
		}
		if err := s.cluster.DeleteContext(params.Name); err != nil {
			return nil, kubeError(err)
		}
		return map[string]any{"name": params.Name, "deleted": true}, nil
	case "namespace.list":
		result, err := s.cluster.Namespaces(ctx)
		if err != nil {
			return nil, kubeErrorWithContext(err, errorContext{Verb: "list", Version: "v1", Resource: "namespaces", Namespaced: boolPtr(false)})
		}
		return result, nil
	case "discovery.list":
		result, err := s.cluster.Discovery(ctx)
		if err != nil {
			return nil, kubeErrorWithContext(err, errorContext{Verb: "get", Resource: "discovery", Namespaced: boolPtr(false)})
		}
		return result, nil
	case "resource.list":
		params, err := decodeResourceParams(request.Params, false)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, listErr := s.cluster.List(ctx, params.gvr(), params.Namespace, params.isNamespaced(), params.Selector, params.FieldSelector)
		if listErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(listErr, errorContext{Verb: "list", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Namespaced: &namespaced})
		}
		return result, nil
	case "resource.listPage":
		params, err := decodeResourceListPageParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, listErr := s.cluster.ListPage(ctx, params.gvr(), params.Namespace, params.isNamespaced(), params.listQuery())
		if listErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(listErr, errorContext{Verb: "list", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Namespaced: &namespaced})
		}
		return result, nil
	case "rollout.history":
		var params RolloutHistoryRequest
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Group, params.Version, params.Resource = strings.TrimSpace(params.Group), strings.TrimSpace(params.Version), strings.TrimSpace(params.Resource)
		params.Namespace, params.Name, params.ExpectedUID = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.Name), strings.TrimSpace(params.ExpectedUID)
		if params.Group != "apps" || params.Version != "v1" || !rolloutHistoryResource(params.Resource) || params.Namespace == "" || params.Name == "" || params.ExpectedUID == "" {
			return nil, invalidParams(errors.New("apps/v1 workload namespace, name, and expectedUID are required"))
		}
		result, historyErr := s.cluster.RolloutHistory(ctx, params)
		if historyErr != nil {
			if errors.Is(historyErr, ErrManifestIdentityMismatch) {
				return nil, &operationError{code: "identity_mismatch", err: historyErr}
			}
			meta := errorContext{
				Verb: "list", Group: params.Group, Version: params.Version, Resource: params.Resource,
				Namespace: params.Namespace, Name: params.Name, Namespaced: boolPtr(true), AllowStatusResourceOverride: true,
			}
			var actionErr *ResourceActionError
			if errors.As(historyErr, &actionErr) {
				meta = errorContext{
					Verb:       actionErr.Verb,
					Group:      actionErr.Group,
					Version:    actionErr.Version,
					Resource:   actionErr.Resource,
					Namespace:  actionErr.Namespace,
					Name:       actionErr.Name,
					Namespaced: boolPtr(true),
				}
				if meta.Verb == "" {
					meta.Verb = "list"
				}
				if meta.Group == "" {
					meta.Group = params.Group
				}
				if meta.Version == "" {
					meta.Version = params.Version
				}
				if meta.Resource == "" {
					meta.Resource = params.Resource
				}
				if meta.Namespace == "" {
					meta.Namespace = params.Namespace
				}
			}
			return nil, kubeErrorWithContext(historyErr, meta)
		}
		return result, nil
	case "resource.get":
		params, err := decodeResourceParams(request.Params, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, getErr := s.cluster.Get(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
		if getErr != nil {
			namespaced := params.isNamespaced()
			return nil, kubeErrorWithContext(getErr, errorContext{Verb: "get", Group: params.Group, Version: params.Version, Resource: params.Resource, Namespace: params.Namespace, Name: params.Name, Namespaced: &namespaced})
		}
		return result.Object, nil
	case "helm.history":
		var params struct {
			Namespace string `json:"namespace"`
			Release   string `json:"release"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		namespace, release, err := validateHelmHistoryParams(params.Namespace, params.Release)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, historyErr := s.helmHistory(ctx, namespace, release)
		if historyErr != nil {
			return nil, kubeError(historyErr)
		}
		return result, nil
	case "helm.inspect":
		var params HelmReleaseInspectionRequest
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params, err := validateHelmInspectionParams(params)
		if err != nil {
			if strings.Contains(err.Error(), "acknowledgeSensitive") {
				return nil, &operationError{code: "confirmation_required", err: err}
			}
			return nil, invalidParams(err)
		}
		result, inspectErr := s.helmInspect(ctx, params)
		if inspectErr != nil {
			return nil, kubeError(inspectErr)
		}
		return result, nil
	case "helm.repository.inspect":
		var params struct {
			Document string `json:"document"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		result, inspectErr := inspectHelmRepositoryConfig(params.Document)
		if inspectErr != nil {
			return nil, invalidParams(inspectErr)
		}
		return result, nil
	case "helm.rollback":
		var params struct {
			HelmRollbackRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, err := validateHelmRollbackParams(params.HelmRollbackRequest)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("Helm rollback requires confirm: true")}
		}
		if err := s.verifyHelmRollback(ctx, validated); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: "stale_release", err: err}
			}
			return nil, kubeError(err)
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "create", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, rollbackErr := s.cluster.RollbackHelm(ctx, validated)
		if rollbackErr != nil {
			return nil, kubeError(rollbackErr)
		}
		return result, nil
	case "helm.uninstall":
		var params struct {
			HelmUninstallRequest
			Confirm          bool   `json:"confirm"`
			ConfirmationText string `json:"confirmationText"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, err := validateHelmUninstallParams(params.HelmUninstallRequest)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm || strings.TrimSpace(params.ConfirmationText) != validated.Release {
			return nil, &operationError{code: "confirmation_required", err: errors.New("Helm uninstall requires confirm: true and the exact release name in confirmationText")}
		}
		if err := s.verifyHelmCurrentRevision(ctx, validated.Namespace, validated.Release, validated.ExpectedStorageName, validated.ExpectedRevision); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: "stale_release", err: err}
			}
			return nil, kubeError(err)
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, uninstallErr := s.cluster.UninstallHelm(ctx, validated)
		if uninstallErr != nil {
			return nil, kubeError(uninstallErr)
		}
		return result, nil
	case "helm.upgrade.plan":
		var params struct {
			HelmUpgradeRequest
			AcknowledgeSensitive bool `json:"acknowledgeSensitive"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, err := validateHelmUpgradeParams(params.HelmUpgradeRequest, false)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.AcknowledgeSensitive {
			return nil, &operationError{code: "confirmation_required", err: errors.New("Helm upgrade planning requires acknowledgeSensitive: true because rendered manifests and values may reveal secrets")}
		}
		if err := s.verifyHelmCurrentRevision(ctx, validated.Namespace, validated.Release, validated.ExpectedStorageName, validated.ExpectedRevision); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: "stale_release", err: err}
			}
			return nil, kubeError(err)
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "create", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, planErr := s.cluster.PlanHelmUpgrade(ctx, validated)
		if planErr != nil {
			return nil, kubeError(planErr)
		}
		archive, _ := base64.StdEncoding.DecodeString(validated.ChartArchiveBase64)
		result.PlanDigest = helmUpgradeDigest(validated, archive)
		return result, nil
	case "helm.upgrade":
		var params struct {
			HelmUpgradeRequest
			Confirm              bool `json:"confirm"`
			AcknowledgeSensitive bool `json:"acknowledgeSensitive"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		validated, err := validateHelmUpgradeParams(params.HelmUpgradeRequest, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		if !params.Confirm || !params.AcknowledgeSensitive {
			return nil, &operationError{code: "confirmation_required", err: errors.New("Helm upgrade requires confirm: true and acknowledgeSensitive: true after reviewing its plan")}
		}
		if err := s.verifyHelmCurrentRevision(ctx, validated.Namespace, validated.Release, validated.ExpectedStorageName, validated.ExpectedRevision); err != nil {
			if errors.Is(err, ErrHelmReleaseChanged) || errors.Is(err, ErrHelmReleaseUnsafe) {
				return nil, &operationError{code: "stale_release", err: err}
			}
			return nil, kubeError(err)
		}
		if accessErr := s.checkHelmStorageAccess(ctx, validated.Namespace, "get", "list", "create", "update"); accessErr != nil {
			return nil, accessErr
		}
		result, upgradeErr := s.cluster.UpgradeHelm(ctx, validated)
		if upgradeErr != nil {
			return nil, kubeError(upgradeErr)
		}
		return result, nil
	case "relationships.get":
		params, err := decodeResourceParams(request.Params, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, relationshipErr := s.relationships(ctx, params)
		if relationshipErr != nil {
			return nil, kubeError(relationshipErr)
		}
		return result, nil
	case "manifest.get":
		params, err := decodeResourceParams(request.Params, true)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, manifestErr := s.cluster.Manifest(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
		if manifestErr != nil {
			return nil, kubeError(manifestErr)
		}
		return result, nil
	case "manifest.diff":
		params, err := decodeManifestApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		if params.Create {
			return nil, invalidParams(errors.New("manifest diff requires an existing selected resource"))
		}
		result, diffErr := s.diffManifest(ctx, params)
		if diffErr != nil {
			return nil, diffErr
		}
		return result, nil
	case "manifest.diffImported":
		params, err := decodeManifestImportedDiffParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, diffErr := s.diffImportedManifest(ctx, params.Manifest)
		if diffErr != nil {
			return nil, diffErr
		}
		return result, nil
	case "manifest.apply":
		params, err := decodeManifestApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		// Always issue the exact server-side apply as a dry run first. This
		// validates schema, admission, defaulting, and ownership conflicts
		// without persisting a change; confirm only enables the second write.
		preview, applyErr := s.cluster.ApplyManifest(ctx, params.request(true))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest validation failed")
		}
		previewDocument, documentErr := NewManifestDocument(preview, params.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		if !params.Confirm {
			return map[string]any{"validated": true, "applied": false, "manifest": previewDocument}, nil
		}
		applied, applyErr := s.cluster.ApplyManifest(ctx, params.request(false))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest apply failed")
		}
		appliedDocument, documentErr := NewManifestDocument(applied, params.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		return map[string]any{"validated": true, "applied": true, "manifest": appliedDocument}, nil
	case "manifest.applyBatch":
		params, err := decodeManifestBatchApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		return s.applyManifestBatch(ctx, params.Items, params.Confirm)
	case "manifest.applyMixed":
		params, err := decodeManifestMixedApplyParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		items, resolveErr := s.resolveMixedManifestItems(ctx, params.Documents)
		if resolveErr != nil {
			var discoveryErr *manifestDiscoveryError
			if errors.As(resolveErr, &discoveryErr) {
				return nil, kubeError(discoveryErr)
			}
			return nil, invalidParams(resolveErr)
		}
		return s.applyManifestBatch(ctx, items, params.Confirm)
	case "manifest.deleteBatch":
		params, err := decodeManifestBatchDeleteParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		return s.deleteManifestBatch(ctx, params.Items, params.Confirm)
	case "resource.events":
		var params struct {
			Namespace string `json:"namespace"`
			UID       string `json:"uid"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace = strings.TrimSpace(params.Namespace)
		params.UID = strings.TrimSpace(params.UID)
		if params.Namespace == "" && params.UID == "" {
			return nil, invalidParams(errors.New("namespace or uid is required for event lookup"))
		}
		result, eventsErr := s.cluster.Events(ctx, params.Namespace, params.UID)
		if eventsErr != nil {
			return nil, kubeErrorWithContext(eventsErr, errorContext{Verb: "list", Version: "v1", Resource: "events", Namespace: params.Namespace, Namespaced: boolPtr(params.Namespace != "")})
		}
		return result, nil
	case "metrics.list":
		params, err := decodeMetricsQuery(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, metricsErr := s.cluster.Metrics(ctx, params)
		if metricsErr != nil {
			var unavailable *MetricsUnavailableError
			if errors.As(metricsErr, &unavailable) {
				return nil, &operationError{code: "metrics_unavailable", err: metricsErr}
			}
			verb := "list"
			if params.Name != "" {
				verb = "get"
			}
			return nil, kubeErrorWithContext(metricsErr, errorContext{
				Verb: verb, Group: "metrics.k8s.io", Version: params.Version, Resource: params.Resource,
				Namespace: params.Namespace, Name: params.Name, Namespaced: boolPtr(params.Resource == "pods"),
			})
		}
		return map[string]any{
			"apiVersion": "metrics.k8s.io/" + params.Version,
			"resource":   params.Resource,
			"items":      result,
		}, nil
	case "node.drain":
		var params struct {
			NodeDrainRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Node = strings.TrimSpace(params.Node)
		if params.Node == "" {
			return nil, invalidParams(errors.New("node is required"))
		}
		if !params.IgnoreDaemonSets {
			return nil, invalidParams(errors.New("node draining requires ignoreDaemonSets: true; DaemonSet Pods cannot be evicted"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("node drain requires confirm: true")}
		}
		result, drainErr := s.cluster.DrainNode(ctx, params.NodeDrainRequest)
		if drainErr != nil {
			return nil, kubeError(drainErr)
		}
		return result, nil
	case "node.shell.resolve":
		var params struct {
			Node      string `json:"node"`
			Namespace string `json:"namespace"`
			DaemonSet string `json:"daemonSet"`
			Container string `json:"container"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Node = strings.TrimSpace(params.Node)
		params.Namespace = strings.TrimSpace(params.Namespace)
		params.DaemonSet = strings.TrimSpace(params.DaemonSet)
		params.Container = strings.TrimSpace(params.Container)
		if params.Node == "" || params.Namespace == "" || params.DaemonSet == "" || params.Container == "" {
			return nil, invalidParams(errors.New("node, namespace, daemonSet, and container are required for a configured node shell"))
		}
		result, resolveErr := s.cluster.ResolveNodeShell(ctx, params.Node, params.Namespace, params.DaemonSet, params.Container)
		if resolveErr != nil {
			return nil, kubeError(resolveErr)
		}
		return result, nil
	case "pod.debug":
		var params struct {
			PodDebugRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace, params.Pod, params.Image = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.Pod), strings.TrimSpace(params.Image)
		if params.Namespace == "" || params.Pod == "" || params.Image == "" {
			return nil, invalidParams(errors.New("namespace, pod, and image are required"))
		}
		if strings.ContainsAny(params.Image, " \t\r\n") {
			return nil, invalidParams(errors.New("image must not contain whitespace"))
		}
		if len(params.Command) == 0 {
			params.Command = []string{"/bin/sh"}
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("ephemeral debug container requires confirm: true")}
		}
		result, debugErr := s.cluster.DebugPod(ctx, params.PodDebugRequest)
		if debugErr != nil {
			return nil, kubeError(debugErr)
		}
		return result, nil
	case "cronjob.trigger":
		var params struct {
			CronJobTriggerRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace, params.CronJob = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.CronJob)
		if params.Namespace == "" || params.CronJob == "" {
			return nil, invalidParams(errors.New("namespace and cronJob are required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("CronJob trigger requires confirm: true")}
		}
		result, triggerErr := s.cluster.TriggerCronJob(ctx, params.CronJobTriggerRequest)
		if triggerErr != nil {
			return nil, kubeError(triggerErr)
		}
		return result, nil
	case "deployment.rollback":
		var params struct {
			DeploymentRollbackRequest
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		params.Namespace, params.ReplicaSet, params.ExpectedRSUID = strings.TrimSpace(params.Namespace), strings.TrimSpace(params.ReplicaSet), strings.TrimSpace(params.ExpectedRSUID)
		if params.Namespace == "" || params.ReplicaSet == "" || params.ExpectedRSUID == "" {
			return nil, invalidParams(errors.New("namespace, replicaSet, and expectedRSUID are required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("deployment rollback requires confirm: true")}
		}
		result, rollbackErr := s.cluster.RollbackDeployment(ctx, params.DeploymentRollbackRequest)
		if rollbackErr != nil {
			return nil, kubeErrorWithContext(rollbackErr, errorContext{
				Verb: "update", Group: "apps", Version: "v1", Resource: "deployments",
				Namespace: params.Namespace, Namespaced: boolPtr(true), AllowStatusResourceOverride: true,
			})
		}
		return result, nil
	case "rbac.check":
		params, err := decodeAccessCheckParams(request.Params)
		if err != nil {
			return nil, invalidParams(err)
		}
		result, reviewErr := s.cluster.CheckAccess(ctx, params.accessCheck())
		if reviewErr != nil {
			return nil, kubeErrorWithContext(reviewErr, errorContext{
				Verb: "create", Group: "authorization.k8s.io", Version: "v1", Resource: "selfsubjectaccessreviews", Namespaced: boolPtr(false),
			})
		}
		return result, nil
	case "rbac.effective":
		var params EffectiveRBACRequest
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := validateEffectiveRBACRequest(&params); err != nil {
			return nil, invalidParams(err)
		}
		result, analysisErr := s.cluster.EffectiveRBAC(ctx, params)
		if analysisErr != nil {
			return nil, kubeError(analysisErr)
		}
		return result, nil
	case "resource.patch":
		var params patchParams
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := params.validate(); err != nil {
			return nil, invalidParams(err)
		}
		result, patchErr := s.cluster.Patch(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced(), params.Patch)
		if patchErr != nil {
			return nil, kubeError(patchErr)
		}
		return result.Object, nil
	case "resource.delete":
		var params struct {
			resourceParams
			Confirm bool `json:"confirm"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := params.validateResource(); err != nil || params.Name == "" || (params.isNamespaced() && params.Namespace == "") {
			if err != nil {
				return nil, invalidParams(err)
			}
			return nil, invalidParams(errors.New("name and namespaced resource namespace are required"))
		}
		if !params.Confirm {
			return nil, &operationError{code: "confirmation_required", err: errors.New("resource deletion requires confirm: true")}
		}
		if deleteErr := s.cluster.Delete(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced()); deleteErr != nil {
			return nil, kubeError(deleteErr)
		}
		return map[string]any{"deleted": true, "name": params.Name}, nil
	case "resource.scale":
		var params scaleParams
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		if err := params.validate(); err != nil {
			return nil, invalidParams(err)
		}
		patch, _ := json.Marshal(map[string]any{"spec": map[string]int32{"replicas": params.Replicas}})
		result, patchErr := s.cluster.Patch(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced(), patch)
		if patchErr != nil {
			return nil, kubeError(patchErr)
		}
		return result.Object, nil
	case "exec.stdin":
		params, err := decodeExecInputParams(request)
		if err != nil {
			return nil, invalidParams(err)
		}
		session := s.execSession(params.StreamID)
		if session == nil {
			return nil, &operationError{code: "stream_not_found", err: fmt.Errorf("exec stream %q is not active", params.StreamID)}
		}
		if !session.stdin {
			return nil, invalidParams(errors.New("exec.stdin requires an exec stream opened with stdin: true"))
		}
		if err := session.input.Enqueue(params.Data); err != nil {
			if errors.Is(err, io.ErrClosedPipe) {
				return nil, &operationError{code: "stream_closed", err: fmt.Errorf("exec stream %q is closed", params.StreamID)}
			}
			if errors.Is(err, errExecInputBackpressure) {
				return nil, &operationError{code: "input_backpressure", err: err}
			}
			return nil, invalidParams(err)
		}
		return map[string]any{"streamID": params.StreamID, "accepted": true, "bytes": len(params.Data)}, nil
	case "exec.stdin.close":
		streamID, err := decodeExecStreamID(request)
		if err != nil {
			return nil, invalidParams(err)
		}
		session := s.execSession(streamID)
		if session == nil {
			return nil, &operationError{code: "stream_not_found", err: fmt.Errorf("exec stream %q is not active", streamID)}
		}
		if !session.stdin {
			return nil, invalidParams(errors.New("exec.stdin.close requires an exec stream opened with stdin: true"))
		}
		// Closing stdin is deliberately distinct from cancelling the stream: a
		// non-interactive command such as `tar -x -f -` must see EOF, flush its
		// archive, and report its true remote exit status.
		session.input.Close()
		return map[string]any{"streamID": streamID, "closed": true}, nil
	case "exec.resize":
		params, err := decodeExecResizeParams(request)
		if err != nil {
			return nil, invalidParams(err)
		}
		session := s.execSession(params.StreamID)
		if session == nil {
			return nil, &operationError{code: "stream_not_found", err: fmt.Errorf("exec stream %q is not active", params.StreamID)}
		}
		if session.resize == nil {
			return nil, invalidParams(errors.New("exec.resize requires a TTY exec stream"))
		}
		if err := session.resize.Resize(params.Columns, params.Rows); err != nil {
			if errors.Is(err, io.ErrClosedPipe) {
				return nil, &operationError{code: "stream_closed", err: fmt.Errorf("exec stream %q is closed", params.StreamID)}
			}
			return nil, invalidParams(err)
		}
		return map[string]any{"streamID": params.StreamID, "accepted": true, "columns": params.Columns, "rows": params.Rows}, nil
	case "stream.cancel", "resource.cancel", "resource.watch.cancel":
		streamID := request.StreamID
		if streamID == "" {
			var params struct {
				StreamID string `json:"streamID"`
			}
			if err := decodeParams(request.Params, &params); err != nil {
				return nil, invalidParams(err)
			}
			streamID = params.StreamID
		}
		if streamID == "" {
			return nil, invalidParams(errors.New("streamID is required"))
		}
		return map[string]any{"streamID": streamID, "cancelled": s.cancelStream(streamID)}, nil
	default:
		return nil, &operationError{code: "unknown_operation", err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
}

type logParams struct {
	StreamID     string `json:"streamID"`
	Namespace    string `json:"namespace"`
	Pod          string `json:"pod"`
	Container    string `json:"container"`
	Previous     bool   `json:"previous"`
	Follow       bool   `json:"follow"`
	Timestamps   bool   `json:"timestamps"`
	TailLines    int64  `json:"tailLines"`
	SinceSeconds int64  `json:"sinceSeconds"`
	LimitBytes   int64  `json:"limitBytes"`
}

type execParams struct {
	StreamID       string   `json:"streamID"`
	Namespace      string   `json:"namespace"`
	Pod            string   `json:"pod"`
	Container      string   `json:"container"`
	Command        []string `json:"command"`
	TTY            *bool    `json:"tty"`
	Stdin          *bool    `json:"stdin"`
	InitialColumns int      `json:"initialColumns"`
	InitialRows    int      `json:"initialRows"`
}

func (p *execParams) validate() error {
	p.Namespace = strings.TrimSpace(p.Namespace)
	p.Pod = strings.TrimSpace(p.Pod)
	p.Container = strings.TrimSpace(p.Container)
	if p.Namespace == "" || p.Pod == "" {
		return errors.New("namespace and pod are required")
	}
	if len(p.Command) == 0 {
		return errors.New("command must contain at least one argv element")
	}
	if len(p.Command) > 64 {
		return errors.New("command cannot contain more than 64 argv elements")
	}
	commandBytes := 0
	for index, argument := range p.Command {
		if strings.IndexByte(argument, 0) >= 0 {
			return fmt.Errorf("command argument %d contains a NUL byte", index)
		}
		commandBytes += len(argument)
	}
	if commandBytes > 64<<10 {
		return errors.New("command arguments cannot exceed 65536 bytes")
	}
	if p.InitialColumns < 0 || p.InitialColumns > 65535 || p.InitialRows < 0 || p.InitialRows > 65535 {
		return errors.New("initial terminal dimensions must be between 0 and 65535")
	}
	return nil
}

func (p execParams) tty() bool {
	return p.TTY == nil || *p.TTY
}

func (p execParams) stdin() bool {
	// Interactive TTY sessions naturally expect input. For a non-TTY command,
	// stdin is opt-in so a one-shot command cannot wait forever for EOF.
	if p.Stdin != nil {
		return *p.Stdin
	}
	return p.tty()
}

func (p execParams) request() PodExecRequest {
	return PodExecRequest{
		Namespace: p.Namespace, Pod: p.Pod, Container: p.Container,
		Command: append([]string(nil), p.Command...), TTY: p.tty(), Stdin: p.stdin(),
	}
}

func (p execParams) initialDimensions() (uint16, uint16) {
	columns, rows := p.InitialColumns, p.InitialRows
	if columns == 0 {
		columns = 80
	}
	if rows == 0 {
		rows = 24
	}
	return uint16(columns), uint16(rows)
}

// attachParams deliberately shares the terminal transport controls with exec
// but accepts no command: Kubernetes attaches to the container's primary
// process rather than starting a shell inside it.
type attachParams struct {
	StreamID       string `json:"streamID"`
	Namespace      string `json:"namespace"`
	Pod            string `json:"pod"`
	Container      string `json:"container"`
	TTY            *bool  `json:"tty"`
	Stdin          *bool  `json:"stdin"`
	InitialColumns int    `json:"initialColumns"`
	InitialRows    int    `json:"initialRows"`
}

func (p attachParams) tty() bool { return p.TTY == nil || *p.TTY }
func (p attachParams) stdin() bool {
	if p.Stdin != nil {
		return *p.Stdin
	}
	return p.tty()
}
func (p attachParams) validate() error {
	if strings.TrimSpace(p.Namespace) == "" || strings.TrimSpace(p.Pod) == "" {
		return errors.New("namespace and pod are required")
	}
	if p.InitialColumns < 0 || p.InitialColumns > 65535 || p.InitialRows < 0 || p.InitialRows > 65535 {
		return errors.New("initialColumns and initialRows must be between 0 and 65535")
	}
	return nil
}
func (p attachParams) initialDimensions() (uint16, uint16) {
	columns, rows := p.InitialColumns, p.InitialRows
	if columns == 0 {
		columns = 80
	}
	if rows == 0 {
		rows = 24
	}
	return uint16(columns), uint16(rows)
}
func (p attachParams) request() PodExecRequest {
	return PodExecRequest{Namespace: p.Namespace, Pod: p.Pod, Container: p.Container, Stdin: p.stdin(), TTY: p.tty(), Attach: true}
}

type execInputParams struct {
	StreamID   string  `json:"streamID"`
	Data       *string `json:"data"`
	DataBase64 *string `json:"dataBase64"`
}

// decodeExecStreamID accepts the same stream addressing convention as the
// rest of the streaming protocol. Keeping this independent from stdin bytes
// lets callers half-close a binary stream without fabricating a final frame.
func decodeExecStreamID(request protocol.Request) (string, error) {
	var params struct {
		StreamID string `json:"streamID"`
	}
	if err := decodeParams(request.Params, &params); err != nil {
		return "", err
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		return "", errors.New("streamID is required")
	}
	return streamID, nil
}

func decodeExecInputParams(request protocol.Request) (struct {
	StreamID string
	Data     []byte
}, error) {
	var params execInputParams
	if err := decodeParams(request.Params, &params); err != nil {
		return struct {
			StreamID string
			Data     []byte
		}{}, err
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		return struct {
			StreamID string
			Data     []byte
		}{}, errors.New("streamID is required")
	}
	if params.Data != nil && params.DataBase64 != nil {
		return struct {
			StreamID string
			Data     []byte
		}{}, errors.New("provide exactly one of data or dataBase64")
	}
	if params.Data == nil && params.DataBase64 == nil {
		return struct {
			StreamID string
			Data     []byte
		}{}, errors.New("data or dataBase64 is required")
	}
	data := []byte(nil)
	if params.Data != nil {
		data = []byte(*params.Data)
	} else {
		decoded, err := base64.StdEncoding.DecodeString(*params.DataBase64)
		if err != nil {
			return struct {
				StreamID string
				Data     []byte
			}{}, fmt.Errorf("decode dataBase64: %w", err)
		}
		data = decoded
	}
	return struct {
		StreamID string
		Data     []byte
	}{StreamID: streamID, Data: data}, nil
}

type execResizeParams struct {
	StreamID string `json:"streamID"`
	Columns  int    `json:"columns"`
	Rows     int    `json:"rows"`
}

func decodeExecResizeParams(request protocol.Request) (struct {
	StreamID string
	Columns  uint16
	Rows     uint16
}, error) {
	var params execResizeParams
	if err := decodeParams(request.Params, &params); err != nil {
		return struct {
			StreamID string
			Columns  uint16
			Rows     uint16
		}{}, err
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		return struct {
			StreamID string
			Columns  uint16
			Rows     uint16
		}{}, errors.New("streamID is required")
	}
	if params.Columns < 1 || params.Columns > 65535 || params.Rows < 1 || params.Rows > 65535 {
		return struct {
			StreamID string
			Columns  uint16
			Rows     uint16
		}{}, errors.New("columns and rows must be between 1 and 65535")
	}
	return struct {
		StreamID string
		Columns  uint16
		Rows     uint16
	}{StreamID: streamID, Columns: uint16(params.Columns), Rows: uint16(params.Rows)}, nil
}

// startExec creates a direct Kubernetes remotecommand session. The helper
// owns the pipes and terminal resize queue while the frontend communicates
// exclusively through the versioned NDJSON stream protocol.
func (s *Server) startExec(ctx context.Context, request protocol.Request) {
	var params execParams
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	if err := params.validate(); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, "invalid_params", errors.New("streamID is required"), nil)
		return
	}

	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, cancel)
	if rejected {
		return
	}
	input := newExecInput()
	var resize *resizeQueue
	if params.tty() {
		columns, rows := params.initialDimensions()
		resize = newResizeQueue(columns, rows)
	}
	session := &execSession{input: input, resize: resize, stdin: params.stdin()}
	if !s.registerExecSession(streamID, session) {
		s.unregisterStreamToken(streamID, token)
		input.Close()
		if resize != nil {
			resize.Close()
		}
		cancel()
		s.writeFailure(request.ID, "stream_exists", fmt.Errorf("exec stream %q already exists", streamID), nil)
		return
	}

	result := map[string]any{
		"streamID": streamID, "status": "started", "namespace": params.Namespace,
		"pod": params.Pod, "container": params.Container, "command": params.Command,
		"tty": params.tty(), "stdin": params.stdin(),
	}
	if !s.writeStreamResponse(request.ID, streamID, generation, result) {
		s.unregisterExecSession(streamID)
		s.unregisterStreamToken(streamID, token)
		input.Close()
		if resize != nil {
			resize.Close()
		}
		cancel()
		return
	}
	s.writeStreamEvent(streamID, generation, "exec.started", result)
	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer s.unregisterExecSession(streamID)
		defer s.unregisterStreamToken(streamID, token)
		defer cancel()
		defer input.Close()
		if resize != nil {
			defer resize.Close()
		}

		streams := PodExecStreams{
			Stdout: execEventWriter{server: s, streamID: streamID, generation: generation, event: "exec.stdout"},
			Stderr: execEventWriter{server: s, streamID: streamID, generation: generation, event: "exec.stderr"},
		}
		if params.stdin() {
			streams.Stdin = input
		}
		if resize != nil {
			streams.TerminalSizeQueue = resize
		}
		execErr := s.cluster.PodExec(streamContext, params.request(), streams)
		reason := "completed"
		closeResult := map[string]any{"reason": reason, "exitCode": 0}
		if streamContext.Err() != nil {
			reason = "cancelled"
			closeResult = map[string]any{"reason": reason}
		} else if execErr != nil {
			reason = "error"
			exitCode, isExit := remoteExitCode(execErr)
			closeResult = map[string]any{"reason": reason, "message": protocol.SanitizeErrorMessage(execErr.Error())}
			if isExit {
				closeResult["exitCode"] = exitCode
			}
			s.writeStreamEvent(streamID, generation, "exec.error", closeResult)
		}
		closeResult["reason"] = reason
		s.unregisterExecSession(streamID)
		s.closeStreamWithEvent(streamID, token, generation, "exec.closed", closeResult)
	}()
}

// startAttach mirrors exec's byte-stream lifecycle while marking the direct
// client-go request as an attach. Keeping the stream event names identical
// lets the native VT terminal safely reuse its ordered stdin/resize transport.
func (s *Server) startAttach(ctx context.Context, request protocol.Request) {
	var params attachParams
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	if err := params.validate(); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, "invalid_params", errors.New("streamID is required"), nil)
		return
	}
	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, cancel)
	if rejected {
		return
	}
	input := newExecInput()
	var resize *resizeQueue
	if params.tty() {
		columns, rows := params.initialDimensions()
		resize = newResizeQueue(columns, rows)
	}
	session := &execSession{input: input, resize: resize, stdin: params.stdin()}
	if !s.registerExecSession(streamID, session) {
		s.unregisterStreamToken(streamID, token)
		input.Close()
		if resize != nil {
			resize.Close()
		}
		cancel()
		s.writeFailure(request.ID, "stream_exists", fmt.Errorf("exec stream %q already exists", streamID), nil)
		return
	}
	result := map[string]any{"streamID": streamID, "status": "started", "namespace": params.Namespace, "pod": params.Pod, "container": params.Container, "attach": true, "tty": params.tty(), "stdin": params.stdin()}
	if !s.writeStreamResponse(request.ID, streamID, generation, result) {
		s.unregisterExecSession(streamID)
		s.unregisterStreamToken(streamID, token)
		input.Close()
		if resize != nil {
			resize.Close()
		}
		cancel()
		return
	}
	s.writeStreamEvent(streamID, generation, "exec.started", result)
	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer s.unregisterExecSession(streamID)
		defer s.unregisterStreamToken(streamID, token)
		defer cancel()
		defer input.Close()
		if resize != nil {
			defer resize.Close()
		}
		streams := PodExecStreams{Stdout: execEventWriter{server: s, streamID: streamID, generation: generation, event: "exec.stdout"}, Stderr: execEventWriter{server: s, streamID: streamID, generation: generation, event: "exec.stderr"}}
		if params.stdin() {
			streams.Stdin = input
		}
		if resize != nil {
			streams.TerminalSizeQueue = resize
		}
		err := s.cluster.PodExec(streamContext, params.request(), streams)
		closeResult := map[string]any{"reason": "completed", "exitCode": 0}
		if streamContext.Err() != nil {
			closeResult = map[string]any{"reason": "cancelled"}
		} else if err != nil {
			closeResult = map[string]any{"reason": "error", "message": protocol.SanitizeErrorMessage(err.Error())}
			if exitCode, isExit := remoteExitCode(err); isExit {
				closeResult["exitCode"] = exitCode
			}
			s.writeStreamEvent(streamID, generation, "exec.error", closeResult)
		}
		s.unregisterExecSession(streamID)
		s.closeStreamWithEvent(streamID, token, generation, "exec.closed", closeResult)
	}()
}

func remoteExitCode(err error) (int, bool) {
	var exitError kubeexec.ExitError
	if errors.As(err, &exitError) && exitError.Exited() {
		return exitError.ExitStatus(), true
	}
	return 0, false
}

type portForwardParams struct {
	StreamID     string `json:"streamID"`
	Namespace    string `json:"namespace"`
	Pod          string `json:"pod"`
	LocalPort    int    `json:"localPort"`
	RemotePort   int    `json:"remotePort"`
	LocalAddress string `json:"localAddress"`
}

func (p *portForwardParams) validate() error {
	if strings.TrimSpace(p.Namespace) == "" || strings.TrimSpace(p.Pod) == "" {
		return errors.New("namespace and pod are required")
	}
	if p.RemotePort < 1 || p.RemotePort > 65535 {
		return errors.New("remotePort must be between 1 and 65535")
	}
	if p.LocalPort < 0 || p.LocalPort > 65535 {
		return errors.New("localPort must be between 0 and 65535")
	}
	p.LocalAddress = strings.TrimSpace(p.LocalAddress)
	if p.LocalAddress == "" || strings.EqualFold(p.LocalAddress, "localhost") {
		p.LocalAddress = "127.0.0.1"
	}
	ip := net.ParseIP(p.LocalAddress)
	if ip == nil || !ip.IsLoopback() {
		return errors.New("localAddress must be a loopback IP address")
	}
	return nil
}

func (p portForwardParams) request() PortForwardRequest {
	return PortForwardRequest{
		Namespace: p.Namespace, Pod: p.Pod, LocalPort: p.LocalPort,
		RemotePort: p.RemotePort, LocalAddress: p.LocalAddress,
	}
}

// startPortForward waits to acknowledge the request until client-go confirms
// both the API-server tunnel and local listener. This lets the GUI safely open
// the returned endpoint immediately, including when localPort was zero.
func (s *Server) startPortForward(ctx context.Context, request protocol.Request) {
	var params portForwardParams
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	if err := params.validate(); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, "invalid_params", errors.New("streamID is required"), nil)
		return
	}

	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, cancel)
	if rejected {
		return
	}
	defer s.unregisterStreamToken(streamID, token)
	defer cancel()

	ready := make(chan PortForwardBinding, 1)
	done := make(chan error, 1)
	go func() {
		done <- s.cluster.PortForward(streamContext, params.request(), func(binding PortForwardBinding) {
			// The client must only signal one binding. Keep the callback
			// non-blocking so a failing forward cannot strand a client-go goroutine.
			select {
			case ready <- binding:
			default:
			}
		})
	}()

	var forwardErr error
	responseWritten := false
	select {
	case binding := <-ready:
		if streamContext.Err() != nil {
			forwardErr = <-done
			break
		}
		result := map[string]any{
			"streamID": streamID, "status": "ready", "namespace": binding.Namespace,
			"pod": binding.Pod, "localAddress": binding.LocalAddress,
			"localPort": binding.LocalPort, "remotePort": binding.RemotePort,
		}
		if !s.writeStreamResponse(request.ID, streamID, generation, result) {
			forwardErr = <-done
			break
		}
		responseWritten = true
		s.writeStreamEvent(streamID, generation, "portforward.ready", result)
		forwardErr = <-done
	case forwardErr = <-done:
		if streamContext.Err() == nil {
			if forwardErr == nil {
				forwardErr = errors.New("port forward ended before it was ready")
			}
			s.writeFailure(request.ID, "kubernetes_error", forwardErr, classifyKubeError(forwardErr, errorContext{
				Verb: "create", Version: "v1", Resource: "pods", Subresource: "portforward",
				Namespace: params.Namespace, Name: params.Pod, Namespaced: boolPtr(true),
			}))
			return
		}
	}
	if streamContext.Err() != nil && !responseWritten {
		// A cancellation before readiness must still resolve the request rather
		// than leaving the native caller suspended forever.
		s.writeStreamResponse(request.ID, streamID, generation, map[string]any{"streamID": streamID, "status": "cancelled"})
	}

	reason := "completed"
	if streamContext.Err() != nil {
		reason = "cancelled"
	} else if forwardErr != nil {
		reason = "error"
		s.writeStreamEvent(streamID, generation, "portforward.error", map[string]any{"message": protocol.SanitizeErrorMessage(forwardErr.Error())})
	}
	s.closeStreamWithEvent(streamID, token, generation, "portforward.closed", map[string]any{"reason": reason})
}

const (
	defaultLogTailLines  int64 = 500
	maxLogTailLines      int64 = 10_000
	maxLogSinceSeconds   int64 = 31 * 24 * 60 * 60
	defaultLogLimitBytes int64 = 8 << 20
	maxLogLimitBytes     int64 = 16 << 20
)

func (p *logParams) validate() error {
	p.Namespace = strings.TrimSpace(p.Namespace)
	p.Pod = strings.TrimSpace(p.Pod)
	p.Container = strings.TrimSpace(p.Container)
	if p.Namespace == "" || p.Pod == "" {
		return errors.New("namespace and pod are required")
	}
	if p.TailLines == 0 {
		p.TailLines = defaultLogTailLines
	}
	if p.TailLines < 1 || p.TailLines > maxLogTailLines {
		return fmt.Errorf("tailLines must be between 1 and %d", maxLogTailLines)
	}
	if p.SinceSeconds < 0 || p.SinceSeconds > maxLogSinceSeconds {
		return fmt.Errorf("sinceSeconds must be between 0 and %d", maxLogSinceSeconds)
	}
	if p.LimitBytes == 0 {
		p.LimitBytes = defaultLogLimitBytes
	}
	if p.LimitBytes < 1 || p.LimitBytes > maxLogLimitBytes {
		return fmt.Errorf("limitBytes must be between 1 and %d", maxLogLimitBytes)
	}
	return nil
}

func (p logParams) request() PodLogRequest {
	return PodLogRequest{
		Namespace: p.Namespace, Pod: p.Pod, Container: p.Container,
		Previous: p.Previous, Follow: p.Follow, Timestamps: p.Timestamps,
		TailLines: p.TailLines, SinceSeconds: p.SinceSeconds, LimitBytes: p.LimitBytes,
	}
}

// startLogs keeps log backpressure outside Swift and couples the stream to a
// cancellable protocol ID. The frontend can always discard old lines locally.
func (s *Server) startLogs(ctx context.Context, request protocol.Request) {
	var params logParams
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	if err := params.validate(); err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, "invalid_params", errors.New("streamID is required"), nil)
		return
	}
	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, cancel)
	if rejected {
		return
	}
	stream, err := s.cluster.PodLogs(streamContext, params.request())
	if err != nil {
		s.unregisterStreamToken(streamID, token)
		cancel()
		s.writeFailure(request.ID, "kubernetes_error", err, classifyKubeError(err, errorContext{
			Verb: "get", Version: "v1", Resource: "pods", Subresource: "log",
			Namespace: params.Namespace, Name: params.Pod, Namespaced: boolPtr(true),
		}))
		return
	}
	if !s.writeStreamResponse(request.ID, streamID, generation, map[string]any{"streamID": streamID, "status": "started"}) {
		s.unregisterStreamToken(streamID, token)
		cancel()
		_ = stream.Close()
		return
	}
	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer s.unregisterStreamToken(streamID, token)
		defer cancel()
		var closeOnce sync.Once
		closeStream := func() { closeOnce.Do(func() { _ = stream.Close() }) }
		// Closing the log body immediately on context cancellation unblocks
		// scanner.Scan() even for stalled HTTP streams or test pipes.
		stopClose := context.AfterFunc(streamContext, closeStream)
		defer func() {
			stopClose()
			closeStream()
		}()

		scanner := bufio.NewScanner(stream)
		scanner.Buffer(make([]byte, 64*1024), maxRequestBytes)
		for scanner.Scan() {
			if streamContext.Err() != nil {
				break
			}
			s.writeStreamEvent(streamID, generation, "logs.data", map[string]any{"line": scanner.Text()})
		}
		reason := "completed"
		if streamContext.Err() != nil {
			reason = "cancelled"
		}
		if err := scanner.Err(); err != nil && streamContext.Err() == nil {
			s.writeStreamEvent(streamID, generation, "logs.error", map[string]any{"message": protocol.SanitizeErrorMessage(err.Error())})
			reason = "error"
		}
		stopClose()
		closeStream()
		s.closeStreamWithEvent(streamID, token, generation, "logs.closed", map[string]any{"reason": reason})
	}()
}

func (s *Server) startWatch(ctx context.Context, request protocol.Request) {
	params, err := decodeResourceParams(request.Params, false)
	if err != nil {
		s.writeFailure(request.ID, "invalid_params", err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, "invalid_params", errors.New("streamID is required"), nil)
		return
	}

	watchContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, cancel)
	if rejected {
		return
	}

	watcher, watchErr := s.cluster.Watch(watchContext, params.gvr(), params.Namespace, params.isNamespaced(), params.Selector, params.FieldSelector, params.ResourceVersion)
	if watchErr != nil {
		s.unregisterStreamToken(streamID, token)
		cancel()
		namespaced := params.isNamespaced()
		s.writeFailure(request.ID, "kubernetes_error", watchErr, classifyKubeError(watchErr, errorContext{
			Verb: "watch", Group: params.Group, Version: params.Version, Resource: params.Resource,
			Namespace: params.Namespace, Namespaced: &namespaced,
		}))
		return
	}

	if !s.writeStreamResponse(request.ID, streamID, generation, map[string]any{"streamID": streamID, "status": "started"}) {
		s.unregisterStreamToken(streamID, token)
		cancel()
		watcher.Stop()
		return
	}
	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer s.unregisterStreamToken(streamID, token)
		defer cancel()
		defer watcher.Stop()
		s.writeStreamEvent(streamID, generation, "resource.watch.started", map[string]any{"gvr": params.gvrString(), "namespace": params.Namespace, "resourceVersion": params.ResourceVersion})

		for event := range watcher.ResultChan() {
			if object, ok := event.Object.(*unstructured.Unstructured); ok {
				name := watchEventName(event.Type)
				if name != "" {
					if params.Compact {
						s.writeStreamEvent(streamID, generation, name, summarizeProjected(object, params.Columns))
					} else {
						s.writeStreamEvent(streamID, generation, name, summarize(object))
					}
					continue
				}
				if event.Type == watch.Bookmark {
					s.writeStreamEvent(streamID, generation, "resource.watch.bookmark", map[string]any{"resourceVersion": object.GetResourceVersion()})
					continue
				}
			}
			s.writeStreamEvent(streamID, generation, "resource.watch.event", map[string]any{"type": string(event.Type), "resource": event.Object})
		}

		reason := "completed"
		if watchContext.Err() != nil {
			reason = "cancelled"
		}
		s.closeStreamWithEvent(streamID, token, generation, "resource.watch.closed", map[string]any{"reason": reason})
	}()
}

func (s *Server) unregisterStream(id string) {
	s.streamMu.Lock()
	delete(s.streams, id)
	s.streamMu.Unlock()
}

func (s *Server) registerExecSession(id string, session *execSession) bool {
	s.execMu.Lock()
	defer s.execMu.Unlock()
	if _, exists := s.execs[id]; exists {
		return false
	}
	s.execs[id] = session
	return true
}

func (s *Server) unregisterExecSession(id string) {
	s.execMu.Lock()
	delete(s.execs, id)
	s.execMu.Unlock()
}

func (s *Server) execSession(id string) *execSession {
	s.execMu.Lock()
	defer s.execMu.Unlock()
	return s.execs[id]
}

func (s *Server) cancelStream(id string) bool {
	s.streamMu.Lock()
	entry, exists := s.streams[id]
	s.streamMu.Unlock()
	if exists {
		entry.cancel()
	}
	return exists
}

func (s *Server) cancelAllStreams() {
	s.streamMu.Lock()
	cancels := make([]context.CancelFunc, 0, len(s.streams))
	for _, entry := range s.streams {
		cancels = append(cancels, entry.cancel)
	}
	clear(s.streams)
	s.streamMu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
}

func (s *Server) write(envelope protocol.Envelope) {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	_ = json.NewEncoder(s.out).Encode(envelope)
}

func (s *Server) writeFailure(id, code string, err error, details any) {
	s.write(protocol.Envelope{Version: protocol.Version, ID: id, Type: "response", Error: &protocol.Error{Code: code, Message: err.Error(), Details: details}})
}

func decodeParams(raw json.RawMessage, destination any) error {
	if len(raw) == 0 || string(raw) == "null" {
		return errors.New("params are required")
	}
	if err := json.Unmarshal(raw, destination); err != nil {
		return fmt.Errorf("decode params: %w", err)
	}
	return nil
}

type resourceParams struct {
	Group           string   `json:"group"`
	Version         string   `json:"version"`
	Resource        string   `json:"resource"`
	GVR             string   `json:"gvr"`
	Namespace       string   `json:"namespace"`
	Namespaced      *bool    `json:"namespaced"`
	Selector        string   `json:"selector"`
	FieldSelector   string   `json:"fieldSelector"`
	Name            string   `json:"name"`
	StreamID        string   `json:"streamID"`
	ResourceVersion string   `json:"resourceVersion"`
	Limit           int64    `json:"limit"`
	Continue        string   `json:"continue"`
	Columns         []string `json:"columns"`
	Compact         bool     `json:"compact"`
}

const defaultResourcePageLimit int64 = 250
const maxResourcePageLimit int64 = 500

func decodeResourceListPageParams(raw json.RawMessage) (resourceParams, error) {
	params, err := decodeResourceParams(raw, false)
	if err != nil {
		return params, err
	}
	if params.Limit == 0 {
		params.Limit = defaultResourcePageLimit
	}
	if params.Limit < 1 || params.Limit > maxResourcePageLimit {
		return params, fmt.Errorf("limit must be between 1 and %d", maxResourcePageLimit)
	}
	if len(params.Continue) > 4096 {
		return params, errors.New("continue token is too long")
	}
	if len(params.Columns) > 32 {
		return params, errors.New("at most 32 projected columns are supported")
	}
	for _, column := range params.Columns {
		if err := validateProjectionPath(column); err != nil {
			return params, err
		}
	}
	return params, nil
}

func (p resourceParams) listQuery() ResourceListQuery {
	return ResourceListQuery{Selector: p.Selector, FieldSelector: p.FieldSelector, Limit: p.Limit, Continue: p.Continue, Columns: p.Columns}
}

func decodeResourceParams(raw json.RawMessage, nameRequired bool) (resourceParams, error) {
	var params resourceParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validateResource(); err != nil {
		return params, err
	}
	if nameRequired && params.Name == "" {
		return params, errors.New("name is required")
	}
	if nameRequired && params.isNamespaced() && params.Namespace == "" {
		return params, errors.New("namespace is required for a namespaced resource")
	}
	return params, nil
}

func (p *resourceParams) validateResource() error {
	if p.GVR != "" {
		parts := splitGVR(p.GVR)
		if len(parts) == 2 {
			p.Version, p.Resource = parts[0], parts[1]
		}
		if len(parts) == 3 {
			p.Group, p.Version, p.Resource = parts[0], parts[1], parts[2]
		}
	}
	if p.Version == "" {
		p.Version = "v1"
	}
	if p.Resource == "" {
		return errors.New("resource is required (or provide gvr)")
	}
	return nil
}

func (p resourceParams) isNamespaced() bool { return p.Namespaced == nil || *p.Namespaced }
func (p resourceParams) gvr() schema.GroupVersionResource {
	return schema.GroupVersionResource{Group: p.Group, Version: p.Version, Resource: p.Resource}
}
func (p resourceParams) gvrString() string {
	if p.Group == "" {
		return p.Version + "/" + p.Resource
	}
	return p.Group + "/" + p.Version + "/" + p.Resource
}

func splitGVR(value string) []string {
	var parts []string
	for _, part := range strings.Split(value, "/") {
		if part != "" {
			parts = append(parts, part)
		}
	}
	return parts
}

type patchParams struct {
	resourceParams
	Patch json.RawMessage `json:"patch"`
}

func (p *patchParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	if p.Name == "" {
		return errors.New("name is required")
	}
	if p.isNamespaced() && p.Namespace == "" {
		return errors.New("namespace is required for a namespaced resource")
	}
	if !json.Valid(p.Patch) || len(p.Patch) == 0 {
		return errors.New("patch must be a JSON object")
	}
	var object map[string]any
	if err := json.Unmarshal(p.Patch, &object); err != nil || object == nil {
		return errors.New("patch must be a JSON object")
	}
	return nil
}

type manifestApplyParams struct {
	resourceParams
	ExpectedUID string `json:"expectedUID"`
	Kind        string `json:"kind"`
	Manifest    string `json:"manifest"`
	Confirm     bool   `json:"confirm"`
	Create      bool   `json:"create"`
}

const maxManifestBatchDocuments = 100

// manifestBatchApplyParams handles a multi-document import for one discovered
// GVR. It intentionally does not accept expectedUID values: this is an import
// workflow, whereas editing a selected existing object remains on manifest.apply
// and retains its immutable UID guard. Every document must therefore target the
// selected GVR and is validated independently before any confirmed write.
type manifestBatchApplyParams struct {
	resourceParams
	Kind     string `json:"kind"`
	Manifest string `json:"manifest"`
	Confirm  bool   `json:"confirm"`
	Items    []manifestApplyParams
}

// manifestMixedApplyParams is the directory/import form of a manifest batch.
// Unlike manifest.applyBatch it deliberately accepts no caller-supplied GVR or
// scope. Each document is resolved against the active cluster's discovery
// result, which keeps an import from guessing a plural resource name or
// applying a manifest to a different served API than it declares.
type manifestMixedApplyParams struct {
	Manifest  string   `json:"manifest"`
	Confirm   bool     `json:"confirm"`
	Documents []string `json:"-"`
}

// manifestBatchDeleteParams accepts identities only from a prior manifest
// import result. It never derives a target from arbitrary YAML, and every
// target remains pinned to the UID returned by Kubernetes after apply.
type manifestBatchDeleteParams struct {
	Items   []ManifestIdentity `json:"items"`
	Confirm bool               `json:"confirm"`
}

// manifestImportedDiffParams is intentionally source-only. The helper resolves
// the GVR from live discovery and fetches the live UID itself, so a workspace
// can compare a selected YAML file without trusting a local plural or UID.
type manifestImportedDiffParams struct {
	Manifest string `json:"manifest"`
}

// manifestDiscoveryError keeps a live-cluster failure distinct from an invalid
// import. The native client can then distinguish a transient RBAC/API outage
// from YAML a user needs to correct.
type manifestDiscoveryError struct{ err error }

func (e *manifestDiscoveryError) Error() string {
	return "discover manifest resource types: " + e.err.Error()
}
func (e *manifestDiscoveryError) Unwrap() error { return e.err }

func decodeManifestMixedApplyParams(raw json.RawMessage) (manifestMixedApplyParams, error) {
	var params manifestMixedApplyParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	params.Manifest = strings.TrimSpace(params.Manifest)
	if params.Manifest == "" {
		return params, errors.New("manifest is required")
	}
	documents, err := parseManifestYAMLDocuments(params.Manifest)
	if err != nil {
		return params, err
	}
	if len(documents) > maxManifestBatchDocuments {
		return params, fmt.Errorf("manifest batch contains %d documents; maximum is %d", len(documents), maxManifestBatchDocuments)
	}
	params.Documents = documents
	return params, nil
}

func decodeManifestBatchDeleteParams(raw json.RawMessage) (manifestBatchDeleteParams, error) {
	var params manifestBatchDeleteParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if len(params.Items) == 0 {
		return params, errors.New("at least one manifest identity is required")
	}
	if len(params.Items) > maxManifestBatchDocuments {
		return params, fmt.Errorf("manifest batch contains %d documents; maximum is %d", len(params.Items), maxManifestBatchDocuments)
	}
	seen := make(map[string]struct{}, len(params.Items))
	for index, identity := range params.Items {
		identity.Group, identity.Version, identity.Resource = strings.TrimSpace(identity.Group), strings.TrimSpace(identity.Version), strings.TrimSpace(identity.Resource)
		identity.Namespace, identity.Name, identity.UID, identity.Kind = strings.TrimSpace(identity.Namespace), strings.TrimSpace(identity.Name), strings.TrimSpace(identity.UID), strings.TrimSpace(identity.Kind)
		if identity.Version == "" || identity.Resource == "" || identity.Name == "" || identity.UID == "" || identity.Kind == "" {
			return params, fmt.Errorf("manifest document %d has an incomplete identity", index+1)
		}
		if identity.Namespaced && identity.Namespace == "" {
			return params, fmt.Errorf("manifest document %d requires a namespace", index+1)
		}
		if !identity.Namespaced && identity.Namespace != "" {
			return params, fmt.Errorf("manifest document %d is cluster-scoped but includes a namespace", index+1)
		}
		key := identity.Group + "/" + identity.Version + "/" + identity.Resource + "|" + identity.Namespace + "|" + identity.Name
		if _, duplicate := seen[key]; duplicate {
			return params, fmt.Errorf("manifest document %d duplicates target %s", index+1, key)
		}
		seen[key] = struct{}{}
		params.Items[index] = identity
	}
	return params, nil
}

func decodeManifestImportedDiffParams(raw json.RawMessage) (manifestImportedDiffParams, error) {
	var params manifestImportedDiffParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	params.Manifest = strings.TrimSpace(params.Manifest)
	if params.Manifest == "" {
		return params, errors.New("manifest is required")
	}
	documents, err := parseManifestYAMLDocuments(params.Manifest)
	if err != nil {
		return params, err
	}
	if len(documents) != 1 {
		return params, errors.New("manifest diff from workspace requires exactly one YAML document")
	}
	params.Manifest = documents[0]
	return params, nil
}

func decodeManifestBatchApplyParams(raw json.RawMessage) (manifestBatchApplyParams, error) {
	var params manifestBatchApplyParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validate(); err != nil {
		return params, err
	}
	return params, nil
}

func (p *manifestBatchApplyParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	p.Kind = strings.TrimSpace(p.Kind)
	p.Manifest = strings.TrimSpace(p.Manifest)
	if p.Kind == "" {
		return errors.New("kind is required")
	}
	if p.Manifest == "" {
		return errors.New("manifest is required")
	}
	documents, err := parseManifestYAMLDocuments(p.Manifest)
	if err != nil {
		return err
	}
	if len(documents) > maxManifestBatchDocuments {
		return fmt.Errorf("manifest batch contains %d documents; maximum is %d", len(documents), maxManifestBatchDocuments)
	}
	seen := make(map[string]struct{}, len(documents))
	p.Items = make([]manifestApplyParams, 0, len(documents))
	for index, document := range documents {
		item := manifestApplyParams{
			resourceParams: p.resourceParams,
			Kind:           p.Kind,
			Manifest:       document,
			Create:         true,
		}
		if err := item.validate(); err != nil {
			return fmt.Errorf("manifest document %d: %w", index+1, err)
		}
		key := item.gvrString() + "|" + item.Namespace + "|" + item.Name
		if _, duplicate := seen[key]; duplicate {
			return fmt.Errorf("manifest document %d duplicates target %s", index+1, key)
		}
		seen[key] = struct{}{}
		p.Items = append(p.Items, item)
	}
	return nil
}

// resolveMixedManifestItems turns a strict-parsed YAML stream into immutable
// create requests. Discovery, rather than string pluralisation, is the source
// of truth for group/version/resource and scope. It happens before the shared
// batch executor starts any dry run or write.
func (s *Server) resolveMixedManifestItems(ctx context.Context, documents []string) ([]manifestApplyParams, error) {
	discovery, err := s.cluster.Discovery(ctx)
	if err != nil {
		return nil, &manifestDiscoveryError{err: err}
	}
	types := make(map[string]ResourceType, len(discovery))
	for _, resourceType := range discovery {
		key := resourceTypeAPIVersion(resourceType) + "|" + resourceType.Kind
		if existing, found := types[key]; found && (existing.Group != resourceType.Group || existing.Version != resourceType.Version || existing.Resource != resourceType.Resource || existing.Namespaced != resourceType.Namespaced) {
			return nil, fmt.Errorf("discovery returned ambiguous resource type %s", key)
		}
		types[key] = resourceType
	}

	seen := make(map[string]struct{}, len(documents))
	items := make([]manifestApplyParams, 0, len(documents))
	for index, document := range documents {
		object, parseErr := parseManifestYAML(document)
		if parseErr != nil {
			// Documents were parsed in the request decoder, but retaining this
			// check makes this resolver safe if it is reused by another caller.
			return nil, fmt.Errorf("manifest document %d: %w", index+1, parseErr)
		}
		resourceType, found := types[object.GetAPIVersion()+"|"+object.GetKind()]
		if !found {
			return nil, fmt.Errorf("manifest document %d declares %s %s, which is not served by the active cluster", index+1, object.GetAPIVersion(), object.GetKind())
		}
		namespaced := resourceType.Namespaced
		item := manifestApplyParams{
			resourceParams: resourceParams{Group: resourceType.Group, Version: resourceType.Version, Resource: resourceType.Resource, Namespaced: &namespaced},
			Kind:           resourceType.Kind,
			Manifest:       document,
			Create:         true,
		}
		if err := item.validate(); err != nil {
			return nil, fmt.Errorf("manifest document %d: %w", index+1, err)
		}
		key := item.gvrString() + "|" + item.Namespace + "|" + item.Name
		if _, duplicate := seen[key]; duplicate {
			return nil, fmt.Errorf("manifest document %d duplicates target %s", index+1, key)
		}
		seen[key] = struct{}{}
		items = append(items, item)
	}
	return items, nil
}

func resourceTypeAPIVersion(resourceType ResourceType) string {
	if resourceType.Group == "" {
		return resourceType.Version
	}
	return resourceType.Group + "/" + resourceType.Version
}

// applyManifestBatch preserves the import safety invariant for both same-GVR
// and mixed-GVR sources: every request receives a non-forced SSA dry run
// before any confirmed request can mutate the cluster. Kubernetes has no
// transaction spanning arbitrary objects, so callers must still report a
// later confirmed failure as a possible partial apply.
func (s *Server) applyManifestBatch(ctx context.Context, items []manifestApplyParams, confirm bool) (any, *operationError) {
	previewDocuments := make([]ManifestDocument, 0, len(items))
	for _, item := range items {
		preview, applyErr := s.cluster.ApplyManifest(ctx, item.request(true))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest batch validation failed")
		}
		document, documentErr := NewManifestDocument(preview, item.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		previewDocuments = append(previewDocuments, document)
	}
	if !confirm {
		return map[string]any{"validated": true, "applied": false, "items": previewDocuments}, nil
	}
	// Server-side apply creates or updates, so record which targets did not
	// exist before the write. Only those may be offered for removal: deleting a
	// pre-existing object that the import merely updated would destroy data the
	// import never created.
	created := make([]bool, len(items))
	for index, item := range items {
		_, manifestErr := s.cluster.Manifest(ctx, item.gvr(), item.Namespace, item.Name, item.isNamespaced())
		switch {
		case manifestErr == nil:
		case apierrors.IsNotFound(manifestErr):
			created[index] = true
		default:
			return nil, kubeError(manifestErr)
		}
	}
	appliedDocuments := make([]ManifestImportItem, 0, len(items))
	for index, item := range items {
		applied, applyErr := s.cluster.ApplyManifest(ctx, item.request(false))
		if applyErr != nil {
			return nil, manifestOperationError(applyErr, "manifest batch apply failed")
		}
		document, documentErr := NewManifestDocument(applied, item.identity())
		if documentErr != nil {
			return nil, kubeError(documentErr)
		}
		appliedDocuments = append(appliedDocuments, ManifestImportItem{ManifestDocument: document, Created: created[index]})
	}
	return map[string]any{"validated": true, "applied": true, "items": appliedDocuments}, nil
}

// deleteManifestBatch completes all authorization, existence, kind, and UID
// checks before it sends the first delete. Kubernetes has no cross-resource
// transaction, so confirmation deletes in order and reports a failure as a
// possible partial outcome. DeleteManifest still supplies a UID precondition
// to protect against a replacement between this preflight and the delete.
func (s *Server) deleteManifestBatch(ctx context.Context, items []ManifestIdentity, confirm bool) (any, *operationError) {
	for _, identity := range items {
		access, accessErr := s.cluster.CheckAccess(ctx, AccessCheck{
			Verb: "delete", Group: identity.Group, Version: identity.Version, Resource: identity.Resource,
			Namespace: identity.Namespace, Name: identity.Name,
		})
		if accessErr != nil {
			return nil, kubeError(accessErr)
		}
		if !access.Allowed {
			reason := strings.TrimSpace(access.Reason)
			if reason == "" {
				reason = "Kubernetes did not authorize delete"
			}
			return nil, &operationError{code: "forbidden", err: fmt.Errorf("delete %s %s: %s", identity.Kind, identity.Name, reason)}
		}
		live, manifestErr := s.cluster.Manifest(ctx, schema.GroupVersionResource{Group: identity.Group, Version: identity.Version, Resource: identity.Resource}, identity.Namespace, identity.Name, identity.Namespaced)
		if manifestErr != nil {
			return nil, kubeError(manifestErr)
		}
		if live.Identity.UID == "" || live.Identity.UID != identity.UID || live.Identity.Kind != identity.Kind || live.Identity.Group != identity.Group || live.Identity.Version != identity.Version || live.Identity.Resource != identity.Resource || live.Identity.Namespaced != identity.Namespaced || live.Identity.Namespace != identity.Namespace || live.Identity.Name != identity.Name {
			return nil, manifestOperationError(ErrManifestIdentityMismatch, "manifest identity changed before deletion")
		}
	}
	if !confirm {
		return ManifestBatchDeleteResult{Validated: true, Deleted: false, Items: items}, nil
	}
	for _, identity := range items {
		if deleteErr := s.cluster.DeleteManifest(ctx, identity); deleteErr != nil {
			return nil, manifestOperationError(deleteErr, "manifest batch deletion failed; earlier documents may already be deleted")
		}
	}
	return ManifestBatchDeleteResult{Validated: true, Deleted: true, Items: items}, nil
}

// diffImportedManifest turns one selected local YAML document into the same
// UID-pinned SSA comparison used by the editor. It resolves the document from
// active discovery and obtains the expected UID solely from a fresh API read;
// the workspace cannot choose either value itself.
func (s *Server) diffImportedManifest(ctx context.Context, source string) (ManifestDiffResult, *operationError) {
	documents, parseErr := parseManifestYAMLDocuments(source)
	if parseErr != nil {
		return ManifestDiffResult{}, invalidParams(parseErr)
	}
	items, resolveErr := s.resolveMixedManifestItems(ctx, documents)
	if resolveErr != nil {
		var discoveryErr *manifestDiscoveryError
		if errors.As(resolveErr, &discoveryErr) {
			return ManifestDiffResult{}, kubeError(discoveryErr)
		}
		return ManifestDiffResult{}, invalidParams(resolveErr)
	}
	if len(items) != 1 {
		return ManifestDiffResult{}, invalidParams(errors.New("manifest diff from workspace requires exactly one YAML document"))
	}
	params := items[0]
	live, manifestErr := s.cluster.Manifest(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
	if manifestErr != nil {
		return ManifestDiffResult{}, kubeError(manifestErr)
	}
	if live.Identity.UID == "" {
		return ManifestDiffResult{}, manifestOperationError(ErrManifestIdentityMismatch, "live manifest has no UID")
	}
	params.Create = false
	params.ExpectedUID = live.Identity.UID
	return s.diffManifest(ctx, params)
}

// diffManifest intentionally uses the same non-forced SSA dry-run as Apply.
// That makes a comparison reflect admission/defaulting and ownership rules
// without persisting anything.  A separate live read pins the comparison to
// the UID the editor opened, so a name that was deleted and recreated cannot
// be presented as a safe update target.
func (s *Server) diffManifest(ctx context.Context, params manifestApplyParams) (ManifestDiffResult, *operationError) {
	live, manifestErr := s.cluster.Manifest(ctx, params.gvr(), params.Namespace, params.Name, params.isNamespaced())
	if manifestErr != nil {
		return ManifestDiffResult{}, kubeError(manifestErr)
	}
	if live.Identity.UID == "" || live.Identity.UID != params.ExpectedUID {
		return ManifestDiffResult{}, manifestOperationError(ErrManifestIdentityMismatch, "manifest identity changed before comparison")
	}
	previewObject, applyErr := s.cluster.ApplyManifest(ctx, params.request(true))
	if applyErr != nil {
		return ManifestDiffResult{}, manifestOperationError(applyErr, "manifest diff preview failed")
	}
	preview, documentErr := NewManifestDocument(previewObject, params.identity())
	if documentErr != nil {
		return ManifestDiffResult{}, kubeError(documentErr)
	}
	changes, truncated := manifestDocumentChanges(live.YAML, preview.YAML)
	return ManifestDiffResult{
		Identity: live.Identity,
		Live:     live, Preview: preview,
		Diff:    unifiedManifestDiff(live.YAML, preview.YAML),
		Changes: changes, Changed: len(changes) > 0, Truncated: truncated,
	}, nil
}

const maxManifestDiffChanges = 1_000

// manifestDocumentChanges creates a deterministic, semantic summary rather
// than treating YAML formatting as a configuration change.  Arrays are
// intentionally replaced as a unit: Kubernetes list merge semantics vary by
// schema, and claiming a per-index merge would be misleading for CRDs.
func manifestDocumentChanges(liveYAML, previewYAML string) ([]ManifestDiffChange, bool) {
	live, liveErr := parseManifestYAML(liveYAML)
	preview, previewErr := parseManifestYAML(previewYAML)
	if liveErr != nil || previewErr != nil {
		return []ManifestDiffChange{{Path: "$", Operation: "replace", Live: liveYAML, Preview: previewYAML}}, false
	}
	changes := make([]ManifestDiffChange, 0)
	truncated := false
	var visit func(string, any, bool, any, bool)
	appendChange := func(change ManifestDiffChange) {
		if len(changes) >= maxManifestDiffChanges {
			truncated = true
			return
		}
		changes = append(changes, change)
	}
	visit = func(path string, before any, beforeOK bool, after any, afterOK bool) {
		if truncated {
			return
		}
		if !beforeOK {
			appendChange(ManifestDiffChange{Path: path, Operation: "add", Preview: manifestDiffValue(after)})
			return
		}
		if !afterOK {
			appendChange(ManifestDiffChange{Path: path, Operation: "remove", Live: manifestDiffValue(before)})
			return
		}
		beforeMap, beforeIsMap := before.(map[string]any)
		afterMap, afterIsMap := after.(map[string]any)
		if beforeIsMap && afterIsMap {
			keys := make(map[string]struct{}, len(beforeMap)+len(afterMap))
			for key := range beforeMap {
				keys[key] = struct{}{}
			}
			for key := range afterMap {
				keys[key] = struct{}{}
			}
			ordered := make([]string, 0, len(keys))
			for key := range keys {
				ordered = append(ordered, key)
			}
			sort.Strings(ordered)
			for _, key := range ordered {
				child := path + "." + key
				visit(child, beforeMap[key], mapContains(beforeMap, key), afterMap[key], mapContains(afterMap, key))
			}
			return
		}
		if !reflect.DeepEqual(before, after) {
			appendChange(ManifestDiffChange{Path: path, Operation: "replace", Live: manifestDiffValue(before), Preview: manifestDiffValue(after)})
		}
	}
	visit("$", live.Object, true, preview.Object, true)
	return changes, truncated
}

func mapContains(values map[string]any, key string) bool { _, ok := values[key]; return ok }

func manifestDiffValue(value any) string {
	encoded, err := json.Marshal(value)
	if err != nil {
		return fmt.Sprint(value)
	}
	return string(encoded)
}

// unifiedManifestDiff is bounded and dependency-free.  It reports a complete
// single hunk (rather than trying to infer misleading line numbers) and keeps
// equal lines as context, which makes it useful for copy/paste and support
// traces. Very large manifests retain the structured diff instead of risking
// quadratic UI/server work.
func unifiedManifestDiff(liveYAML, previewYAML string) string {
	if liveYAML == previewYAML {
		return ""
	}
	before := manifestLines(liveYAML)
	after := manifestLines(previewYAML)
	if len(before)*len(after) > 4_000_000 {
		return "--- Live\n+++ Server-side apply preview\n@@ manifest differs; see structured changes @@\n"
	}
	result := []string{"--- Live", "+++ Server-side apply preview", fmt.Sprintf("@@ -1,%d +1,%d @@", len(before), len(after))}
	for _, line := range lcsUnifiedLines(before, after) {
		result = append(result, line)
	}
	return strings.Join(result, "\n") + "\n"
}

func manifestLines(value string) []string {
	trimmed := strings.TrimSuffix(value, "\n")
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "\n")
}

func lcsUnifiedLines(before, after []string) []string {
	dp := make([][]int, len(before)+1)
	for index := range dp {
		dp[index] = make([]int, len(after)+1)
	}
	for left := len(before) - 1; left >= 0; left-- {
		for right := len(after) - 1; right >= 0; right-- {
			if before[left] == after[right] {
				dp[left][right] = dp[left+1][right+1] + 1
			} else if dp[left+1][right] >= dp[left][right+1] {
				dp[left][right] = dp[left+1][right]
			} else {
				dp[left][right] = dp[left][right+1]
			}
		}
	}
	result := make([]string, 0, len(before)+len(after))
	for left, right := 0, 0; left < len(before) || right < len(after); {
		switch {
		case left < len(before) && right < len(after) && before[left] == after[right]:
			result = append(result, " "+before[left])
			left++
			right++
		case right < len(after) && (left == len(before) || dp[left][right+1] > dp[left+1][right]):
			result = append(result, "+"+after[right])
			right++
		default:
			result = append(result, "-"+before[left])
			left++
		}
	}
	return result
}

func decodeManifestApplyParams(raw json.RawMessage) (manifestApplyParams, error) {
	var params manifestApplyParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validate(); err != nil {
		return params, err
	}
	return params, nil
}

func (p manifestApplyParams) identity() ManifestIdentity {
	return ManifestIdentity{
		Group: p.Group, Version: p.Version, Resource: p.Resource, Namespaced: p.isNamespaced(),
		Namespace: p.Namespace, Name: p.Name, UID: p.ExpectedUID, Kind: p.Kind,
	}
}

func (p manifestApplyParams) request(dryRun bool) ManifestApplyRequest {
	return ManifestApplyRequest{Identity: p.identity(), Object: p.object(), DryRun: dryRun, Create: p.Create}
}

func (p *manifestApplyParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	p.ExpectedUID = strings.TrimSpace(p.ExpectedUID)
	p.Kind = strings.TrimSpace(p.Kind)
	p.Manifest = strings.TrimSpace(p.Manifest)
	if p.Manifest == "" {
		return errors.New("manifest is required")
	}
	object, err := parseManifestYAML(p.Manifest)
	if err != nil {
		return err
	}
	if p.Create {
		if p.ExpectedUID != "" {
			return errors.New("create manifest must not include expectedUID")
		}
		p.Name = object.GetName()
		if p.isNamespaced() {
			p.Namespace = object.GetNamespace()
		}
	} else if p.Name == "" || p.ExpectedUID == "" {
		return errors.New("name and expectedUID are required when updating an existing manifest")
	}
	if p.Kind == "" {
		return errors.New("kind is required")
	}
	if p.isNamespaced() && p.Namespace == "" {
		return errors.New("namespace is required for a namespaced resource")
	}
	if object.GetAPIVersion() != p.gvr().GroupVersion().String() || object.GetKind() != p.Kind {
		return fmt.Errorf("manifest apiVersion and kind must remain %s and %s", p.gvr().GroupVersion().String(), p.Kind)
	}
	if object.GetName() != p.Name {
		return fmt.Errorf("manifest metadata.name must remain %q", p.Name)
	}
	if p.isNamespaced() && object.GetNamespace() != p.Namespace {
		return fmt.Errorf("manifest metadata.namespace must remain %q", p.Namespace)
	}
	if !p.isNamespaced() && object.GetNamespace() != "" {
		return errors.New("manifest metadata.namespace must be empty for a cluster-scoped resource")
	}
	if uid := string(object.GetUID()); uid != "" && uid != p.ExpectedUID {
		return errors.New("manifest metadata.uid does not match expectedUID")
	}
	for _, field := range []string{"resourceVersion", "managedFields", "creationTimestamp", "generation", "selfLink", "deletionTimestamp", "deletionGracePeriodSeconds"} {
		if _, found, _ := unstructured.NestedFieldNoCopy(object.Object, "metadata", field); found {
			return fmt.Errorf("manifest metadata.%s is server-managed and must be omitted", field)
		}
	}
	if _, found, _ := unstructured.NestedFieldNoCopy(object.Object, "status"); found {
		return errors.New("manifest status is server-managed and must be omitted")
	}
	return nil
}

func (p manifestApplyParams) object() *unstructured.Unstructured {
	object, _ := parseManifestYAML(p.Manifest)
	return object
}

func parseManifestYAML(source string) (*unstructured.Unstructured, error) {
	var object map[string]any
	if err := yaml.UnmarshalStrict([]byte(source), &object); err != nil {
		return nil, fmt.Errorf("invalid manifest YAML: %w", err)
	}
	if object == nil {
		return nil, errors.New("manifest must be a YAML object")
	}
	result := &unstructured.Unstructured{Object: object}
	if result.GetAPIVersion() == "" || result.GetKind() == "" {
		return nil, errors.New("manifest apiVersion and kind are required")
	}
	if result.GetName() == "" {
		return nil, errors.New("manifest metadata.name is required")
	}
	return result, nil
}

// parseManifestYAMLDocuments uses Kubernetes' document framing rather than
// splitting on "---" ourselves, so a YAML scalar containing that text cannot
// accidentally become a second object. Each document is then parsed with the
// same strict decoder as the single-manifest editor path.
func parseManifestYAMLDocuments(source string) ([]string, error) {
	reader := utilyaml.NewYAMLReader(bufio.NewReader(strings.NewReader(source)))
	documents := make([]string, 0, 1)
	for {
		document, err := reader.Read()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("read manifest documents: %w", err)
		}
		trimmed := strings.TrimSpace(string(document))
		if trimmed == "" || strings.HasPrefix(trimmed, "#") && !strings.Contains(trimmed, "\n") {
			continue
		}
		if _, err := parseManifestYAML(trimmed); err != nil {
			return nil, err
		}
		documents = append(documents, trimmed+"\n")
	}
	if len(documents) == 0 {
		return nil, errors.New("manifest must contain at least one YAML object")
	}
	return documents, nil
}

func NewManifestDocument(object *unstructured.Unstructured, identity ManifestIdentity) (ManifestDocument, error) {
	if object == nil {
		return ManifestDocument{}, errors.New("Kubernetes returned an empty manifest")
	}
	editable := canonicalEditableObject(object)
	encoded, err := yaml.Marshal(editable.Object)
	if err != nil {
		return ManifestDocument{}, fmt.Errorf("marshal canonical manifest YAML: %w", err)
	}
	identity.Kind = object.GetKind()
	if identity.UID == "" {
		identity.UID = string(object.GetUID())
	}
	return ManifestDocument{Identity: identity, YAML: string(encoded)}, nil
}

// canonicalEditableObject strips fields owned by the API server. They are not
// useful in an editor and would make a read → edit → apply cycle noisy or
// invalid, especially for dynamic custom resources.
func canonicalEditableObject(object *unstructured.Unstructured) *unstructured.Unstructured {
	editable := object.DeepCopy()
	unstructured.RemoveNestedField(editable.Object, "status")
	for _, field := range []string{"uid", "resourceVersion", "managedFields", "creationTimestamp", "generation", "selfLink", "deletionTimestamp", "deletionGracePeriodSeconds"} {
		unstructured.RemoveNestedField(editable.Object, "metadata", field)
	}
	return editable
}

func manifestOperationError(err error, fallback string) *operationError {
	if apierrors.IsForbidden(err) {
		return &operationError{code: "forbidden", err: fmt.Errorf("%s: %w", fallback, err), details: classifyKubeError(err)}
	}
	if apierrors.IsUnauthorized(err) {
		return &operationError{code: "kubernetes_error", err: fmt.Errorf("%s: %w", fallback, err), details: classifyKubeError(err)}
	}
	if apierrors.IsConflict(err) {
		return &operationError{code: "manifest_conflict", err: fmt.Errorf("%s: %w", fallback, err), details: classifyKubeError(err)}
	}
	if errors.Is(err, ErrManifestIdentityMismatch) {
		return &operationError{code: "identity_mismatch", err: err}
	}
	return &operationError{code: "manifest_validation_failed", err: fmt.Errorf("%s: %w", fallback, err), details: classifyKubeError(err)}
}

type scaleParams struct {
	resourceParams
	Replicas int32 `json:"replicas"`
}

type metricsParams struct {
	Version   string `json:"version"`
	Resource  string `json:"resource"`
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
}

func decodeMetricsQuery(raw json.RawMessage) (MetricsQuery, error) {
	var params metricsParams
	if err := decodeParams(raw, &params); err != nil {
		return MetricsQuery{}, err
	}
	params.Version = strings.TrimSpace(params.Version)
	if params.Version == "" {
		params.Version = "v1beta1"
	}
	if params.Version != "v1beta1" {
		return MetricsQuery{}, fmt.Errorf("unsupported metrics version %q (supported: v1beta1)", params.Version)
	}
	params.Resource = strings.TrimSpace(strings.ToLower(params.Resource))
	switch params.Resource {
	case "pods":
		// Namespace is optional: empty intentionally means all namespaces.
	case "nodes":
		if strings.TrimSpace(params.Namespace) != "" {
			return MetricsQuery{}, errors.New("namespace is not valid for node metrics")
		}
	default:
		return MetricsQuery{}, errors.New("resource must be pods or nodes")
	}
	return MetricsQuery{
		Version: params.Version, Resource: params.Resource,
		Namespace: strings.TrimSpace(params.Namespace), Name: strings.TrimSpace(params.Name),
	}, nil
}

type accessCheckParams struct {
	resourceParams
	Verb        string `json:"verb"`
	Subresource string `json:"subresource"`
}

func decodeAccessCheckParams(raw json.RawMessage) (accessCheckParams, error) {
	var params accessCheckParams
	if err := decodeParams(raw, &params); err != nil {
		return params, err
	}
	if err := params.validateResource(); err != nil {
		return params, err
	}
	params.Verb = strings.TrimSpace(params.Verb)
	if params.Verb == "" {
		return params, errors.New("verb is required")
	}
	return params, nil
}

func (p accessCheckParams) accessCheck() AccessCheck {
	return AccessCheck{
		Verb:        p.Verb,
		Group:       p.Group,
		Version:     p.Version,
		Resource:    p.Resource,
		Subresource: p.Subresource,
		Namespace:   p.Namespace,
		Name:        p.Name,
	}
}

func validateEffectiveRBACRequest(request *EffectiveRBACRequest) error {
	if request == nil {
		return errors.New("RBAC subject is required")
	}
	request.SubjectKind = strings.TrimSpace(request.SubjectKind)
	request.SubjectName = strings.TrimSpace(request.SubjectName)
	request.SubjectNamespace = strings.TrimSpace(request.SubjectNamespace)
	request.BindingNamespace = strings.TrimSpace(request.BindingNamespace)
	if request.SubjectName == "" {
		return errors.New("subjectName is required")
	}
	switch request.SubjectKind {
	case "User", "Group":
		if request.SubjectNamespace != "" {
			return errors.New("subjectNamespace is valid only for ServiceAccount")
		}
	case "ServiceAccount":
		if request.SubjectNamespace == "" {
			return errors.New("subjectNamespace is required for ServiceAccount")
		}
		if request.BindingNamespace != "" && request.BindingNamespace != request.SubjectNamespace {
			return errors.New("bindingNamespace must match the ServiceAccount namespace")
		}
	default:
		return errors.New("subjectKind must be User, Group, or ServiceAccount")
	}
	return nil
}

func (p *scaleParams) validate() error {
	if err := p.validateResource(); err != nil {
		return err
	}
	if p.Name == "" {
		return errors.New("name is required")
	}
	if p.isNamespaced() && p.Namespace == "" {
		return errors.New("namespace is required for a namespaced resource")
	}
	if p.Replicas < 0 {
		return errors.New("replicas cannot be negative")
	}
	return nil
}

func summarize(item *unstructured.Unstructured) ResourceSummary {
	status := summaryStatus(item)
	created := item.GetCreationTimestamp().Time
	age := "—"
	if !created.IsZero() {
		age = humanDuration(created)
	}
	return ResourceSummary{
		APIVersion: item.GetAPIVersion(), Kind: item.GetKind(), Namespace: item.GetNamespace(), Name: item.GetName(),
		UID: string(item.GetUID()), ResourceVersion: item.GetResourceVersion(), CreatedAt: created, Age: age, Status: status,
		Labels: item.GetLabels(), Raw: item.Object,
	}
}

func summarizeProjected(item *unstructured.Unstructured, paths []string) ResourceSummary {
	summary := summarize(item)
	summary.Raw = nil
	if len(paths) == 0 {
		return summary
	}
	summary.Columns = make(map[string]string, len(paths))
	for _, path := range paths {
		if value := projectedValue(item.Object, path); value != "" {
			summary.Columns[path] = value
		}
	}
	return summary
}

func validateProjectionPath(path string) error {
	path = strings.TrimSpace(path)
	if path == "" || len(path) > 256 {
		return errors.New("column path must be between 1 and 256 characters")
	}
	components := strings.Split(path, ".")
	if len(components) > 12 {
		return errors.New("column path is too deep")
	}
	for _, component := range components {
		if component == "" || len(component) > 128 {
			return errors.New("column path contains an invalid component")
		}
	}
	return nil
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

func summaryStatus(item *unstructured.Unstructured) string {
	if status, _, _ := unstructured.NestedString(item.Object, "status", "phase"); status != "" {
		return status
	}
	if status, _, _ := unstructured.NestedString(item.Object, "status", "state"); status != "" {
		return status
	}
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
	if status := schemaFreeConditionStatus(item); status != "" {
		return status
	}
	return "Unknown"
}

// schemaFreeConditionStatus uses Kubernetes' conventional Condition shape
// without assuming a CRD schema. It intentionally reads only scalar type and
// status fields, keeping a dynamic-resource browser useful even when the API
// server does not publish OpenAPI schemas for that resource.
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

func watchEventName(eventType watch.EventType) string {
	switch eventType {
	case watch.Added:
		return "resource.added"
	case watch.Modified:
		return "resource.modified"
	case watch.Deleted:
		return "resource.deleted"
	default:
		return ""
	}
}

func rolloutHistoryResource(resource string) bool {
	switch resource {
	case "deployments", "statefulsets", "daemonsets", "replicasets":
		return true
	default:
		return false
	}
}

func humanDuration(created time.Time) string {
	duration := time.Since(created)
	if duration < 0 {
		return "0s"
	}
	if duration < time.Minute {
		return fmt.Sprintf("%ds", int(duration.Seconds()))
	}
	if duration < time.Hour {
		return fmt.Sprintf("%dm", int(duration.Minutes()))
	}
	if duration < 24*time.Hour {
		return fmt.Sprintf("%dh", int(duration.Hours()))
	}
	if duration < 30*24*time.Hour {
		return fmt.Sprintf("%dd", int(duration.Hours()/24))
	}
	if duration < 365*24*time.Hour {
		return fmt.Sprintf("%dmo", int(duration.Hours()/(24*30)))
	}
	return fmt.Sprintf("%dy", int(duration.Hours()/(24*365)))
}
