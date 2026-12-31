package config

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
)

const personalAliases = "aliases:\n  personal: v1/pods\n"

// seedPersonalConfig writes a sentinel aliases.yaml into the owned fake
// account home's ~/.config/k9s and returns its path.
func seedPersonalConfig(t *testing.T, accountHome string) string {
	t.Helper()
	directory := filepath.Join(accountHome, ".config", "k9s")
	if err := os.MkdirAll(directory, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(directory, aliasesFile)
	if err := os.WriteFile(path, []byte(personalAliases), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func assertPersonalUntouched(t *testing.T, path string) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != personalAliases {
		t.Fatalf("personal %s was modified: %q", path, data)
	}
}

func TestDisposableRejectsInheritedXDGConfigHomeInsideAccountHome(t *testing.T) {
	accountHome, _ := useOwnedAccountHome(t)
	personal := seedPersonalConfig(t, accountHome)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	outside := t.TempDir()
	linkToConfig := filepath.Join(outside, "config-link")
	if err := os.Symlink(filepath.Join(accountHome, ".config"), linkToConfig); err != nil {
		t.Fatal(err)
	}
	linkedK9sParent := filepath.Join(outside, "xdg")
	if err := os.MkdirAll(linkedK9sParent, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(accountHome, ".config", "k9s"), filepath.Join(linkedK9sParent, "k9s")); err != nil {
		t.Fatal(err)
	}

	separator := string(filepath.Separator)
	danglingParent := filepath.Join(outside, "dangling")
	if err := os.MkdirAll(danglingParent, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(accountHome, ".config", "not-created", "k9s"), filepath.Join(danglingParent, "k9s")); err != nil {
		t.Fatal(err)
	}

	cases := [][2]string{
		{"dangling k9s symlink into home", danglingParent},
		{"real ~/.config", filepath.Join(accountHome, ".config")},
		{"account home itself", accountHome},
		{"unclean path into home", accountHome + separator + "." + separator + "x" + separator + ".." + separator + ".config" + separator},
		{"symlinked XDG root", linkToConfig},
		{"symlinked k9s directory", linkedK9sParent},
		{"relative XDG_CONFIG_HOME", "relative/config"},
		{"not-yet-created under home", filepath.Join(accountHome, "new", "config")},
	}
	for _, testCase := range cases {
		xdg := testCase[1]
		t.Run(testCase[0], func(t *testing.T) {
			t.Setenv("XDG_CONFIG_HOME", xdg)
			if dir, err := DefaultDirectory(); err == nil {
				t.Fatalf("DefaultDirectory() = %q, want refusal", dir)
			}
			if summary, err := LoadSummary(""); err == nil {
				t.Fatalf("LoadSummary(\"\") = %#v, want refusal", summary)
			}
			if document, err := LoadDocument("", "aliases"); err == nil {
				t.Fatalf("LoadDocument(\"\") = %#v, want refusal", document)
			}
			if _, err := SaveDocument("", "aliases", document("aliases", "", true, []byte(personalAliases)).SHA256, "aliases:\n  hijack: v1/pods\n"); err == nil {
				t.Fatal("SaveDocument(\"\") unexpectedly succeeded")
			}
			assertPersonalUntouched(t, personal)
		})
	}
}

func TestDisposableRejectsExplicitDirectoryAndFileSymlinksIntoAccountHome(t *testing.T) {
	accountHome, _ := useOwnedAccountHome(t)
	personal := seedPersonalConfig(t, accountHome)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	if _, err := LoadSummary(filepath.Dir(personal)); err == nil {
		t.Fatal("LoadSummary(personal directory) unexpectedly succeeded")
	}
	if _, err := LoadDocument(filepath.Dir(personal), "aliases"); err == nil {
		t.Fatal("LoadDocument(personal directory) unexpectedly succeeded")
	}

	isolated := t.TempDir()
	if err := os.Symlink(personal, filepath.Join(isolated, aliasesFile)); err != nil {
		t.Fatal(err)
	}
	summary, err := LoadSummary(isolated)
	if err != nil {
		t.Fatal(err)
	}
	if status := summary.Files["aliases"]; status.Present || status.Error == "" {
		t.Fatalf("aliases status = %#v, want refused without reading", status)
	}
	if len(summary.Aliases) != 0 {
		t.Fatalf("personal aliases leaked through file symlink: %#v", summary.Aliases)
	}
	if _, err := LoadDocument(isolated, "aliases"); err == nil {
		t.Fatal("LoadDocument through file symlink unexpectedly succeeded")
	}
	if _, err := SaveDocument(isolated, "aliases", document("aliases", "", true, []byte(personalAliases)).SHA256, "aliases:\n  hijack: v1/pods\n"); err == nil {
		t.Fatal("SaveDocument through file symlink unexpectedly succeeded")
	}
	assertPersonalUntouched(t, personal)
}

func TestDisposableAllowsIsolatedFixtureLayoutReadAndWrite(t *testing.T) {
	// Mirrors CI/Scripts: HOME=$iso, XDG_CONFIG_HOME=$iso/.config.
	_, isolatedHome := useOwnedAccountHome(t)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")
	xdg := filepath.Join(isolatedHome, ".config")
	t.Setenv("XDG_CONFIG_HOME", xdg)

	dir, err := DefaultDirectory()
	if err != nil {
		t.Fatalf("DefaultDirectory() with isolated fixture = %v", err)
	}
	if want := filepath.Join(xdg, "k9s"); dir != want {
		t.Fatalf("DefaultDirectory() = %q, want %q", dir, want)
	}
	initial, err := LoadDocument("", "aliases")
	if err != nil || initial.Exists {
		t.Fatalf("initial document = %#v, %v", initial, err)
	}
	if _, err := SaveDocument("", "aliases", initial.SHA256, "aliases:\n  po: v1/pods\n"); err != nil {
		t.Fatalf("SaveDocument in isolated fixture = %v", err)
	}
	summary, err := LoadSummary("")
	if err != nil {
		t.Fatal(err)
	}
	if len(summary.Aliases) != 1 || summary.Aliases[0].Name != "po" {
		t.Fatalf("aliases = %#v", summary.Aliases)
	}
}

func TestOrdinaryModeStillFollowsXDGConfigHomeInsideAccountHome(t *testing.T) {
	accountHome, _ := useOwnedAccountHome(t)
	personal := seedPersonalConfig(t, accountHome)
	t.Setenv("K9K_DISPOSABLE_ONLY", "")
	t.Setenv("K9S_CONFIG_DIR", "")
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(accountHome, ".config"))

	dir, err := DefaultDirectory()
	if err != nil {
		t.Fatal(err)
	}
	if dir != filepath.Dir(personal) {
		t.Fatalf("DefaultDirectory() = %q, want %q", dir, filepath.Dir(personal))
	}
	summary, err := LoadSummary("")
	if err != nil {
		t.Fatal(err)
	}
	if len(summary.Aliases) != 1 || summary.Aliases[0].Name != "personal" {
		t.Fatalf("ordinary-mode aliases = %#v", summary.Aliases)
	}
}

func TestDisposableFailsClosedWhenAccountHomeUnknown(t *testing.T) {
	accountHomeMu.Lock()
	previous := accountHomeDirectory
	accountHomeDirectory = func() (string, error) { return "", os.ErrNotExist }
	accountHomeMu.Unlock()
	t.Cleanup(func() {
		accountHomeMu.Lock()
		accountHomeDirectory = previous
		accountHomeMu.Unlock()
	})
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())

	if dir, err := DefaultDirectory(); err == nil {
		t.Fatalf("DefaultDirectory() = %q, want refusal when account home is unknown", dir)
	}
}

