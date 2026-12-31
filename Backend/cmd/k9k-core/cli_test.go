package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const cliDecoyCanary = "k9k-cli-decoy-canary-secret-9021"

func cliTestEnv(t *testing.T, extra ...string) []string {
	t.Helper()
	inherited := os.Environ()
	env := make([]string, 0, len(inherited)+len(extra)+5)
	for _, entry := range inherited {
		key, _, _ := strings.Cut(entry, "=")
		if shouldStripCoreTestEnvKey(key) {
			continue
		}
		env = append(env, entry)
	}

	home := t.TempDir()
	kubeDir := filepath.Join(home, ".kube")
	if err := os.MkdirAll(kubeDir, 0o700); err != nil {
		t.Fatal(err)
	}
	// Plant an isolated decoy kubeconfig containing a canary secret to verify
	// CLI help/version/error paths never read or leak ~/.kube/config.
	decoyConfig := `apiVersion: v1
kind: Config
current-context: decoy-cli-context
clusters:
  - name: decoy-cluster
    cluster:
      server: https://127.0.0.1:1
users:
  - name: decoy-user
    user:
      token: ` + cliDecoyCanary + `
contexts:
  - name: decoy-cli-context
    context:
      cluster: decoy-cluster
      user: decoy-user
`
	if err := os.WriteFile(filepath.Join(kubeDir, "config"), []byte(decoyConfig), 0o600); err != nil {
		t.Fatal(err)
	}

	env = append(env,
		"K9K_CORE_TEST_RUN_MAIN=1",
		"HOME="+home,
		"XDG_CONFIG_HOME="+filepath.Join(home, ".config"),
		"KUBECONFIG=",
	)
	return append(env, extra...)
}

func runCoreCLIWithOpenStdin(t *testing.T, extraEnv []string, args ...string) (stdout, stderr string, exitCode int) {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, args...)
	cmd.Env = cliTestEnv(t, extraEnv...)

	// Keep stdin open (no EOF) so any regression that blocks waiting on stdin
	// trips the deadline instead of passing accidentally.
	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer stdinPipe.Close()
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	if err := cmd.Start(); err != nil {
		_ = stdinPipe.Close()
		t.Fatal(err)
	}

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	var waitErr error
	select {
	case waitErr = <-done:
	case <-time.After(10 * time.Second):
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		<-done
		t.Fatalf("k9k-core %v blocked waiting on open stdin", args)
	}

	stdout = outBuf.String()
	stderr = errBuf.String()
	if strings.Contains(stdout, cliDecoyCanary) || strings.Contains(stderr, cliDecoyCanary) {
		t.Fatalf("k9k-core %v leaked decoy kubeconfig canary in output", args)
	}

	if waitErr == nil {
		return stdout, stderr, 0
	}
	var exitErr *exec.ExitError
	if errors.As(waitErr, &exitErr) {
		return stdout, stderr, exitErr.ExitCode()
	}
	t.Fatalf("k9k-core %v failed unexpectedly: %v", args, waitErr)
	return "", "", -1
}

