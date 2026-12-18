package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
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

	resolvedTemp, _ := filepath.EvalSymlinks(isolatedHome)
	resolvedAccount, _ := filepath.EvalSymlinks(account.HomeDir)
	if strings.HasPrefix(resolvedTemp+"/", resolvedAccount+"/") {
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
	stdout, _, err := runCore(t, `{"version":1,"id":"a","operation":"health.ping"}`+"\n"+`{"version":1,"id":"b","operation":"health.ping"}`+"\n")
	if err != nil {
		t.Fatal(err)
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