func TestDisposableGuardsLoadHelpersSymlinkLoopsAndNonRegularFiles(t *testing.T) {
	accountHome, isolatedHome := useOwnedAccountHome(t)
	personal := seedPersonalConfig(t, accountHome)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")

	// Direct Load* helpers must refuse personal paths in disposable-only mode.
	if _, err := LoadAliases(personal); err == nil {
		t.Fatal("LoadAliases(personal) unexpectedly succeeded")
	}
	if _, err := LoadHotkeys(filepath.Join(filepath.Dir(personal), hotkeysFile)); err == nil {
		t.Fatal("LoadHotkeys(personal) unexpectedly succeeded")
	}
	if _, err := LoadPlugins(filepath.Join(filepath.Dir(personal), pluginsFile)); err == nil {
		t.Fatal("LoadPlugins(personal) unexpectedly succeeded")
	}
	if _, err := LoadViews(filepath.Join(filepath.Dir(personal), viewsFile)); err == nil {
		t.Fatal("LoadViews(personal) unexpectedly succeeded")
	}
	if _, err := LoadJumps(filepath.Join(filepath.Dir(personal), jumpsFile)); err == nil {
		t.Fatal("LoadJumps(personal) unexpectedly succeeded")
	}
	if _, err := SaveDocument(filepath.Dir(personal), "aliases", document("aliases", "", true, []byte(personalAliases)).SHA256, "aliases:\n  hijack: v1/pods\n"); err == nil {
		t.Fatal("SaveDocument(personal dir) unexpectedly succeeded")
	}

	// Symlink loop must fail closed.
	loopA := filepath.Join(isolatedHome, "loop-a")
	loopB := filepath.Join(isolatedHome, "loop-b")
	if err := os.Symlink(loopB, loopA); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(loopA, loopB); err != nil {
		t.Fatal(err)
	}
	if err := checkDisposablePath(loopA); err == nil {
		t.Fatal("symlink loop must fail closed")
	}

	// Dangling symlink using ".." after a symlink into account home.
	sub := filepath.Join(accountHome, ".config", "k9s")
	linkToSub := filepath.Join(isolatedHome, "sub-link")
	if err := os.Symlink(sub, linkToSub); err != nil {
		t.Fatal(err)
	}
	danglingDotDot := filepath.Join(isolatedHome, "dangling-dotdot.yaml")
	if err := os.Symlink(linkToSub+"/../new-k9s/aliases.yaml", danglingDotDot); err != nil {
		t.Fatal(err)
	}
	if err := checkDisposablePath(danglingDotDot); err == nil {
		t.Fatal("dangling symlink with .. across account-home symlink must be refused")
	}

	// Relative path refused.
	if err := checkDisposablePath("relative/aliases.yaml"); err == nil {
		t.Fatal("relative path must be refused in disposable-only mode")
	}

	// Oversized file and FIFO rejected without hanging/OOM.
	oversizedDir := t.TempDir()
	oversized := filepath.Join(oversizedDir, aliasesFile)
	if err := os.WriteFile(oversized, []byte("aliases:\n  x: \""+strings.Repeat("a", maxConfigFileBytes+10)+"\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadDocument(oversizedDir, "aliases"); err == nil {
		t.Fatal("oversized LoadDocument unexpectedly succeeded")
	}

	if runtime.GOOS != "windows" {
		fifoDir := t.TempDir()
		fifoPath := filepath.Join(fifoDir, aliasesFile)
		if err := syscall.Mkfifo(fifoPath, 0o600); err == nil {
			if _, err := LoadDocument(fifoDir, "aliases"); err == nil {
				t.Fatal("FIFO LoadDocument unexpectedly succeeded")
			}
		}
	}

	// Truthy disposable env spellings ("true", "yes") must also enforce isolation.
	for _, spelling := range []string{"true", "yes"} {
		t.Setenv("K9K_DISPOSABLE_ONLY", spelling)
		if _, err := LoadAliases(personal); err == nil {
			t.Fatalf("LoadAliases(personal) succeeded with K9K_DISPOSABLE_ONLY=%q", spelling)
		}
	}

	// Darwin APFS firmlink check when accountHome is under /Users/.
	if runtime.GOOS == "darwin" && strings.HasPrefix(accountHome, "/Users/") {
		firmlinkPath := "/System/Volumes/Data" + personal
		if err := checkDisposablePath(firmlinkPath); err == nil {
			t.Fatalf("firmlink path %q bypassed disposable check", firmlinkPath)
		}
	}
}
