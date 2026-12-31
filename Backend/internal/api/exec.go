package api

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	"k8s.io/client-go/tools/remotecommand"
	kubeexec "k8s.io/client-go/util/exec"
)

const (
	maxExecInputChunkBytes  = 64 << 10
	maxExecInputQueueChunks = 32
	maxExecOutputChunkBytes = 64 << 10
)

var errExecInputBackpressure = errors.New("exec input queue is full; wait for the terminal to drain")

// execInput is a bounded, cancellable Reader for interactive terminal bytes.
// Closing stdin (CloseInput) delivers EOF ONLY after draining all queued
// chunks so non-interactive commands like `tar -x -f -` never truncate trailing
// bytes. Aborting (Abort) tears down immediately on stream cancellation.
type execInput struct {
	mu      sync.Mutex
	chunks  chan []byte
	eofCh   chan struct{}
	abortCh chan struct{}
	closed  bool
	aborted bool
	pending []byte
}

func newExecInput() *execInput {
	return &execInput{
		chunks:  make(chan []byte, maxExecInputQueueChunks),
		eofCh:   make(chan struct{}),
		abortCh: make(chan struct{}),
	}
}

func (in *execInput) Read(destination []byte) (int, error) {
	for len(in.pending) == 0 {
		// Check abort first so cancellation always exits promptly.
		select {
		case <-in.abortCh:
			return 0, io.EOF
		default:
		}
		// Always drain buffered chunks before honoring EOF.
		select {
		case chunk := <-in.chunks:
			in.pending = chunk
			continue
		default:
		}
		select {
		case <-in.abortCh:
			return 0, io.EOF
		case chunk := <-in.chunks:
			in.pending = chunk
		case <-in.eofCh:
			// Final non-blocking drain after waking on eofCh.
			select {
			case chunk := <-in.chunks:
				in.pending = chunk
			default:
				return 0, io.EOF
			}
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
	in.mu.Lock()
	defer in.mu.Unlock()
	if in.closed || in.aborted {
		return io.ErrClosedPipe
	}
	select {
	case in.chunks <- copyOfData:
		return nil
	default:
		return errExecInputBackpressure
	}
}

// CloseInput signals EOF after all previously enqueued chunks are read.
func (in *execInput) CloseInput() {
	in.mu.Lock()
	if !in.closed {
		in.closed = true
		close(in.eofCh)
	}
	in.mu.Unlock()
}

// Abort immediately ends reads without draining remaining queued chunks.
func (in *execInput) Abort() {
	in.mu.Lock()
	if !in.aborted {
		in.aborted = true
		close(in.abortCh)
	}
	if !in.closed {
		in.closed = true
		close(in.eofCh)
	}
	in.mu.Unlock()
}

// Close delegates to Abort for cleanup on stream termination.
func (in *execInput) Close() { in.Abort() }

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
		// Replace the single queued resize with the latest dimensions.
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
	token  uint64
	input  *execInput
	resize *resizeQueue
	stdin  bool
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

// unregisterExecSessionToken deletes the session only when its registration
// token still matches, so late cleanup from an exited session can never evict
// a newer reattached terminal reusing the same streamID.
func (s *Server) unregisterExecSessionToken(id string, token uint64) {
	s.execMu.Lock()
	if existing, exists := s.execs[id]; exists && existing.token == token {
		delete(s.execs, id)
	}
	s.execMu.Unlock()
}

func (s *Server) execSession(id string) *execSession {
	s.execMu.Lock()
	defer s.execMu.Unlock()
	return s.execs[id]
}

// execEventWriter preserves every remote byte using base64, including ANSI
// escape sequences and non-UTF-8 output.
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

func (p execParams) tty() bool { return p.TTY == nil || *p.TTY }
func (p execParams) stdin() bool {
	if p.Stdin != nil {
		return *p.Stdin
	}
	return p.tty()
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
func (p execParams) request() PodExecRequest {
	return PodExecRequest{
		Namespace: p.Namespace, Pod: p.Pod, Container: p.Container,
		Command: append([]string(nil), p.Command...), TTY: p.tty(), Stdin: p.stdin(),
	}
}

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
	return PodExecRequest{
		Namespace: strings.TrimSpace(p.Namespace), Pod: strings.TrimSpace(p.Pod),
		Container: strings.TrimSpace(p.Container), Stdin: p.stdin(), TTY: p.tty(), Attach: true,
	}
}

type terminalStreamSpec struct {
	kind       string
	streamID   string
	execReq    PodExecRequest
	columns    uint16
	rows       uint16
	startedMap map[string]any
}

func (s *Server) startExec(ctx context.Context, request protocol.Request) {
	var params execParams
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
		return
	}
	if err := params.validate(); err != nil {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, errors.New("streamID is required"), nil)
		return
	}
	cols, rows := params.initialDimensions()
	s.startTerminalStream(ctx, request.ID, terminalStreamSpec{
		kind:     "exec",
		streamID: streamID,
		execReq:  params.request(),
		columns:  cols,
		rows:     rows,
		startedMap: map[string]any{
			"streamID": streamID, "status": "started", "namespace": params.Namespace,
			"pod": params.Pod, "container": params.Container, "command": params.Command,
			"tty": params.tty(), "stdin": params.stdin(),
		},
	})
}