func runCoreCLIWithStdin(t *testing.T, extraEnv []string, stdin string, args ...string) (stdout, stderr string, err error) {
	t.Helper()
	exe, exeErr := os.Executable()
	if exeErr != nil {
		t.Fatal(exeErr)
	}
	cmd := exec.Command(exe, args...)
	cmd.Env = cliTestEnv(t, extraEnv...)
	cmd.Stdin = strings.NewReader(stdin)

	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	if startErr := cmd.Start(); startErr != nil {
		t.Fatal(startErr)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	select {
	case err = <-done:
	case <-time.After(20 * time.Second):
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		<-done
		t.Fatalf("k9k-core %v did not exit after stdin closed", args)
	}

	stdout = outBuf.String()
	stderr = errBuf.String()
	if strings.Contains(stdout, cliDecoyCanary) || strings.Contains(stderr, cliDecoyCanary) {
		t.Fatalf("k9k-core %v leaked decoy kubeconfig canary in output", args)
	}
	return stdout, stderr, err
}

func TestCLIDispatch(t *testing.T) {
	t.Run("no args invokes serve", func(t *testing.T) {
		var outBuf, errBuf bytes.Buffer
		called := false
		code := run(nil, &outBuf, &errBuf, func() int {
			called = true
			return 0
		})
		if !called || code != 0 || outBuf.Len() != 0 || errBuf.Len() != 0 {
			t.Fatalf("got called=%v code=%d stdout=%q stderr=%q", called, code, outBuf.String(), errBuf.String())
		}
	})

	t.Run("serve subcommand invokes serve and propagates exit status", func(t *testing.T) {
		var outBuf, errBuf bytes.Buffer
		called := false
		code := run([]string{"serve"}, &outBuf, &errBuf, func() int {
			called = true
			return 1
		})
		if !called || code != 1 || outBuf.Len() != 0 || errBuf.Len() != 0 {
			t.Fatalf("got called=%v code=%d stdout=%q stderr=%q", called, code, outBuf.String(), errBuf.String())
		}
	})

	for _, args := range [][]string{{"-h"}, {"--help"}, {"serve", "-h"}, {"serve", "--help"}} {
		t.Run("help "+strings.Join(args, " "), func(t *testing.T) {
			var outBuf, errBuf bytes.Buffer
			called := false
			code := run(args, &outBuf, &errBuf, func() int {
				called = true
				return 0
			})
			if called {
				t.Fatalf("help %v must not invoke serve", args)
			}
			if code != 0 {
				t.Fatalf("help %v exit code = %d, want 0", args, code)
			}
			if errBuf.Len() != 0 {
				t.Fatalf("help %v wrote unexpected stderr: %q", args, errBuf.String())
			}
			stdout := outBuf.String()
			for _, token := range []string{"Usage: k9k-core", "serve", "--help", "--version"} {
				if !strings.Contains(stdout, token) {
					t.Fatalf("help %v stdout missing %q: %q", args, token, stdout)
				}
			}
		})
	}

	t.Run("version prints concise identity line", func(t *testing.T) {
		var outBuf, errBuf bytes.Buffer
		called := false
		code := run([]string{"--version"}, &outBuf, &errBuf, func() int {
			called = true
			return 0
		})
		if called {
			t.Fatal("--version must not invoke serve")
		}
		if code != 0 {
			t.Fatalf("--version exit code = %d, want 0", code)
		}
		if errBuf.Len() != 0 {
			t.Fatalf("--version wrote unexpected stderr: %q", errBuf.String())
		}
		stdout := outBuf.String()
		if !strings.HasPrefix(stdout, "k9k-core ") || !strings.Contains(stdout, "protocol v1") || strings.Count(stdout, "\n") != 1 {
			t.Fatalf("unexpected --version output: %q", stdout)
		}
	})

	invalidCases := [][]string{
		{"bogus"},
		{"--bogus"},
		{"-x"},
		{"--"},
		{""},
		{"serve", "--bogus"},
		{"serve", "extra"},
		{"serve", "-h", "extra"},
		{"serve", "--help", "extra"},
		{"--help", "extra"},
		{"--version", "extra"},
		{"--bogus", "--help"},
	}
	for _, args := range invalidCases {
		t.Run("invalid "+strings.Join(args, "_"), func(t *testing.T) {
			var outBuf, errBuf bytes.Buffer
			called := false
			code := run(args, &outBuf, &errBuf, func() int {
				called = true
				return 0
			})
			if called {
				t.Fatalf("invalid args %v must not invoke serve", args)
			}
			if code != 2 {
				t.Fatalf("invalid args %v exit code = %d, want 2", args, code)
			}
			if outBuf.Len() != 0 {
				t.Fatalf("invalid args %v must not write stdout, got %q", args, outBuf.String())
			}
			stderr := errBuf.String()
			if !strings.Contains(stderr, "k9k-core:") || !strings.Contains(stderr, "Usage: k9k-core") {
				t.Fatalf("invalid args %v stderr missing error/usage: %q", args, stderr)
			}
		})
	}

	t.Run("serve -h extra reports unexpected argument", func(t *testing.T) {
		var outBuf, errBuf bytes.Buffer
		code := run([]string{"serve", "-h", "extra"}, &outBuf, &errBuf, func() int { return 0 })
		if code != 2 || !strings.Contains(errBuf.String(), `unexpected argument "extra" after "-h"`) {
			t.Fatalf("code=%d stderr=%q", code, errBuf.String())
		}
	})

	t.Run("stdout write failure returns exit code 1", func(t *testing.T) {
		var errBuf bytes.Buffer
		code := run([]string{"--version"}, failingWriter{}, &errBuf, func() int { return 0 })
		if code != 1 || !strings.Contains(errBuf.String(), "write stdout") {
			t.Fatalf("code=%d stderr=%q", code, errBuf.String())
		}
	})
}

type failingWriter struct{}

func (failingWriter) Write([]byte) (int, error) { return 0, errors.New("broken pipe") }

func TestCLISubprocessHelpAndVersionDoNotBlockOnStdin(t *testing.T) {
	for _, args := range [][]string{{"-h"}, {"--help"}, {"serve", "-h"}, {"serve", "--help"}} {
		stdout, stderr, code := runCoreCLIWithOpenStdin(t, nil, args...)
		if code != 0 {
			t.Fatalf("k9k-core %v exit code = %d, want 0 (stderr=%q)", args, code, stderr)
		}
		if stderr != "" {
			t.Fatalf("k9k-core %v wrote unexpected stderr: %q", args, stderr)
		}
		if !strings.Contains(stdout, "Usage: k9k-core") || !strings.Contains(stdout, "--version") {
			t.Fatalf("k9k-core %v unexpected help stdout: %q", args, stdout)
		}
	}

	stdout, stderr, code := runCoreCLIWithOpenStdin(t, nil, "--version")
	if code != 0 {
		t.Fatalf("k9k-core --version exit code = %d, want 0 (stderr=%q)", code, stderr)
	}
	if stderr != "" {
		t.Fatalf("k9k-core --version wrote unexpected stderr: %q", stderr)
	}
	if !strings.HasPrefix(stdout, "k9k-core ") || !strings.Contains(stdout, "protocol v1") {
		t.Fatalf("k9k-core --version unexpected stdout: %q", stdout)
	}
}

func TestCLISubprocessRejectsUnknownArgsWithExitCode2(t *testing.T) {
	cases := [][]string{
		{"bogus"},
		{"--unknown"},
		{"-z"},
		{"serve", "--unknown"},
		{"serve", "extra"},
		{"--version", "extra"},
	}
	for _, args := range cases {
		stdout, stderr, code := runCoreCLIWithOpenStdin(t, nil, args...)
		if code != 2 {
			t.Fatalf("k9k-core %v exit code = %d, want 2 (stdout=%q stderr=%q)", args, code, stdout, stderr)
		}
		if stdout != "" {
			t.Fatalf("k9k-core %v wrote unexpected stdout: %q", args, stdout)
		}
		if !strings.Contains(stderr, "k9k-core:") || !strings.Contains(stderr, "Usage: k9k-core") {
			t.Fatalf("k9k-core %v stderr missing error/usage: %q", args, stderr)
		}
	}
}

func TestCLISubprocessServeAndNoArgsBackwardsCompatibility(t *testing.T) {
	ping := `{"version":1,"id":"cli-ping","operation":"health.ping"}` + "\n"
	for _, args := range [][]string{nil, {"serve"}} {
		stdout, stderr, err := runCoreCLIWithStdin(t, []string{"K9K_DISPOSABLE_ONLY=1"}, ping, args...)
		if err != nil {
			t.Fatalf("k9k-core %v failed: %v (stderr=%q)", args, err, stderr)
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
			t.Fatalf("k9k-core %v non-JSON stdout %q: %v", args, stdout, err)
		}
		if reply.ID != "cli-ping" || reply.Type != "response" || reply.Result.Status != "ok" {
			t.Fatalf("k9k-core %v unexpected ping reply: %+v", args, reply)
		}
	}
}
