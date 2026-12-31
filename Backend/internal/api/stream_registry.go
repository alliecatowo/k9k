package api

import (
	"context"
	"fmt"

	"github.com/k9k-app/k9k/backend/internal/protocol"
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
// token and stream kind so a late cleanup can never unregister a newer
// reattached stream and read-only mode can cancel only interactive/mutating
// stream kinds (exec, attach, portforward).
type streamEntry struct {
	token  uint64
	kind   string
	cancel context.CancelFunc
}

func (s *Server) registerStreamWithToken(id, kind string, cancel context.CancelFunc) (uint64, streamRegistration) {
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
	s.streams[id] = streamEntry{token: token, kind: kind, cancel: cancel}
	return token, streamRegistered
}

func (s *Server) registerStreamFailureWithToken(requestID, streamID, kind string, cancel context.CancelFunc) (uint64, bool) {
	token, status := s.registerStreamWithToken(streamID, kind, cancel)
	switch status {
	case streamRegistered:
		return token, false
	case streamAlreadyExists:
		cancel()
		s.writeFailure(requestID, protocol.ErrCodeStreamExists, fmt.Errorf("stream %q already exists", streamID), nil)
	case streamLimitReached:
		cancel()
		s.writeFailure(requestID, protocol.ErrCodeStreamLimit, fmt.Errorf("K9k allows at most %d active streams; cancel an existing stream before opening another", maxActiveStreams), map[string]any{"limit": maxActiveStreams})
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

func (s *Server) cancelStreamsByKind(kinds ...string) int {
	if len(kinds) == 0 {
		return 0
	}
	wanted := make(map[string]struct{}, len(kinds))
	for _, kind := range kinds {
		wanted[kind] = struct{}{}
	}
	s.streamMu.Lock()
	var cancels []context.CancelFunc
	for id, entry := range s.streams {
		if _, match := wanted[entry.kind]; match {
			cancels = append(cancels, entry.cancel)
			delete(s.streams, id)
		}
	}
	s.streamMu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
	return len(cancels)
}
