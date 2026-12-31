package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// TestMain lets the test binary double as the k9k-core executable: when the
// marker variable is set it runs main() instead of the tests, so the process
// contract (stdin/stdout JSON, exit status, stderr diagnostics) is exercised
// exactly as the macOS app sees it.
func TestMain(m *testing.M) {
	if os.Getenv("K9K_CORE_TEST_RUN_MAIN") == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

func shouldStripCoreTestEnvKey(key string) bool {
	switch key {
	case "HOME", "XDG_CONFIG_HOME", "KUBECONFIG",
		"K9K_CORE_TEST_RUN_MAIN", "K9K_DISPOSABLE_ONLY", "K9S_CONFIG_DIR",
		"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
		"http_proxy", "https_proxy", "all_proxy", "no_proxy":
		return true
	}
	lower := strings.ToLower(key)
	return strings.HasPrefix(lower, "kubectl_") || strings.HasPrefix(lower, "kubernetes_")
}

func coreTestEnv(t *testing.T) []string {
	t.Helper()
	inherited := os.Environ()
	env := make([]string, 0, len(inherited)+4)
	for _, entry := range inherited {
		key, _, _ := strings.Cut(entry, "=")
		if shouldStripCoreTestEnvKey(key) {
			continue
		}
		env = append(env, entry)
	}
	home := t.TempDir()
	// An empty, isolated HOME and kubeconfig: k9k-core must still start and answer
	// without ever touching the host user's kubeconfig.
	return append(env,
		"K9K_CORE_TEST_RUN_MAIN=1",
		"HOME="+home,
		"XDG_CONFIG_HOME="+home+"/.config",
		"KUBECONFIG="+t.TempDir()+"/missing-kubeconfig",
	)
}

func runCore(t *testing.T, stdin string) (stdout, stderr string, err error) {
	t.Helper()
	exe, exeErr := os.Executable()
	if exeErr != nil {
		t.Fatal(exeErr)
	}
	cmd := exec.Command(exe)
	cmd.Env = coreTestEnv(t)
	cmd.Stdin = strings.NewReader(stdin)
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut

	done := make(chan error, 1)
	if startErr := cmd.Start(); startErr != nil {
		t.Fatal(startErr)
	}
	go func() { done <- cmd.Wait() }()
	select {
	case err = <-done:
	case <-time.After(20 * time.Second):
		_ = cmd.Process.Kill()
		<-done
		t.Fatal("k9k-core did not exit after stdin closed")
	}
	return out.String(), errOut.String(), err
}

func runCoreSequential(t *testing.T, requests []string) (responses []string, stderr string, err error) {
	t.Helper()
	exe, exeErr := os.Executable()
	if exeErr != nil {
		t.Fatal(exeErr)
	}
	cmd := exec.Command(exe)
	cmd.Env = coreTestEnv(t)

	stdinPipe, pipeErr := cmd.StdinPipe()
	if pipeErr != nil {
		t.Fatal(pipeErr)
	}
	stdoutPipe, pipeErr := cmd.StdoutPipe()
	if pipeErr != nil {
		_ = stdinPipe.Close()
		t.Fatal(pipeErr)
	}
	var errOut bytes.Buffer
	cmd.Stderr = &errOut

	if startErr := cmd.Start(); startErr != nil {
		t.Fatal(startErr)
	}

	stdinClosed := false
	closeStdin := func() error {
		if stdinClosed {
			return nil
		}
		stdinClosed = true
		return stdinPipe.Close()
	}

	stopRead := make(chan struct{})
	lines := make(chan string)
	readDone := make(chan struct{})
	var scanErr error
	go func() {
		defer close(readDone)
		defer close(lines)
		scanner := bufio.NewScanner(stdoutPipe)
		scanner.Buffer(make([]byte, 64*1024), 1024*1024)
		for scanner.Scan() {
			select {
			case lines <- scanner.Text():
			case <-stopRead:
				return
			}
		}
		scanErr = scanner.Err()
	}()

	waited := false
	defer func() {
		if !waited {
			_ = closeStdin()
			close(stopRead)
			if cmd.Process != nil {
				_ = cmd.Process.Kill()
			}
			<-readDone
			_ = cmd.Wait()
		}
	}()

	var (
		writeErr     error
		earlyEOF     bool
		failedReqIdx int
	)

	for i, req := range requests {
		payload := strings.TrimRight(req, "\r\n") + "\n"
		var reqEnv struct {
			ID string `json:"id"`
		}
		_ = json.Unmarshal([]byte(payload), &reqEnv)

		if _, wErr := io.WriteString(stdinPipe, payload); wErr != nil {
			writeErr = wErr
			failedReqIdx = i
			break
		}

		deadline := time.After(20 * time.Second)
		matched := false
		for !matched && !earlyEOF {
			select {
			case line, ok := <-lines:
				if !ok {
					earlyEOF = true
					failedReqIdx = i
					continue
				}
				responses = append(responses, line)
				if reqEnv.ID == "" {
					matched = true
					continue
				}
				var respEnv struct {
					ID   string `json:"id"`
					Type string `json:"type"`
				}
				if json.Unmarshal([]byte(line), &respEnv) == nil && respEnv.ID == reqEnv.ID && respEnv.Type == "response" {
					matched = true
				}
			case <-deadline:
				t.Fatalf("timed out waiting for k9k-core response to request %d (%q)", i, reqEnv.ID)
			}
		}
		if earlyEOF {
			break
		}
	}

	if closeErr := closeStdin(); closeErr != nil && writeErr == nil && !earlyEOF {
		t.Fatalf("close k9k-core stdin: %v", closeErr)
	}

	if !earlyEOF {
		drainDeadline := time.After(20 * time.Second)
		drained := false
		for !drained {
			select {
			case line, ok := <-lines:
				if !ok {
					drained = true
				} else {
					responses = append(responses, line)
				}
			case <-drainDeadline:
				t.Fatal("k9k-core did not close stdout after stdin closed")
			}
		}
	}
	<-readDone

	waitDone := make(chan error, 1)
	go func() { waitDone <- cmd.Wait() }()
	select {
	case err = <-waitDone:
		waited = true
	case <-time.After(20 * time.Second):
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		<-waitDone
		waited = true
		t.Fatal("k9k-core did not exit after stdin closed")
	}

	stderr = errOut.String()
	if err != nil {
		return responses, stderr, err
	}
	if writeErr != nil {
		t.Fatalf("write request %d to k9k-core: %v (stderr: %s)", failedReqIdx, writeErr, stderr)
	}
	if earlyEOF {
		t.Fatalf("k9k-core closed stdout before answering request %d (stderr: %s)", failedReqIdx, stderr)
	}
	if scanErr != nil {
		t.Fatalf("read k9k-core stdout: %v (stderr: %s)", scanErr, stderr)
	}
	return responses, stderr, nil
}

// runCoreDisposableConfigSummary launches the real helper binary in
// disposable-only mode with an isolated HOME and the given XDG_CONFIG_HOME
// and returns the decoded config.summary response.
func runCoreDisposableConfigSummary(t *testing.T, isolatedHome, xdg string) map[string]any {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe)
	// exec.Cmd keeps the last value for a duplicated key.
	cmd.Env = append(coreTestEnv(t), "HOME="+isolatedHome, "XDG_CONFIG_HOME="+xdg, "K9K_DISPOSABLE_ONLY=1")
	cmd.Stdin = strings.NewReader(`{"version":1,"id":"cfg","operation":"config.summary"}` + "\n")
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err = <-done:
	case <-time.After(20 * time.Second):
		_ = cmd.Process.Kill()
		<-done
		t.Fatal("k9k-core did not exit after stdin closed")
	}
	if err != nil {
		t.Fatalf("k9k-core exited with %v (stderr: %s)", err, errOut.String())
	}
	var reply map[string]any
	line := strings.TrimSpace(strings.SplitN(out.String(), "\n", 2)[0])
	if err := json.Unmarshal([]byte(line), &reply); err != nil {
		t.Fatalf("invalid JSON %q: %v", out.String(), err)
	}
	return reply
}

