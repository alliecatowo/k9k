package api

import (
	"bytes"
	"encoding/json"
	"testing"

	"github.com/k9k-app/k9k/backend/internal/protocol"
)

func TestStreamRegistryBoundsActiveStreamsAndReleasesCancelledSlots(t *testing.T) {
	server := NewServer(nil, nil, &bytes.Buffer{})
	for index := range maxActiveStreams {
		id := streamTestID(index)
		if got := server.registerStream(id, func() {}); got != streamRegistered {
			t.Fatalf("register %q = %v, want registered", id, got)
		}
	}
	if got := server.registerStream("overflow", func() {}); got != streamLimitReached {
		t.Fatalf("overflow register = %v, want streamLimitReached", got)
	}

	server.unregisterStream(streamTestID(0))
	if got := server.registerStream("replacement", func() {}); got != streamRegistered {
		t.Fatalf("replacement register = %v, want registered", got)
	}
}

func TestStreamRegistryReturnsStableCapacityError(t *testing.T) {
	var output bytes.Buffer
	server := NewServer(nil, nil, &output)
	for index := range maxActiveStreams {
		if got := server.registerStream(streamTestID(index), func() {}); got != streamRegistered {
			t.Fatalf("register %d = %v", index, got)
		}
	}

	cancelled := false
	if rejected := server.registerStreamFailure("overflow-request", "overflow", func() { cancelled = true }); !rejected {
		t.Fatal("overflow registration unexpectedly succeeded")
	}
	if !cancelled {
		t.Fatal("rejected stream context was not cancelled")
	}
	var response protocol.Envelope
	if err := json.Unmarshal(output.Bytes(), &response); err != nil {
		t.Fatalf("decode capacity response: %v; output=%q", err, output.String())
	}
	if response.ID != "overflow-request" || response.Error == nil || response.Error.Code != "stream_limit" {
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

	token1, status := server.registerStreamWithToken("pod-logs", func() {})
	if status != streamRegistered || token1 == 0 {
		t.Fatalf("first register = (%d, %v), want non-zero token and registered", token1, status)
	}

	duplicateCancelled := false
	if _, rejected := server.registerStreamFailureWithToken("dup-req", "pod-logs", func() { duplicateCancelled = true }); !rejected {
		t.Fatal("duplicate active stream unexpectedly succeeded")
	}
	if !duplicateCancelled {
		t.Fatal("duplicate stream context was not cancelled")
	}
	var dupResp protocol.Envelope
	if err := json.Unmarshal(output.Bytes(), &dupResp); err != nil {
		t.Fatalf("decode duplicate response: %v; output=%q", err, output.String())
	}
	if dupResp.ID != "dup-req" || dupResp.Error == nil || dupResp.Error.Code != "stream_exists" {
		t.Fatalf("duplicate response = %#v, want stream_exists", dupResp)
	}

	server.unregisterStreamToken("pod-logs", token1)
	if got := server.activeStreamCount(); got != 0 {
		t.Fatalf("activeStreamCount after unregister = %d, want 0", got)
	}

	reattachedCancelled := false
	token2, status := server.registerStreamWithToken("pod-logs", func() { reattachedCancelled = true })
	if status != streamRegistered || token2 == token1 {
		t.Fatalf("reattach register = (%d, %v), want new token != %d and registered", token2, status, token1)
	}

	// A delayed cleanup for the earlier token must never evict the replacement stream.
	server.unregisterStreamToken("pod-logs", token1)
	if got := server.activeStreamCount(); got != 1 {
		t.Fatalf("stale token evicted reattached stream: activeStreamCount = %d, want 1", got)
	}
	if got := server.registerStream("pod-logs", func() {}); got != streamAlreadyExists {
		t.Fatalf("duplicate after stale unregister = %v, want streamAlreadyExists", got)
	}

	server.cancelAllStreams()
	if !reattachedCancelled {
		t.Fatal("cancelAllStreams did not cancel reattached stream")
	}
	if got := server.activeStreamCount(); got != 0 {
		t.Fatalf("activeStreamCount after cancelAllStreams = %d, want 0", got)
	}
}

func streamTestID(index int) string { return "stream-" + string(rune('a'+index)) }
