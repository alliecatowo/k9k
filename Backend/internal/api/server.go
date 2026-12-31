package api

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/watch"
)

const (
	maxRequestBytes   = 16 << 20
	maxConcurrentRPCs = 64
)

// ClusterClient is the narrow Kubernetes surface used by the IPC server. It is
// intentionally an interface so the protocol can be exercised without a live
// cluster.
type ClusterClient interface {
	ActiveContextName() string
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
	DiscoveryWithWarnings(context.Context) (DiscoveryResult, error)
	List(context.Context, schema.GroupVersionResource, string, bool, string, string) ([]ResourceSummary, error)
	ListPage(context.Context, schema.GroupVersionResource, string, bool, ResourceListQuery) (ResourceListPage, error)
	RolloutHistory(context.Context, RolloutHistoryRequest) (RolloutHistory, error)
	Get(context.Context, schema.GroupVersionResource, string, string, bool) (*unstructured.Unstructured, error)
	Watch(context.Context, schema.GroupVersionResource, string, bool, string, string, string) (watch.Interface, error)
	WatchEvents(context.Context, string, string, string) (watch.Interface, error)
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
	ResolveServiceForward(context.Context, string, string, int) (ServiceForwardTarget, error)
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
	runCancelMu     sync.Mutex
	runCancel       context.CancelFunc
	streamMu        sync.Mutex
	streams         map[string]streamEntry
	nextStreamToken uint64

	// Context selection is a stream barrier. A stream captures the current
	// generation at registration; once a switch starts, old generations cannot
	// emit events while the next Kubernetes clients are being installed.
	contextMu              sync.RWMutex
	contextSelectMu        sync.Mutex
	contextGeneration      uint64
	contextSwitching       bool
	contextSwitchesPending int

	// FIFO ordering for context.select and kubeconfig.reload without blocking
	// cancellation or ordinary requests on the reader goroutine.
	barrierOrderMu   sync.Mutex
	barrierOrderCond *sync.Cond
	barrierNext      uint64
	barrierServing   uint64

	execMu     sync.Mutex
	execs      map[string]*execSession
	policyMu   sync.RWMutex
	readOnly   bool
	rpcSem     chan struct{}
	shutdownMu sync.Mutex
	closed     bool
	work       sync.WaitGroup
}

func NewServer(cluster ClusterClient, input io.Reader, output io.Writer) *Server {
	s := &Server{
		cluster: cluster,
		in:      input,
		out:     output,
		streams: make(map[string]streamEntry),
		execs:   make(map[string]*execSession),
		rpcSem:  make(chan struct{}, maxConcurrentRPCs),
	}
	s.barrierOrderCond = sync.NewCond(&s.barrierOrderMu)
	return s
}

func (s *Server) tryAddWork() bool {
	s.shutdownMu.Lock()
	defer s.shutdownMu.Unlock()
	if s.closed {
		return false
	}
	s.work.Add(1)
	return true
}

func (s *Server) beginShutdown() {
	s.shutdownMu.Lock()
	s.closed = true
	s.shutdownMu.Unlock()
}

func (s *Server) nextBarrierTicket() uint64 {
	s.barrierOrderMu.Lock()
	ticket := s.barrierNext
	s.barrierNext++
	s.barrierOrderMu.Unlock()
	return ticket
}

func (s *Server) waitBarrierTurn(ticket uint64) {
	s.barrierOrderMu.Lock()
	for s.barrierServing != ticket {
		s.barrierOrderCond.Wait()
	}
	s.barrierOrderMu.Unlock()
}

type barrierHeldKey struct{}