func TestDisposableHelperRefusesInheritedPersonalXDGConfigHome(t *testing.T) {
	account, err := user.Current()
	if err != nil || strings.TrimSpace(account.HomeDir) == "" {
		t.Skipf("account home unavailable: %v", err)
	}
	isolatedHome := t.TempDir()
	// The helper must refuse before reading anything below the real account
	// home; the test itself never reads or writes there.
	reply := runCoreDisposableConfigSummary(t, isolatedHome, filepath.Join(account.HomeDir, ".config"))
	if reply["id"] != "cfg" || reply["error"] == nil || reply["result"] != nil {
		t.Fatalf("disposable config.summary with personal XDG_CONFIG_HOME = %#v, want config_error", reply)
	}
	if errorBody, _ := reply["error"].(map[string]any); errorBody["code"] != "config_error" {
		t.Fatalf("error = %#v, want config_error", reply["error"])
	}

	resolvedTemp, err := filepath.EvalSymlinks(isolatedHome)
	if err != nil {
		t.Fatalf("resolve isolatedHome %q: %v", isolatedHome, err)
	}
	resolvedAccount, err := filepath.EvalSymlinks(account.HomeDir)
	if err != nil {
		t.Fatalf("resolve account home %q: %v", account.HomeDir, err)
	}
	if strings.HasPrefix(strings.ToLower(resolvedTemp)+"/", strings.ToLower(resolvedAccount)+"/") {
		t.Skip("temporary directory is inside the account home; isolated-fixture check not meaningful here")
	}
	reply = runCoreDisposableConfigSummary(t, isolatedHome, filepath.Join(isolatedHome, ".config"))
	result, _ := reply["result"].(map[string]any)
	if reply["error"] != nil || result == nil || result["directory"] != filepath.Join(isolatedHome, ".config", "k9s") {
		t.Fatalf("disposable config.summary with isolated fixture = %#v, want directory under isolated HOME", reply)
	}
}