func (s *Server) startAttach(ctx context.Context, request protocol.Request) {
	var params attachParams
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
		return
	}
	if err := params.validate(); err != nil {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
		return
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, errors.New("streamID is required"), nil)
		return
	}
	cols, rows := params.initialDimensions()
	req := params.request()
	s.startTerminalStream(ctx, request.ID, terminalStreamSpec{
		kind:     "attach",
		streamID: streamID,
		execReq:  req,
		columns:  cols,
		rows:     rows,
		startedMap: map[string]any{
			"streamID": streamID, "status": "started", "namespace": req.Namespace,
			"pod": req.Pod, "container": req.Container, "attach": true,
			"tty": req.TTY, "stdin": req.Stdin,
		},
	})
}

func (s *Server) startTerminalStream(ctx context.Context, requestID string, spec terminalStreamSpec) {
	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(requestID, spec.streamID, spec.kind, cancel)
	if rejected {
		return
	}
	input := newExecInput()
	var resize *resizeQueue
	if spec.execReq.TTY {
		resize = newResizeQueue(spec.columns, spec.rows)
	}
	session := &execSession{token: token, input: input, resize: resize, stdin: spec.execReq.Stdin}
	if !s.registerExecSession(spec.streamID, session) {
		s.unregisterStreamToken(spec.streamID, token)
		input.Abort()
		if resize != nil {
			resize.Close()
		}
		cancel()
		s.writeFailure(requestID, protocol.ErrCodeStreamExists, fmt.Errorf("exec stream %q already exists", spec.streamID), nil)
		return
	}
	if !s.writeStreamResponse(requestID, spec.streamID, generation, spec.startedMap) {
		s.unregisterExecSessionToken(spec.streamID, token)
		s.unregisterStreamToken(spec.streamID, token)
		input.Abort()
		if resize != nil {
			resize.Close()
		}
		cancel()
		return
	}
	s.writeStreamEvent(spec.streamID, generation, protocol.EventExecStarted, spec.startedMap)
	s.work.Add(1)
	go func() {
		defer s.work.Done()
		defer s.unregisterExecSessionToken(spec.streamID, token)
		defer s.unregisterStreamToken(spec.streamID, token)
		defer cancel()
		defer input.Abort()
		if resize != nil {
			defer resize.Close()
		}

		streams := PodExecStreams{
			Stdout: execEventWriter{server: s, streamID: spec.streamID, generation: generation, event: protocol.EventExecStdout},
			Stderr: execEventWriter{server: s, streamID: spec.streamID, generation: generation, event: protocol.EventExecStderr},
		}
		if spec.execReq.Stdin {
			streams.Stdin = input
		}
		if resize != nil {
			streams.TerminalSizeQueue = resize
		}
		execErr := s.cluster.PodExec(streamContext, spec.execReq, streams)
		closeResult := map[string]any{"reason": "completed", "exitCode": 0}
		if streamContext.Err() != nil {
			closeResult = map[string]any{"reason": "cancelled"}
		} else if execErr != nil {
			closeResult = map[string]any{"reason": "error", "message": protocol.SanitizeErrorMessage(execErr.Error())}
			if exitCode, isExit := remoteExitCode(execErr); isExit {
				closeResult["exitCode"] = exitCode
			}
			s.writeStreamEvent(spec.streamID, generation, protocol.EventExecError, closeResult)
		}
		s.unregisterExecSessionToken(spec.streamID, token)
		s.closeStreamWithEvent(spec.streamID, token, generation, protocol.EventExecClosed, closeResult)
	}()
}