func (s *Server) shouldHoldBarrier(request protocol.Request) bool {
	switch request.Operation {
	case protocol.OpContextSelect:
		var params struct {
			Name string `json:"name"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return false
		}
		name := strings.TrimSpace(params.Name)
		if name == "" {
			return false
		}
		if existing, err := s.cluster.Contexts(); err == nil && len(existing) > 0 {
			for _, ctxInfo := range existing {
				if ctxInfo.Name == name {
					return true
				}
			}
			return false
		}
		return true
	case protocol.OpKubeconfigReload:
		if len(request.Params) != 0 && string(request.Params) != "null" {
			var params KubeconfigReloadRequest
			if err := json.Unmarshal(request.Params, &params); err != nil {
				return false
			}
			if strings.TrimSpace(params.Path) != "" && params.UseDefault {
				return false
			}
		}
		return true
	default:
		return false
	}
}

func (s *Server) beginContextBarrier() {
	s.contextMu.Lock()
	s.contextSwitching = true
	s.contextSwitchesPending++
	s.contextGeneration++
	s.cancelAllStreams()
	s.contextMu.Unlock()
}

func (s *Server) endContextBarrier() {
	s.contextMu.Lock()
	s.contextSwitchesPending--
	if s.contextSwitchesPending == 0 {
		s.contextSwitching = false
	}
	s.contextMu.Unlock()
}

func (s *Server) finishBarrierTurn() {
	s.barrierOrderMu.Lock()
	s.barrierServing++
	s.barrierOrderCond.Broadcast()
	s.barrierOrderMu.Unlock()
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

	runCtx, runCancel := context.WithCancel(ctx)
	s.runCancelMu.Lock()
	s.runCancel = runCancel
	s.runCancelMu.Unlock()
	defer func() {
		s.runCancelMu.Lock()
		s.runCancel = nil
		s.runCancelMu.Unlock()
		runCancel()
	}()

	readErr := make(chan error, 1)
	go func() { readErr <- s.readRequests(runCtx) }()

	select {
	case err := <-readErr:
		s.beginShutdown()
		s.cancelAllStreams()
		s.work.Wait()
		return err
	case <-runCtx.Done():
		s.beginShutdown()
		s.cancelAllStreams()
		s.work.Wait()
		return nil
	}
}

func (s *Server) readRequests(ctx context.Context) error {
	scanner := bufio.NewScanner(s.in)
	scanner.Buffer(make([]byte, 64*1024), maxRequestBytes)
	for scanner.Scan() {
		if ctx.Err() != nil {
			return nil
		}
		var request protocol.Request
		if err := json.Unmarshal(scanner.Bytes(), &request); err != nil {
			s.writeFailure("", protocol.ErrCodeParseError, err, nil)
			continue
		}
		if request.Version != protocol.Version {
			s.writeFailure(request.ID, protocol.ErrCodeUnsupportedVersion, fmt.Errorf("unsupported protocol version %d", request.Version), map[string]any{"supported": protocol.Version})
			continue
		}
		if request.ID == "" {
			s.writeFailure("", protocol.ErrCodeInvalidRequest, errors.New("request id is required"), nil)
			continue
		}
		if request.Operation == "" {
			s.writeFailure(request.ID, protocol.ErrCodeInvalidRequest, errors.New("operation is required"), nil)
			continue
		}

		// Policy toggles and terminal input/resize frames must retain exact
		// NDJSON arrival order relative to subsequent requests. All of them are
		// bounded/non-blocking, so handling them on the reader goroutine never
		// stalls cancellation or ordinary API requests.
		switch request.Operation {
		case protocol.OpPolicyReadOnly, protocol.OpExecStdin, protocol.OpExecStdinClose, protocol.OpExecResize:
			s.dispatch(ctx, request)
			continue
		}

		isBarrierOp := s.shouldHoldBarrier(request)
		var ticket uint64
		if isBarrierOp {
			ticket = s.nextBarrierTicket()
		}

		// Stream cancellation bypasses the RPC semaphore so an operator can
		// always tear down stalled streams even at max concurrency.
		if request.Operation == protocol.OpStreamCancel {
			if !s.tryAddWork() {
				return nil
			}
			go func(request protocol.Request) {
				defer s.work.Done()
				s.dispatch(ctx, request)
			}(request)
			continue
		}

		if !s.tryAddWork() {
			return nil
		}
		if isBarrierOp {
			s.beginContextBarrier()
		}
		go func(request protocol.Request, isBarrier bool, orderTicket uint64) {
			defer s.work.Done()
			reqCtx := ctx
			if isBarrier {
				reqCtx = context.WithValue(ctx, barrierHeldKey{}, true)
				defer s.endContextBarrier()
				s.waitBarrierTurn(orderTicket)
				defer s.finishBarrierTurn()
			}
			select {
			case s.rpcSem <- struct{}{}:
				defer func() { <-s.rpcSem }()
			case <-ctx.Done():
				return
			}
			s.dispatch(reqCtx, request)
		}(request, isBarrierOp, ticket)
	}
	if err := scanner.Err(); err != nil {
		s.writeFailure("", protocol.ErrCodeParseError, err, nil)
		return err
	}
	return nil
}

func (s *Server) dispatch(ctx context.Context, request protocol.Request) {
	if s.isReadOnly() && protectedReadOnlyOperation(request.Operation) {
		s.writeFailure(request.ID, protocol.ErrCodeReadOnly, errors.New("K9k is in read-only mode; disable it explicitly before performing this operation"), nil)
		return
	}
	switch request.Operation {
	case protocol.OpResourceWatch:
		s.startWatch(ctx, request)
		return
	case protocol.OpEventsWatch:
		s.startEventsWatch(ctx, request)
		return
	case protocol.OpLogsOpen:
		s.startLogs(ctx, request)
		return
	case protocol.OpPortForwardOpen:
		s.startPortForward(ctx, request)
		return
	case protocol.OpExecOpen:
		s.startExec(ctx, request)
		return
	case protocol.OpAttachOpen:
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

func (s *Server) isReadOnly() bool {
	s.policyMu.RLock()
	defer s.policyMu.RUnlock()
	return s.readOnly
}

func (s *Server) setReadOnly(value bool) {
	s.policyMu.Lock()
	s.readOnly = value
	s.policyMu.Unlock()
	if value {
		s.cancelStreamsByKind("exec", "attach", "portforward")
	}
}

// registerContextStream reserves a stream only while the selected Kubernetes
// context is stable. A request that races a context switch gets a structured
// failure instead of attaching to clients that are about to be replaced.
func (s *Server) registerContextStream(requestID, streamID, kind string, cancel context.CancelFunc) (uint64, uint64, bool) {
	s.contextMu.RLock()
	defer s.contextMu.RUnlock()
	if s.contextSwitching {
		cancel()
		s.writeFailure(requestID, protocol.ErrCodeContextSwitching, errors.New("Kubernetes context is changing; retry the stream after the switch completes"), nil)
		return 0, 0, true
	}
	token, rejected := s.registerStreamFailureWithToken(requestID, streamID, kind, cancel)
	if rejected {
		return 0, 0, true
	}
	return token, s.contextGeneration, false
}

// selectContext validates the target name (when a context list is known) before
// tearing down streams, then serializes the complete stream-barrier and
// client-replacement interval so no stream can attach to transient clients.
func (s *Server) selectContext(name string) error {
	return s.selectContextWithContext(context.Background(), name)
}

func (s *Server) selectContextWithContext(ctx context.Context, name string) error {
	if existing, err := s.cluster.Contexts(); err == nil && len(existing) > 0 {
		found := false
		for _, ctxInfo := range existing {
			if ctxInfo.Name == name {
				found = true
				break
			}
		}
		if !found {
			return fmt.Errorf("%w: context %q was not found", ErrContextInvalid, name)
		}
	}

	if held, _ := ctx.Value(barrierHeldKey{}).(bool); !held {
		s.beginContextBarrier()
		defer s.endContextBarrier()
	}

	s.contextSelectMu.Lock()
	err := s.cluster.SelectContext(name)
	s.contextSelectMu.Unlock()
	return err
}

// reloadKubeconfig shares the same stream barrier as selectContext so no
// active watch, log, exec, attach, or port-forward stream can outlive a
// kubeconfig reload or explicit file switch.
func (s *Server) reloadKubeconfig(request KubeconfigReloadRequest) (KubeconfigStatus, error) {
	return s.reloadKubeconfigWithContext(context.Background(), request)
}

func (s *Server) reloadKubeconfigWithContext(ctx context.Context, request KubeconfigReloadRequest) (KubeconfigStatus, error) {
	if held, _ := ctx.Value(barrierHeldKey{}).(bool); !held {
		s.beginContextBarrier()
		defer s.endContextBarrier()
	}

	s.contextSelectMu.Lock()
	status, err := s.cluster.ReloadKubeconfig(request)
	s.contextSelectMu.Unlock()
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
		s.writeFailure(requestID, protocol.ErrCodeContextSwitched, fmt.Errorf("stream %q was cancelled because the Kubernetes context changed", streamID), nil)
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
// mutations, interactive pod transports, and sensitive upgrade planning.
// Read-only in-memory context selection and kubeconfig reloads remain allowed.
func protectedReadOnlyOperation(operation string) bool {
	switch operation {
	case protocol.OpContextUpdate, protocol.OpContextRename, protocol.OpContextCopy, protocol.OpContextDelete,
		protocol.OpConfigWrite,
		protocol.OpResourcePatch, protocol.OpResourceDelete, protocol.OpResourceScale,
		protocol.OpManifestApply, protocol.OpManifestApplyBatch, protocol.OpManifestApplyMixed, protocol.OpManifestDeleteBatch,
		protocol.OpNodeDrain, protocol.OpPodDebug, protocol.OpCronJobTrigger, protocol.OpDeploymentRollback,
		protocol.OpExecOpen, protocol.OpAttachOpen, protocol.OpExecStdin, protocol.OpExecStdinClose, protocol.OpExecResize,
		protocol.OpPortForwardOpen,
		protocol.OpHelmRollback, protocol.OpHelmUninstall, protocol.OpHelmUpgradePlan, protocol.OpHelmUpgrade:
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
	return &operationError{code: protocol.ErrCodeInvalidParams, err: err}
}

func kubeError(err error) *operationError {
	return &operationError{code: protocol.ErrCodeKubernetesError, err: sanitizedError{err: err}, details: classifyKubeError(err)}
}

func (s *Server) handle(ctx context.Context, request protocol.Request) (any, *operationError) {
	switch request.Operation {
	case "health", protocol.OpHealthPing, "ping":
		return map[string]any{"status": "ok", "protocolVersion": protocol.Version}, nil
	case protocol.OpPolicyReadOnly:
		var params struct {
			Enabled bool `json:"enabled"`
		}
		if err := decodeParams(request.Params, &params); err != nil {
			return nil, invalidParams(err)
		}
		s.setReadOnly(params.Enabled)
		return map[string]any{"enabled": params.Enabled}, nil
	case protocol.OpConfigSummary, protocol.OpConfigDocument, protocol.OpConfigWrite,
		protocol.OpKubeconfigStatus, protocol.OpKubeconfigReload,
		protocol.OpContextList, protocol.OpContextInspect, protocol.OpContextSelect,
		protocol.OpContextUpdate, protocol.OpContextRename, protocol.OpContextCopy, protocol.OpContextDelete:
		return s.handleContextAndConfig(ctx, request)
	case protocol.OpNamespaceList, protocol.OpDiscoveryList,
		protocol.OpResourceList, protocol.OpResourceListPage, protocol.OpResourceGet,
		protocol.OpResourcePatch, protocol.OpResourceDelete, protocol.OpResourceScale,
		protocol.OpResourceEvents, protocol.OpMetricsList, protocol.OpRelationshipsGet,
		protocol.OpRBACCheck, protocol.OpRBACEffective, protocol.OpPortForwardResolveSvc:
		return s.handleResourceOps(ctx, request)
	case protocol.OpRolloutHistory, protocol.OpNodeDrain, protocol.OpNodeShellResolve,
		protocol.OpPodDebug, protocol.OpCronJobTrigger, protocol.OpDeploymentRollback:
		return s.handleWorkloadOps(ctx, request)
	case protocol.OpHelmHistory, protocol.OpHelmInspect, protocol.OpHelmRepositoryInspect,
		protocol.OpHelmRollback, protocol.OpHelmUninstall, protocol.OpHelmUpgradePlan, protocol.OpHelmUpgrade:
		return s.handleHelmOps(ctx, request)
	case protocol.OpManifestGet, protocol.OpManifestDiff, protocol.OpManifestDiffImported,
		protocol.OpManifestApply, protocol.OpManifestApplyBatch, protocol.OpManifestApplyMixed, protocol.OpManifestDeleteBatch:
		return s.handleManifestOps(ctx, request)
	case protocol.OpExecStdin:
		return s.handleExecStdin(request)
	case protocol.OpExecStdinClose:
		return s.handleExecStdinClose(request)
	case protocol.OpExecResize:
		return s.handleExecResize(request)
	case protocol.OpStreamCancel:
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
		return nil, &operationError{code: protocol.ErrCodeUnknownOperation, err: fmt.Errorf("unknown operation %q", request.Operation)}
	}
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
	encoded, err := json.Marshal(envelope)
	if err != nil {
		fallback := protocol.FailureWithDetails(envelope.ID, protocol.ErrCodeMarshalError, fmt.Errorf("marshal protocol envelope: %w", err), nil)
		encoded, err = json.Marshal(fallback)
		if err != nil {
			return
		}
	}
	encoded = append(encoded, '\n')
	s.writeMu.Lock()
	_, writeErr := s.out.Write(encoded)
	s.writeMu.Unlock()
	if writeErr != nil {
		s.runCancelMu.Lock()
		cancel := s.runCancel
		s.runCancelMu.Unlock()
		if cancel != nil {
			cancel()
		}
	}
}

func (s *Server) writeFailure(id, code string, err error, details any) {
	s.write(protocol.FailureWithDetails(id, code, err, details))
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
