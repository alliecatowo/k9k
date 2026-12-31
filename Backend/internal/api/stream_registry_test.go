package api

import (
	"bytes"
	"encoding/json"
	"testing"

	"github.com/k9k-app/k9k/backend/internal/protocol"
)

func testActiveStreamCount(s *Server) int {
	s.streamMu.Lock()
	defer s.streamMu.Unlock()
	return len(s.streams)
}

func TestStreamRegistryBoundsActiveStreamsAndReleasesCancelledSlots(t *testing.T) {
	server := NewServer(nil, nil, &bytes.Buffer{})
	var firstToken uint64
	for index := range maxActiveStreams {
		id := streamTestID(index)
		token, got := server.registerStreamWithToken(id, "watch", func() {})
		if got != streamRegistered {
			t.Fatalf("register %q = %v, want registered", id, got)
		}
		if index == 0 {
			firstToken = token
		}
	}
	if _, got := server.registerStreamWithToken("overflow", "watch", func() {}); got != streamLimitReached {
		t.Fatalf("overflow register = %v, want streamLimitReached", got)
	}

	server.unregisterStreamToken(streamTestID(0), firstToken)
	if _, got := server.registerStreamWithToken("replacement", "watch", func() {}); got != streamRegistered {
		t.Fatalf("replacement register = %v, want registered", got)
	}
}

func TestStreamRegistryReturnsStableCapacityError(t *testing.T) {
	var output bytes.Buffer
	server := NewServer(nil, nil, &output)
	for index := range maxActiveStreams {
		if _, got := server.registerStreamWithToken(streamTestID(index), "logs", func() {}); got != streamRegistered {
			t.Fatalf("register %d = %v", index, got)
		}
	}

	cancelled := false
	if _, rejected := server.registerStreamFailureWithToken("overflow-request", "overflow", "logs", func() { cancelled = true }); !rejected {
		t.Fatal("overflow registration unexpectedly succeeded")
	}
	if !cancelled {
		t.Fatal("rejected stream context was not cancelled")
	}
	var response protocol.Envelope
	if err := json.Unmarshal(output.Bytes(), &response); err != nil {
		t.Fatalf("decode capacity response: %v; output=%q", err, output.String())
	}
	if response.ID != "overflow-request" || response.Error == nil || response.Error.Code != protocol.ErrCodeStreamLimit {
		t.Fatalf("capacity response = %#v, want stream_limit", response)
	}
	details, ok := response.Error.Details.(map[string]any)
	if !ok || details["limit"] != float64(maxActiveStreams) {
		t.Fatalf("capacity details = %#v, want limit %d", response.Error.Details, maxActiveStreams)
	}

	server.cancelAllStreams()
}

func TestStreamRegistryPreventsStaleUnregisterAndSupportsReattach(t *testing.T) {
	var output bytes.Buffer
	server := NewServer(nil, nil, &output)

	token1, status := server.registerStreamWithToken("pod-logs", "logs", func() {})
	if status != streamRegistered || token1 == 0 {
		t.Fatalf("first register = (%d, %v), want non-zero token and registered", token1, status)
	}

	duplicateCancelled := false
	if _, rejected := server.registerStreamFailureWithToken("dup-req", "pod-logs", "logs", func() { duplicateCancelled = true }); !rejected {
		t.Fatal("duplicate active stream unexpectedly succeeded")
	}
	if !duplicateCancelled {
		t.Fatal("duplicate stream context was not cancelled")
	}
	var dupResp protocol.Envelope
	if err := json.Unmarshal(output.Bytes(), &dupResp); err != nil {
		t.Fatalf("decode duplicate response: %v; output=%q", err, output.String())
	}
	if dupResp.ID != "dup-req" || dupResp.Error == nil || dupResp.Error.Code != protocol.ErrCodeStreamExists {
		t.Fatalf("duplicate response = %#v, want stream_exists", dupResp)
	}

	server.unregisterStreamToken("pod-logs", token1)
	if got := testActiveStreamCount(server); got != 0 {
		t.Fatalf("activeStreamCount after unregister = %d, want 0", got)
	}

	reattachedCancelled := false
	token2, status := server.registerStreamWithToken("pod-logs", "logs", func() { reattachedCancelled = true })
	if status != streamRegistered || token2 == token1 {
		t.Fatalf("reattach register = (%d, %v), want new token != %d and registered", token2, status, token1)
	}

	// A delayed cleanup for the earlier token must never evict the replacement stream.
	server.unregisterStreamToken("pod-logs", token1)
	if got := testActiveStreamCount(server); got != 1 {
		t.Fatalf("stale token evicted reattached stream: activeStreamCount = %d, want 1", got)
	}
	if _, got := server.registerStreamWithToken("pod-logs", "logs", func() {}); got != streamAlreadyExists {
		t.Fatalf("duplicate after stale unregister = %v, want streamAlreadyExists", got)
	}

	server.cancelAllStreams()
	if !reattachedCancelled {
		t.Fatal("cancelAllStreams did not cancel reattached stream")
	}
	if got := testActiveStreamCount(server); got != 0 {
		t.Fatalf("activeStreamCount after cancelAllStreams = %d, want 0", got)
	}
}

func TestStreamRegistryCancelStreamsByKind(t *testing.T) {
	server := NewServer(nil, nil, &bytes.Buffer{})
	var watchCancelled, logsCancelled, execCancelled, attachCancelled, pfCancelled bool
	_, _ = server.registerStreamWithToken("w1", "watch", func() { watchCancelled = true })
	_, _ = server.registerStreamWithToken("l1", "logs", func() { logsCancelled = true })
	_, _ = server.registerStreamWithToken("e1", "exec", func() { execCancelled = true })
	_, _ = server.registerStreamWithToken("a1", "attach", func() { attachCancelled = true })
	_, _ = server.registerStreamWithToken("p1", "portforward", func() { pfCancelled = true })

	server.setReadOnly(true)
	if !execCancelled || !attachCancelled || !pfCancelled {
		t.Fatalf("read-only must cancel exec/attach/portforward (exec=%t attach=%t pf=%t)", execCancelled, attachCancelled, pfCancelled)
	}
	if watchCancelled || logsCancelled {
		t.Fatalf("read-only must preserve watch/logs (watch=%t logs=%t)", watchCancelled, logsCancelled)
	}
	if got := testActiveStreamCount(server); got != 2 {
		t.Fatalf("remaining streams = %d, want 2", got)
	}
}

func streamTestID(index int) string { return "stream-" + string(rune('a'+index)) }