func (s *Server) handleExecStdin(request protocol.Request) (any, *operationError) {
	params, err := decodeExecInputParams(request)
	if err != nil {
		return nil, invalidParams(err)
	}
	session := s.execSession(params.StreamID)
	if session == nil {
		return nil, &operationError{code: protocol.ErrCodeStreamNotFound, err: fmt.Errorf("exec stream %q is not active", params.StreamID)}
	}
	if !session.stdin {
		return nil, invalidParams(errors.New("exec.stdin requires an exec stream opened with stdin: true"))
	}
	if err := session.input.Enqueue(params.Data); err != nil {
		if errors.Is(err, io.ErrClosedPipe) {
			return nil, &operationError{code: protocol.ErrCodeStreamClosed, err: fmt.Errorf("exec stream %q is closed", params.StreamID)}
		}
		if errors.Is(err, errExecInputBackpressure) {
			return nil, &operationError{code: protocol.ErrCodeInputBackpressure, err: err}
		}
		return nil, invalidParams(err)
	}
	return map[string]any{"streamID": params.StreamID, "accepted": true, "bytes": len(params.Data)}, nil
}

func (s *Server) handleExecStdinClose(request protocol.Request) (any, *operationError) {
	streamID, err := decodeExecStreamID(request)
	if err != nil {
		return nil, invalidParams(err)
	}
	session := s.execSession(streamID)
	if session == nil {
		return nil, &operationError{code: protocol.ErrCodeStreamNotFound, err: fmt.Errorf("exec stream %q is not active", streamID)}
	}
	if !session.stdin {
		return nil, invalidParams(errors.New("exec.stdin.close requires an exec stream opened with stdin: true"))
	}
	session.input.CloseInput()
	return map[string]any{"streamID": streamID, "closed": true}, nil
}

func (s *Server) handleExecResize(request protocol.Request) (any, *operationError) {
	params, err := decodeExecResizeParams(request)
	if err != nil {
		return nil, invalidParams(err)
	}
	session := s.execSession(params.StreamID)
	if session == nil {
		return nil, &operationError{code: protocol.ErrCodeStreamNotFound, err: fmt.Errorf("exec stream %q is not active", params.StreamID)}
	}
	if session.resize == nil {
		return nil, invalidParams(errors.New("exec.resize requires a TTY exec stream"))
	}
	if err := session.resize.Resize(params.Columns, params.Rows); err != nil {
		if errors.Is(err, io.ErrClosedPipe) {
			return nil, &operationError{code: protocol.ErrCodeStreamClosed, err: fmt.Errorf("exec stream %q is closed", params.StreamID)}
		}
		return nil, invalidParams(err)
	}
	return map[string]any{"streamID": params.StreamID, "accepted": true, "columns": params.Columns, "rows": params.Rows}, nil
}

func remoteExitCode(err error) (int, bool) {
	var exitError kubeexec.ExitError
	if errors.As(err, &exitError) && exitError.Exited() {
		return exitError.ExitStatus(), true
	}
	return 0, false
}

type execInputParams struct {
	StreamID   string  `json:"streamID"`
	Data       *string `json:"data"`
	DataBase64 *string `json:"dataBase64"`
}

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
	type out struct {
		StreamID string
		Data     []byte
	}
	var params execInputParams
	if err := decodeParams(request.Params, &params); err != nil {
		return out{}, err
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		return out{}, errors.New("streamID is required")
	}
	if params.Data != nil && params.DataBase64 != nil {
		return out{}, errors.New("provide exactly one of data or dataBase64")
	}
	if params.Data == nil && params.DataBase64 == nil {
		return out{}, errors.New("data or dataBase64 is required")
	}
	var data []byte
	if params.Data != nil {
		data = []byte(*params.Data)
	} else {
		decoded, err := base64.StdEncoding.DecodeString(*params.DataBase64)
		if err != nil {
			return out{}, fmt.Errorf("decode dataBase64: %w", err)
		}
		data = decoded
	}
	return out{StreamID: streamID, Data: data}, nil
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
	type out struct {
		StreamID string
		Columns  uint16
		Rows     uint16
	}
	var params execResizeParams
	if err := decodeParams(request.Params, &params); err != nil {
		return out{}, err
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		return out{}, errors.New("streamID is required")
	}
	if params.Columns < 1 || params.Columns > 65535 || params.Rows < 1 || params.Rows > 65535 {
		return out{}, errors.New("columns and rows must be between 1 and 65535")
	}
	return out{StreamID: streamID, Columns: uint16(params.Columns), Rows: uint16(params.Rows)}, nil
}
