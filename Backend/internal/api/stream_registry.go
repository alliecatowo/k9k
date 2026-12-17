package api

import (
	"context"
	"fmt"
)

// maxActiveStreams protects the long-lived helper from an accidental client
// loop retaining watches, logs, terminals, or forwards forever. It is per
// helper process, deliberately leaves ample room for normal parallel work,
// and is released as soon as a stream closes or is cancelled.
const maxActiveStreams = 64

type streamRegistration uint8

const (
	streamRegistered streamRegistration = iota
	streamAlreadyExists
	streamLimitReached
)

// streamEntry binds a stream ID to a monotonically increasing registration
// token so a late cleanup from an ended or cancelled stream can never
// unregister a newer reattached stream that reused the same stream ID.
type streamEntry struct {
	token  uint64
	cancel context.CancelFunc
}

func (s *Server) registerStream(id string, cancel context.CancelFunc) streamRegistration {
	_, status := s.registerStreamWithToken(id, cancel)
	return status
}

func (s *Server) registerStreamWithToken(id string, cancel context.CancelFunc) (uint64, streamRegistration) {
	s.streamMu.Lock()
	defer s.streamMu.Unlock()
	if _, exists := s.streams[id]; exists {
		return 0, streamAlreadyExists
	}
	if len(s.streams) >= maxActiveStreams {
		return 0, streamLimitReached
	}
	s.nextStreamToken++
	token := s.nextStreamToken
	s.streams[id] = streamEntry{token: token, cancel: cancel}
	return token, streamRegistered
}

func (s *Server) registerStreamFailure(requestID, streamID string, cancel context.CancelFunc) bool {
	_, rejected := s.registerStreamFailureWithToken(requestID, streamID, cancel)
	return rejected
}

func (s *Server) registerStreamFailureWithToken(requestID, streamID string, cancel context.CancelFunc) (uint64, bool) {
	token, status := s.registerStreamWithToken(streamID, cancel)
	switch status {
	case streamRegistered:
		return token, false
	case streamAlreadyExists:
		cancel()
		s.writeFailure(requestID, "stream_exists", fmt.Errorf("stream %q already exists", streamID), nil)
	case streamLimitReached:
		cancel()
		s.writeFailure(requestID, "stream_limit", fmt.Errorf("K9k allows at most %d active streams; cancel an existing stream before opening another", maxActiveStreams), map[string]any{"limit": maxActiveStreams})
	}
	return 0, true
}

func (s *Server) unregisterStreamToken(id string, token uint64) {
	s.streamMu.Lock()
	if entry, exists := s.streams[id]; exists && entry.token == token {
		delete(s.streams, id)
	}
	s.streamMu.Unlock()
}

func (s *Server) activeStreamCount() int {
	s.streamMu.Lock()
	defer s.streamMu.Unlock()
	return len(s.streams)
}