func TestHealthPingWithoutUsableKubeconfig(t *testing.T) {
	stdout, stderr, err := runCore(t, `{"version":1,"id":"t1","operation":"health.ping"}`+"\n")
	if err != nil {
		t.Fatalf("k9k-core exited with %v (stderr: %s)", err, stderr)
	}
	line := strings.TrimSpace(strings.SplitN(stdout, "\n", 2)[0])
	var reply struct {
		ID     string `json:"id"`
		Type   string `json:"type"`
		Result struct {
			Status string `json:"status"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(line), &reply); err != nil {
		t.Fatalf("stdout is not newline-delimited JSON: %q: %v", stdout, err)
	}
	if reply.ID != "t1" || reply.Type != "response" || reply.Result.Status != "ok" {
		t.Fatalf("unexpected reply %+v", reply)
	}
}

func TestStdoutCarriesOnlyProtocolFrames(t *testing.T) {
	stdout, stderr, err := runCore(t, `{"version":1,"id":"a","operation":"health.ping"}`+"\n"+`{"version":1,"id":"b","operation":"health.ping"}`+"\n")
	if err != nil {
		t.Fatal(err)
	}
	if stderr != "" {
		t.Fatalf("unexpected stderr: %q", stderr)
	}
	lines := strings.Split(strings.TrimSpace(stdout), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected one frame per request, got %d: %q", len(lines), stdout)
	}
	for _, line := range lines {
		if !json.Valid([]byte(line)) {
			t.Fatalf("non-JSON on stdout: %q", line)
		}
	}
}

func TestFirstRunMissingKubeconfigStatusAndExplicitReload(t *testing.T) {
	validConfig := t.TempDir() + "/synthetic.yaml"
	content := `apiVersion: v1
kind: Config
current-context: synth
contexts:
  - name: synth
    context:
      cluster: synth-cluster
      user: synth-user
      namespace: team-a
clusters:
  - name: synth-cluster
    cluster:
      server: http://127.0.0.1:1
users:
  - name: synth-user
    user:
      token: synthetic-token
`
	if err := os.WriteFile(validConfig, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}

	reloadParams, err := json.Marshal(map[string]any{"path": validConfig})
	if err != nil {
		t.Fatal(err)
	}
	s1Request := `{"version":1,"id":"s1","operation":"kubeconfig.status"}`
	s2Request := `{"version":1,"id":"s2","operation":"kubeconfig.reload","params":` + string(reloadParams) + `}`
	responses, stderr, err := runCoreSequential(t, []string{s1Request, s2Request})
	if err != nil {
		t.Fatalf("k9k-core exited with %v (stderr: %s)", err, stderr)
	}
	if len(responses) != 2 {
		t.Fatalf("expected 2 protocol responses, got %d: %q", len(responses), responses)
	}
	var s1, s2 map[string]any
	if err := json.Unmarshal([]byte(responses[0]), &s1); err != nil {
		t.Fatalf("invalid JSON %q: %v", responses[0], err)
	}
	if err := json.Unmarshal([]byte(responses[1]), &s2); err != nil {
		t.Fatalf("invalid JSON %q: %v", responses[1], err)
	}
	s1Result, _ := s1["result"].(map[string]any)
	if s1["id"] != "s1" || s1Result["state"] != "missing" {
		t.Fatalf("initial kubeconfig.status = %#v, want id=s1 state=missing", s1)
	}
	s2Result, _ := s2["result"].(map[string]any)
	if s2["id"] != "s2" || s2Result["state"] != "ready" || s2Result["activeContext"] != "synth" || s2Result["source"] != "explicit" {
		t.Fatalf("reloaded kubeconfig.status = %#v, want id=s2 ready/synth/explicit", s2)
	}
	combined := strings.Join(responses, "\n")
	if strings.Contains(combined, "synthetic-token") || strings.Contains(combined, "127.0.0.1:1") {
		t.Fatalf("kubeconfig.status/reload leaked sensitive kubeconfig values: %s", combined)
	}
}

type coreEnvelope struct {
	Version  int             `json:"version"`
	ID       string          `json:"id,omitempty"`
	StreamID string          `json:"streamID,omitempty"`
	Type     string          `json:"type"`
	Result   json.RawMessage `json:"result,omitempty"`
	Error    *struct {
		Code    string         `json:"code"`
		Message string         `json:"message"`
		Details map[string]any `json:"details,omitempty"`
	} `json:"error,omitempty"`
}

type safeBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *safeBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *safeBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type coreSession struct {
	t           *testing.T
	cmd         *exec.Cmd
	stdin       io.WriteCloser
	stderr      safeBuffer
	mu          sync.Mutex
	envelopes   []coreEnvelope
	rawLines    []string
	scanErr     error
	notify      chan struct{}
	readDone    chan struct{}
	stdinClosed bool
	waited      bool
}

func startCoreSession(t *testing.T) *coreSession {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe)
	cmd.Env = coreTestEnv(t)

	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdinPipe.Close()
		t.Fatal(err)
	}
	session := &coreSession{
		t:        t,
		cmd:      cmd,
		stdin:    stdinPipe,
		notify:   make(chan struct{}, 1),
		readDone: make(chan struct{}),
	}
	cmd.Stderr = &session.stderr

	if err := cmd.Start(); err != nil {
		_ = stdinPipe.Close()
		t.Fatal(err)
	}

	go func() {
		defer close(session.readDone)
		scanner := bufio.NewScanner(stdoutPipe)
		scanner.Buffer(make([]byte, 64*1024), 1024*1024)
		for scanner.Scan() {
			line := scanner.Text()
			var env coreEnvelope
			if unmarshalErr := json.Unmarshal([]byte(line), &env); unmarshalErr != nil {
				session.mu.Lock()
				session.scanErr = fmt.Errorf("non-JSON frame on stdout %q: %w", line, unmarshalErr)
				session.mu.Unlock()
				return
			}
			session.mu.Lock()
			session.rawLines = append(session.rawLines, line)
			session.envelopes = append(session.envelopes, env)
			session.mu.Unlock()
			select {
			case session.notify <- struct{}{}:
			default:
			}
		}
		if err := scanner.Err(); err != nil {
			session.mu.Lock()
			session.scanErr = err
			session.mu.Unlock()
		}
	}()

	t.Cleanup(func() {
		if session.waited {
			return
		}
		if !session.stdinClosed {
			session.stdinClosed = true
			_ = session.stdin.Close()
		}
		if session.cmd.Process != nil {
			_ = session.cmd.Process.Kill()
		}
		<-session.readDone
		_ = session.cmd.Wait()
	})

	return session
}

func (s *coreSession) send(id, operation, streamID string, params any) {
	s.t.Helper()
	payload := map[string]any{
		"version":   1,
		"id":        id,
		"operation": operation,
	}
	if streamID != "" {
		payload["streamID"] = streamID
	}
	if params != nil {
		payload["params"] = params
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		s.t.Fatal(err)
	}
	if _, err := s.stdin.Write(append(encoded, '\n')); err != nil {
		s.t.Fatalf("write request %q (%s): %v (stderr: %s)", id, operation, err, s.stderr.String())
	}
}

func (s *coreSession) waitUntil(desc string, pred func([]coreEnvelope) bool) []coreEnvelope {
	s.t.Helper()
	deadline := time.After(20 * time.Second)
	for {
		s.mu.Lock()
		snapshot := append([]coreEnvelope(nil), s.envelopes...)
		s.mu.Unlock()
		if pred(snapshot) {
			return snapshot
		}
		select {
		case <-s.notify:
		case <-s.readDone:
			s.mu.Lock()
			snapshot = append([]coreEnvelope(nil), s.envelopes...)
			scanErr := s.scanErr
			s.mu.Unlock()
			if pred(snapshot) {
				return snapshot
			}
			s.t.Fatalf("k9k-core closed stdout while waiting for %s (scanErr=%v, envelopes=%+v, stderr=%s)", desc, scanErr, snapshot, s.stderr.String())
		case <-deadline:
			s.t.Fatalf("timed out waiting for %s (envelopes=%+v, stderr=%s)", desc, snapshot, s.stderr.String())
		}
	}
}

func (s *coreSession) waitForResponse(id string) coreEnvelope {
	s.t.Helper()
	envelopes := s.waitUntil("response "+id, func(values []coreEnvelope) bool {
		for _, env := range values {
			if env.Type == "response" && env.ID == id {
				return true
			}
		}
		return false
	})
	for _, env := range envelopes {
		if env.Type == "response" && env.ID == id {
			return env
		}
	}
	s.t.Fatalf("response %q disappeared", id)
	return coreEnvelope{}
}

func (s *coreSession) closeAndWait() ([]coreEnvelope, string) {
	s.t.Helper()
	if !s.stdinClosed {
		s.stdinClosed = true
		if err := s.stdin.Close(); err != nil {
			s.t.Fatalf("close k9k-core stdin: %v", err)
		}
	}
	select {
	case <-s.readDone:
	case <-time.After(20 * time.Second):
		s.t.Fatalf("k9k-core did not close stdout after stdin closed (stderr: %s)", s.stderr.String())
	}
	waitDone := make(chan error, 1)
	go func() { waitDone <- s.cmd.Wait() }()
	select {
	case err := <-waitDone:
		s.waited = true
		if err != nil {
			s.t.Fatalf("k9k-core exited with %v (stderr: %s)", err, s.stderr.String())
		}
	case <-time.After(20 * time.Second):
		if s.cmd.Process != nil {
			_ = s.cmd.Process.Kill()
		}
		<-waitDone
		s.waited = true
		s.t.Fatalf("k9k-core did not exit after stdin closed (stderr: %s)", s.stderr.String())
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.scanErr != nil {
		s.t.Fatalf("stdout scan error: %v (stderr: %s)", s.scanErr, s.stderr.String())
	}
	return append([]coreEnvelope(nil), s.envelopes...), strings.Join(s.rawLines, "\n")
}

func writeFixtureKubeconfig(t *testing.T, serverURL string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fixture-kubeconfig.yaml")
	content := fmt.Sprintf(`apiVersion: v1
kind: Config
current-context: restricted
clusters:
  - name: local-fake
    cluster:
      server: %s
      insecure-skip-tls-verify: true
users:
  - name: restricted-user
    user:
      token: restricted-fixture-token
  - name: admin-user
    user:
      token: admin-fixture-token
contexts:
  - name: restricted
    context:
      cluster: local-fake
      user: restricted-user
      namespace: team-a
  - name: admin
    context:
      cluster: local-fake
      user: admin-user
      namespace: team-a
`, serverURL)
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func writeFakeKubeStatus(w http.ResponseWriter, code int, reason, message, group, kind, name string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	payload := map[string]any{
		"kind":       "Status",
		"apiVersion": "v1",
		"status":     "Failure",
		"message":    message,
		"reason":     reason,
		"code":       code,
	}
	if group != "" || kind != "" || name != "" {
		payload["details"] = map[string]any{"group": group, "kind": kind, "name": name}
	}
	_ = json.NewEncoder(w).Encode(payload)
}

func TestCoreFixtureLogStreamingReattachAndRBACRecovery(t *testing.T) {
	serverShutdown := make(chan struct{})
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get("Authorization")
		if r.URL.Path != "/api/v1/namespaces/team-a/pods/web-0/log" {
			writeFakeKubeStatus(w, http.StatusNotFound, "NotFound", "unexpected path "+r.URL.Path, "", "", "")
			return
		}
		if auth == "Bearer restricted-fixture-token" {
			writeFakeKubeStatus(w, http.StatusForbidden, "Forbidden",
				`pods "web-0" is forbidden: User "restricted" cannot get resource "pods/log" in API group "" in the namespace "team-a"`,
				"", "pods", "web-0")
			return
		}
		if auth != "Bearer admin-fixture-token" {
			writeFakeKubeStatus(w, http.StatusUnauthorized, "Unauthorized", "unexpected token", "", "", "")
			return
		}
		if r.URL.Query().Get("previous") == "true" {
			writeFakeKubeStatus(w, http.StatusBadRequest, "BadRequest",
				`previous terminated container "web" in pod "web-0" not found`,
				"", "pods", "web-0")
			return
		}
		w.Header().Set("Content-Type", "text/plain")
		w.WriteHeader(http.StatusOK)
		if r.URL.Query().Get("follow") == "true" {
			_, _ = io.WriteString(w, "2026-12-16T00:00:01Z boot ready\n2026-12-16T00:00:02Z serving traffic\n")
			if flusher, ok := w.(http.Flusher); ok {
				flusher.Flush()
			}
			select {
			case <-r.Context().Done():
			case <-serverShutdown:
			}
			return
		}
		_, _ = io.WriteString(w, "2026-12-16T00:00:03Z reattached line 1\n2026-12-16T00:00:04Z reattached line 2\n")
	}))
	defer server.Close()
	defer close(serverShutdown)

	kubeconfigPath := writeFixtureKubeconfig(t, server.URL)
	session := startCoreSession(t)

	// 1. Load synthetic kubeconfig pointing to local loopback fake K8s API.
	session.send("reload", "kubeconfig.reload", "", map[string]any{"path": kubeconfigPath})
	reloadResp := session.waitForResponse("reload")
	if reloadResp.Error != nil {
		t.Fatalf("kubeconfig.reload error = %+v", reloadResp.Error)
	}

	// 2. Restricted persona receives structured 403 pods/log denial.
	session.send("logs-denied", "logs.open", "pod-logs", map[string]any{
		"namespace": "team-a", "pod": "web-0", "container": "web", "follow": false, "timestamps": true,
	})
	deniedResp := session.waitForResponse("logs-denied")
	if deniedResp.Error == nil || deniedResp.Error.Code != "kubernetes_error" {
		t.Fatalf("logs-denied response = %+v, want kubernetes_error", deniedResp)
	}
	if deniedResp.Error.Details["category"] != "forbidden" ||
		deniedResp.Error.Details["verb"] != "get" ||
		deniedResp.Error.Details["resource"] != "pods" ||
		deniedResp.Error.Details["subresource"] != "log" ||
		deniedResp.Error.Details["namespace"] != "team-a" ||
		deniedResp.Error.Details["name"] != "web-0" {
		t.Fatalf("logs-denied details = %#v", deniedResp.Error.Details)
	}

	// 3. Switch to admin persona and verify previous-container missing recovery error.
	session.send("select-admin", "context.select", "", map[string]any{"name": "admin"})
	if resp := session.waitForResponse("select-admin"); resp.Error != nil {
		t.Fatalf("context.select admin error = %+v", resp.Error)
	}
	session.send("logs-prev", "logs.open", "pod-logs", map[string]any{
		"namespace": "team-a", "pod": "web-0", "container": "web", "previous": true, "follow": false,
	})
	prevResp := session.waitForResponse("logs-prev")
	if prevResp.Error == nil || prevResp.Error.Details["category"] != "bad_request" || !strings.Contains(prevResp.Error.Message, "previous terminated container") {
		t.Fatalf("logs-prev response = %+v, want bad_request previous terminated container", prevResp)
	}

	// 4. Open live following stream, receive fixture lines, then cancel cleanly.
	session.send("logs-follow", "logs.open", "pod-logs", map[string]any{
		"namespace": "team-a", "pod": "web-0", "container": "web", "follow": true, "timestamps": true,
	})
	if resp := session.waitForResponse("logs-follow"); resp.Error != nil {
		t.Fatalf("logs-follow error = %+v", resp.Error)
	}
	session.waitUntil("2 follow log lines", func(values []coreEnvelope) bool {
		count := 0
		for _, env := range values {
			if env.StreamID == "pod-logs" && env.Type == "logs.data" {
				count++
			}
		}
		return count >= 2
	})

	session.send("cancel-follow", "stream.cancel", "pod-logs", nil)
	if resp := session.waitForResponse("cancel-follow"); resp.Error != nil {
		t.Fatalf("stream.cancel error = %+v", resp.Error)
	}
	session.waitUntil("follow logs.closed", func(values []coreEnvelope) bool {
		for _, env := range values {
			if env.StreamID == "pod-logs" && env.Type == "logs.closed" {
				return true
			}
		}
		return false
	})

	// 5. Reattach immediately with the same streamID and receive fixture snapshot.
	session.send("logs-reattach", "logs.open", "pod-logs", map[string]any{
		"namespace": "team-a", "pod": "web-0", "container": "web", "follow": false, "timestamps": true,
	})
	if resp := session.waitForResponse("logs-reattach"); resp.Error != nil {
		t.Fatalf("logs-reattach error = %+v", resp.Error)
	}
	session.waitUntil("reattached log lines and completion", func(values []coreEnvelope) bool {
		dataCount := 0
		closedCount := 0
		for _, env := range values {
			if env.StreamID == "pod-logs" && env.Type == "logs.data" {
				dataCount++
			}
			if env.StreamID == "pod-logs" && env.Type == "logs.closed" {
				closedCount++
			}
		}
		return dataCount >= 4 && closedCount >= 2
	})

	envelopes, rawStdout := session.closeAndWait()
	if strings.Contains(rawStdout, "restricted-fixture-token") || strings.Contains(rawStdout, "admin-fixture-token") {
		t.Fatalf("k9k-core stdout leaked bearer tokens: %s", rawStdout)
	}

	var lines []string
	var reasons []string
	for _, env := range envelopes {
		if env.StreamID != "pod-logs" {
			continue
		}
		switch env.Type {
		case "logs.data":
			var data struct {
				Line string `json:"line"`
			}
			if err := json.Unmarshal(env.Result, &data); err != nil {
				t.Fatalf("decode logs.data: %v", err)
			}
			lines = append(lines, data.Line)
		case "logs.error":
			t.Fatalf("unexpected logs.error during normal follow/cancel/reattach flow: %+v", env)
		case "logs.closed":
			var closed struct {
				Reason string `json:"reason"`
			}
			if err := json.Unmarshal(env.Result, &closed); err != nil {
				t.Fatalf("decode logs.closed: %v", err)
			}
			reasons = append(reasons, closed.Reason)
		}
	}
	if len(lines) != 4 || lines[0] != "2026-12-16T00:00:01Z boot ready" || lines[3] != "2026-12-16T00:00:04Z reattached line 2" {
		t.Fatalf("streamed lines = %#v", lines)
	}
	if len(reasons) != 2 || reasons[0] != "cancelled" || reasons[1] != "completed" {
		t.Fatalf("close reasons = %#v, want [cancelled completed]", reasons)
	}
}

func TestCoreFixtureRolloutHistoryAndReadOnlyRollbackGuard(t *testing.T) {
	var putCount atomic.Int32
	var sawRollbackImage atomic.Bool

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get("Authorization")
		isRestricted := auth == "Bearer restricted-fixture-token"
		w.Header().Set("Content-Type", "application/json")

		switch {
		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/deployments/web" && r.Method == http.MethodGet:
			_, _ = io.WriteString(w, `{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"team-a","uid":"dep-uid-1","creationTimestamp":"2026-12-16T00:00:00Z","annotations":{"deployment.kubernetes.io/revision":"2"}},"spec":{"replicas":2,"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.27"}]}}}}`)

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/deployments/web" && r.Method == http.MethodPut:
			putCount.Add(1)
			body, _ := io.ReadAll(r.Body)
			if bytes.Contains(body, []byte("nginx:1.26")) {
				sawRollbackImage.Store(true)
			}
			_, _ = io.WriteString(w, `{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"team-a","uid":"dep-uid-1","annotations":{"deployment.kubernetes.io/revision":"3"}},"spec":{"replicas":2,"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.26"}]}}}}`)

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/replicasets" && r.Method == http.MethodGet:
			if isRestricted {
				writeFakeKubeStatus(w, http.StatusForbidden, "Forbidden",
					`replicasets.apps is forbidden: User "restricted" cannot list resource "replicasets" in API group "apps" in the namespace "team-a"`,
					"apps", "replicasets", "")
				return
			}
			_, _ = io.WriteString(w, `{"apiVersion":"apps/v1","kind":"ReplicaSetList","items":[{"metadata":{"name":"web-rev2","namespace":"team-a","uid":"rs-uid-2","creationTimestamp":"2026-12-16T00:05:00Z","annotations":{"deployment.kubernetes.io/revision":"2"},"ownerReferences":[{"apiVersion":"apps/v1","kind":"Deployment","name":"web","uid":"dep-uid-1","controller":true}]},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.27"}]}}},"status":{"replicas":2}},{"metadata":{"name":"web-rev1","namespace":"team-a","uid":"rs-uid-1","creationTimestamp":"2026-12-16T00:00:00Z","annotations":{"deployment.kubernetes.io/revision":"1"},"ownerReferences":[{"apiVersion":"apps/v1","kind":"Deployment","name":"web","uid":"dep-uid-1","controller":true}]},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.26"}]}}},"status":{"replicas":0}}]}`)

		case r.URL.Path == "/apis/apps/v1/namespaces/team-a/replicasets/web-rev1" && r.Method == http.MethodGet:
			_, _ = io.WriteString(w, `{"apiVersion":"apps/v1","kind":"ReplicaSet","metadata":{"name":"web-rev1","namespace":"team-a","uid":"rs-uid-1","creationTimestamp":"2026-12-16T00:00:00Z","annotations":{"deployment.kubernetes.io/revision":"1"},"ownerReferences":[{"apiVersion":"apps/v1","kind":"Deployment","name":"web","uid":"dep-uid-1","controller":true}]},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"nginx:1.26"}]}}},"status":{"replicas":0}}`)

		default:
			writeFakeKubeStatus(w, http.StatusNotFound, "NotFound", "unexpected path "+r.Method+" "+r.URL.Path, "", "", "")
		}
	}))
	defer server.Close()

	kubeconfigPath := writeFixtureKubeconfig(t, server.URL)
	session := startCoreSession(t)

	// 1. Load synthetic kubeconfig and enable Read-only Mode.
	session.send("reload", "kubeconfig.reload", "", map[string]any{"path": kubeconfigPath})
	if resp := session.waitForResponse("reload"); resp.Error != nil {
		t.Fatalf("kubeconfig.reload error = %+v", resp.Error)
	}
	session.send("ro-on", "policy.readOnly", "", map[string]any{"enabled": true})
	if resp := session.waitForResponse("ro-on"); resp.Error != nil {
		t.Fatalf("policy.readOnly on error = %+v", resp.Error)
	}

	// 2. Restricted persona sees structured 403 on list replicasets for rollout history.
	session.send("rollout-denied", "rollout.history", "", map[string]any{
		"group": "apps", "version": "v1", "resource": "deployments",
		"namespace": "team-a", "name": "web", "expectedUID": "dep-uid-1",
	})
	deniedResp := session.waitForResponse("rollout-denied")
	if deniedResp.Error == nil || deniedResp.Error.Code != "kubernetes_error" {
		t.Fatalf("rollout-denied = %+v, want kubernetes_error", deniedResp)
	}
	if deniedResp.Error.Details["category"] != "forbidden" ||
		deniedResp.Error.Details["verb"] != "list" ||
		deniedResp.Error.Details["resource"] != "replicasets" {
		t.Fatalf("rollout-denied details = %#v", deniedResp.Error.Details)
	}

	// 3. Switch to admin while still in Read-only Mode and inspect rollout history.
	session.send("select-admin", "context.select", "", map[string]any{"name": "admin"})
	if resp := session.waitForResponse("select-admin"); resp.Error != nil {
		t.Fatalf("context.select admin in read-only mode failed: %+v", resp.Error)
	}
	session.send("rollout-ok", "rollout.history", "", map[string]any{
		"group": "apps", "version": "v1", "resource": "deployments",
		"namespace": "team-a", "name": "web", "expectedUID": "dep-uid-1",
	})
	historyResp := session.waitForResponse("rollout-ok")
	if historyResp.Error != nil {
		t.Fatalf("rollout.history error = %+v", historyResp.Error)
	}
	var history struct {
		WorkloadKind    string `json:"workloadKind"`
		WorkloadName    string `json:"workloadName"`
		CurrentRevision string `json:"currentRevision"`
		Revisions       []struct {
			Name             string `json:"name"`
			Revision         string `json:"revision"`
			Status           string `json:"status"`
			Active           bool   `json:"active"`
			RollbackEligible bool   `json:"rollbackEligible"`
		} `json:"revisions"`
	}
	if err := json.Unmarshal(historyResp.Result, &history); err != nil {
		t.Fatalf("decode rollout.history result: %v", err)
	}
	if history.WorkloadKind != "Deployment" || history.WorkloadName != "web" || history.CurrentRevision != "2" || len(history.Revisions) != 2 {
		t.Fatalf("rollout history = %+v", history)
	}
	if history.Revisions[0].Name != "web-rev2" || !history.Revisions[0].Active || history.Revisions[0].RollbackEligible {
		t.Fatalf("active revision = %+v", history.Revisions[0])
	}
	if history.Revisions[1].Name != "web-rev1" || history.Revisions[1].Active || !history.Revisions[1].RollbackEligible {
		t.Fatalf("inactive revision = %+v", history.Revisions[1])
	}

	// 4. Read-only guard blocks deployment.rollback BEFORE touching Kubernetes.
	session.send("rollback-ro", "deployment.rollback", "", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1", "confirm": true,
	})
	roResp := session.waitForResponse("rollback-ro")
	if roResp.Error == nil || roResp.Error.Code != "read_only" {
		t.Fatalf("read-only rollback = %+v, want read_only", roResp)
	}
	if got := putCount.Load(); got != 0 {
		t.Fatalf("read-only rollback reached API server %d times", got)
	}

	// 5. Disable Read-only Mode: unconfirmed rollback rejected, confirmed rollback succeeds.
	session.send("ro-off", "policy.readOnly", "", map[string]any{"enabled": false})
	if resp := session.waitForResponse("ro-off"); resp.Error != nil {
		t.Fatalf("policy.readOnly off error = %+v", resp.Error)
	}
	session.send("rollback-unconfirmed", "deployment.rollback", "", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1",
	})
	unconfirmedResp := session.waitForResponse("rollback-unconfirmed")
	if unconfirmedResp.Error == nil || unconfirmedResp.Error.Code != "confirmation_required" {
		t.Fatalf("unconfirmed rollback = %+v, want confirmation_required", unconfirmedResp)
	}
	if got := putCount.Load(); got != 0 {
		t.Fatalf("unconfirmed rollback reached API server %d times", got)
	}

	session.send("rollback-confirmed", "deployment.rollback", "", map[string]any{
		"namespace": "team-a", "replicaSet": "web-rev1", "expectedRSUID": "rs-uid-1", "confirm": true,
	})
	confirmedResp := session.waitForResponse("rollback-confirmed")
	if confirmedResp.Error != nil {
		t.Fatalf("confirmed rollback error = %+v", confirmedResp.Error)
	}
	var rollbackResult struct {
		Namespace  string `json:"namespace"`
		Deployment string `json:"deployment"`
		ReplicaSet string `json:"replicaSet"`
	}
	if err := json.Unmarshal(confirmedResp.Result, &rollbackResult); err != nil {
		t.Fatalf("decode rollback result: %v", err)
	}
	if rollbackResult.Namespace != "team-a" || rollbackResult.Deployment != "web" || rollbackResult.ReplicaSet != "web-rev1" {
		t.Fatalf("rollback result = %+v", rollbackResult)
	}
	if got := putCount.Load(); got != 1 {
		t.Fatalf("rollback PUT count = %d, want 1", got)
	}
	if !sawRollbackImage.Load() {
		t.Fatal("rollback Deployment PUT payload did not carry inactive ReplicaSet template image nginx:1.26")
	}

	_, rawStdout := session.closeAndWait()
	if strings.Contains(rawStdout, "restricted-fixture-token") || strings.Contains(rawStdout, "admin-fixture-token") {
		t.Fatalf("k9k-core stdout leaked bearer tokens: %s", rawStdout)
	}
}
