package api

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"

	"github.com/k9k-app/k9k/backend/internal/protocol"
	corev1 "k8s.io/api/core/v1"
	eventsv1 "k8s.io/api/events/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/watch"
)

const (
	defaultLogTailLines  int64 = 500
	maxLogTailLines      int64 = 10_000
	maxLogSinceSeconds   int64 = 31 * 24 * 60 * 60
	defaultLogLimitBytes int64 = 8 << 20
	maxLogLimitBytes     int64 = 16 << 20
	maxLogLineBytes            = 512 << 10
)

type portForwardParams struct {
	StreamID     string `json:"streamID"`
	Namespace    string `json:"namespace"`
	Pod          string `json:"pod"`
	LocalPort    int    `json:"localPort"`
	RemotePort   int    `json:"remotePort"`
	LocalAddress string `json:"localAddress"`
}

func (p *portForwardParams) validate() error {
	p.Namespace = strings.TrimSpace(p.Namespace)
	p.Pod = strings.TrimSpace(p.Pod)
	if p.Namespace == "" || p.Pod == "" {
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
// both the API-server tunnel and local listener.
func (s *Server) startPortForward(ctx context.Context, request protocol.Request) {
	var params portForwardParams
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

	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, "portforward", cancel)
	if rejected {
		return
	}
	defer s.unregisterStreamToken(streamID, token)
	defer cancel()

	ready := make(chan PortForwardBinding, 1)
	done := make(chan error, 1)
	go func() {
		done <- s.cluster.PortForward(streamContext, params.request(), func(binding PortForwardBinding) {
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
		// writeStreamResponse always emits either Response or a context_switched
		// failure, so mark responseWritten unconditionally to avoid duplicates.
		responseWritten = true
		if !s.writeStreamResponse(request.ID, streamID, generation, result) {
			forwardErr = <-done
			break
		}
		s.writeStreamEvent(streamID, generation, protocol.EventPortForwardReady, result)
		forwardErr = <-done
	case forwardErr = <-done:
		if streamContext.Err() == nil {
			if forwardErr == nil {
				forwardErr = errors.New("port forward ended before it was ready")
			}
			s.writeFailure(request.ID, protocol.ErrCodeKubernetesError, sanitizedError{err: forwardErr}, classifyKubeError(forwardErr, errorContext{
				Verb: "create", Version: "v1", Resource: "pods", Subresource: "portforward",
				Namespace: params.Namespace, Name: params.Pod, Namespaced: boolPtr(true),
			}))
			return
		}
	}
	if streamContext.Err() != nil && !responseWritten {
		s.writeStreamResponse(request.ID, streamID, generation, map[string]any{"streamID": streamID, "status": "cancelled"})
	}

	reason := "completed"
	if streamContext.Err() != nil {
		reason = "cancelled"
	} else if forwardErr != nil {
		reason = "error"
		s.writeStreamEvent(streamID, generation, protocol.EventPortForwardError, map[string]any{"message": protocol.SanitizeErrorMessage(forwardErr.Error())})
	}
	s.closeStreamWithEvent(streamID, token, generation, protocol.EventPortForwardClosed, map[string]any{"reason": reason})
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

// readBoundedLine reads one newline-terminated line capped at maxBytes.
// Overlong lines are split cleanly into bounded chunks rather than aborting
// the log stream or blowing helper memory.
func readBoundedLine(reader *bufio.Reader, maxBytes int) (string, bool, error) {
	var buf bytes.Buffer
	for {
		fragment, isPrefix, err := reader.ReadLine()
		if len(fragment) > 0 {
			remaining := maxBytes - buf.Len()
			if len(fragment) > remaining {
				buf.Write(fragment[:remaining])
				return buf.String(), true, nil
			}
			buf.Write(fragment)
		}
		if !isPrefix {
			return buf.String(), false, err
		}
		if buf.Len() >= maxBytes {
			return buf.String(), true, nil
		}
	}
}

func (s *Server) startLogs(ctx context.Context, request protocol.Request) {
	var params logParams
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
	streamContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, "logs", cancel)
	if rejected {
		return
	}
	stream, err := s.cluster.PodLogs(streamContext, params.request())
	if err != nil {
		s.unregisterStreamToken(streamID, token)
		cancel()
		s.writeFailure(request.ID, protocol.ErrCodeKubernetesError, sanitizedError{err: err}, classifyKubeError(err, errorContext{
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
		stopClose := context.AfterFunc(streamContext, closeStream)
		defer func() {
			stopClose()
			closeStream()
		}()

		reader := bufio.NewReaderSize(stream, 64*1024)
		reason := "completed"
		for {
			if streamContext.Err() != nil {
				reason = "cancelled"
				break
			}
			line, truncated, readErr := readBoundedLine(reader, maxLogLineBytes)
			if line != "" || readErr == nil {
				payload := map[string]any{"line": line}
				if truncated {
					payload["truncated"] = true
				}
				s.writeStreamEvent(streamID, generation, protocol.EventLogsData, payload)
			}
			if readErr != nil {
				if errors.Is(readErr, io.EOF) {
					break
				}
				if streamContext.Err() != nil {
					reason = "cancelled"
				} else {
					s.writeStreamEvent(streamID, generation, protocol.EventLogsError, map[string]any{"message": protocol.SanitizeErrorMessage(readErr.Error())})
					reason = "error"
				}
				break
			}
		}
		if streamContext.Err() != nil {
			reason = "cancelled"
		}
		stopClose()
		closeStream()
		s.closeStreamWithEvent(streamID, token, generation, protocol.EventLogsClosed, map[string]any{"reason": reason})
	}()
}

func (s *Server) startWatch(ctx context.Context, request protocol.Request) {
	params, err := decodeResourceParams(request.Params, false)
	if err != nil {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
		return
	}
	if len(params.Columns) > 32 {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, errors.New("at most 32 projected columns are supported"), nil)
		return
	}
	for _, column := range params.Columns {
		if err := validateProjectionPath(column); err != nil {
			s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
			return
		}
	}
	streamID := request.StreamID
	if streamID == "" {
		streamID = params.StreamID
	}
	if streamID == "" {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, errors.New("streamID is required"), nil)
		return
	}

	watchContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, "watch", cancel)
	if rejected {
		return
	}

	watcher, watchErr := s.cluster.Watch(watchContext, params.gvr(), params.Namespace, params.isNamespaced(), params.Selector, params.FieldSelector, params.ResourceVersion)
	if watchErr != nil {
		s.unregisterStreamToken(streamID, token)
		cancel()
		namespaced := params.isNamespaced()
		s.writeFailure(request.ID, protocol.ErrCodeKubernetesError, sanitizedError{err: watchErr}, classifyKubeError(watchErr, errorContext{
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
		stopWatch := context.AfterFunc(watchContext, watcher.Stop)
		defer func() {
			stopWatch()
			watcher.Stop()
		}()
		s.writeStreamEvent(streamID, generation, protocol.EventResourceWatchStarted, map[string]any{"gvr": params.gvrString(), "namespace": params.Namespace, "resourceVersion": params.ResourceVersion})

		reason := "completed"
		for event := range watcher.ResultChan() {
			if event.Type == watch.Error {
				msg := watchErrorMessage(event.Object)
				s.writeStreamEvent(streamID, generation, protocol.EventResourceWatchError, map[string]any{"message": msg})
				reason = "error"
				continue
			}
			if object, ok := event.Object.(*unstructured.Unstructured); ok {
				name := watchEventName(event.Type)
				if name != "" {
					if params.Compact {
						s.writeStreamEvent(streamID, generation, name, summarizeProjected(object, params.Columns))
					} else {
						s.writeStreamEvent(streamID, generation, name, Summarize(object))
					}
					continue
				}
				if event.Type == watch.Bookmark {
					s.writeStreamEvent(streamID, generation, protocol.EventResourceWatchBookmark, map[string]any{"resourceVersion": object.GetResourceVersion()})
					continue
				}
			}
			s.writeStreamEvent(streamID, generation, protocol.EventResourceWatchEvent, map[string]any{"type": string(event.Type), "resource": event.Object})
		}

		if watchContext.Err() != nil {
			reason = "cancelled"
		}
		s.closeStreamWithEvent(streamID, token, generation, protocol.EventResourceWatchClosed, map[string]any{"reason": reason})
	}()
}

// startEventsWatch streams live Kubernetes Events using WatchEvents
// (events.k8s.io/v1 preferred with core/v1 fallback inside internal/kube).
func (s *Server) startEventsWatch(ctx context.Context, request protocol.Request) {
	var params struct {
		StreamID        string `json:"streamID"`
		Namespace       string `json:"namespace"`
		UID             string `json:"uid"`
		ResourceVersion string `json:"resourceVersion"`
	}
	if err := decodeParams(request.Params, &params); err != nil {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, err, nil)
		return
	}
	params.Namespace = strings.TrimSpace(params.Namespace)
	params.UID = strings.TrimSpace(params.UID)
	params.ResourceVersion = strings.TrimSpace(params.ResourceVersion)
	if params.Namespace == "" && params.UID == "" {
		s.writeFailure(request.ID, protocol.ErrCodeInvalidParams, errors.New("namespace or uid is required for events.watch"), nil)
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

	watchContext, cancel := context.WithCancel(ctx)
	token, generation, rejected := s.registerContextStream(request.ID, streamID, "watch", cancel)
	if rejected {
		return
	}

	watcher, watchErr := s.cluster.WatchEvents(watchContext, params.Namespace, params.UID, params.ResourceVersion)
	if watchErr != nil {
		s.unregisterStreamToken(streamID, token)
		cancel()
		s.writeFailure(request.ID, protocol.ErrCodeKubernetesError, sanitizedError{err: watchErr}, classifyKubeError(watchErr, errorContext{
			Verb: "watch", Group: "events.k8s.io", Version: "v1", Resource: "events",
			Namespace: params.Namespace, Namespaced: boolPtr(params.Namespace != ""),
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
		stopWatch := context.AfterFunc(watchContext, watcher.Stop)
		defer func() {
			stopWatch()
			watcher.Stop()
		}()
		s.writeStreamEvent(streamID, generation, protocol.EventEventsWatchStarted, map[string]any{"namespace": params.Namespace, "uid": params.UID, "resourceVersion": params.ResourceVersion})

		reason := "completed"
		for event := range watcher.ResultChan() {
			if event.Type == watch.Error {
				s.writeStreamEvent(streamID, generation, protocol.EventEventsWatchError, map[string]any{"message": watchErrorMessage(event.Object)})
				reason = "error"
				continue
			}
			if event.Type == watch.Bookmark {
				continue
			}
			var clusterEvent ClusterEvent
			switch obj := event.Object.(type) {
			case *eventsv1.Event:
				last := obj.EventTime.Time
				if last.IsZero() {
					last = obj.DeprecatedLastTimestamp.Time
				}
				if last.IsZero() {
					last = obj.CreationTimestamp.Time
				}
				count := obj.DeprecatedCount
				if obj.Series != nil && obj.Series.Count > 0 {
					count = obj.Series.Count
				}
				source := obj.ReportingController
				if source == "" {
					source = obj.DeprecatedSource.Component
				}
				clusterEvent = ClusterEvent{
					Namespace: obj.Namespace, Type: obj.Type, Reason: obj.Reason, Message: obj.Note,
					Count: count, FirstSeen: obj.DeprecatedFirstTimestamp.Time, LastSeen: last, Source: source,
				}
			case *corev1.Event:
				last := obj.LastTimestamp.Time
				if last.IsZero() {
					last = obj.EventTime.Time
				}
				if last.IsZero() {
					last = obj.CreationTimestamp.Time
				}
				clusterEvent = ClusterEvent{
					Namespace: obj.Namespace, Type: obj.Type, Reason: obj.Reason, Message: obj.Message,
					Count: obj.Count, FirstSeen: obj.FirstTimestamp.Time, LastSeen: last, Source: obj.Source.Component,
				}
			default:
				continue
			}
			s.writeStreamEvent(streamID, generation, protocol.EventEventsWatchEvent, map[string]any{"type": string(event.Type), "event": clusterEvent})
		}

		if watchContext.Err() != nil {
			reason = "cancelled"
		}
		s.closeStreamWithEvent(streamID, token, generation, protocol.EventEventsWatchClosed, map[string]any{"reason": reason})
	}()
}

func watchErrorMessage(object any) string {
	if status, ok := object.(*metav1.Status); ok && status != nil {
		if status.Message != "" {
			return protocol.SanitizeErrorMessage(status.Message)
		}
		if status.Reason != "" {
			return protocol.SanitizeErrorMessage(string(status.Reason))
		}
	}
	return "watch stream returned an error"
}

func watchEventName(eventType watch.EventType) string {
	switch eventType {
	case watch.Added:
		return protocol.EventResourceAdded
	case watch.Modified:
		return protocol.EventResourceModified
	case watch.Deleted:
		return protocol.EventResourceDeleted
	default:
		return ""
	}
}
