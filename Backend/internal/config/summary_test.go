package config

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

func TestLoadSummaryTreatsMissingFilesAsEmptyConfiguration(t *testing.T) {
	directory := t.TempDir()
	summary, err := LoadSummary(directory)
	if err != nil {
		t.Fatal(err)
	}
	if summary.Directory != directory {
		t.Errorf("directory = %q, want %q", summary.Directory, directory)
	}
	if len(summary.Aliases) != 0 || len(summary.Hotkeys) != 0 || len(summary.Plugins) != 0 || len(summary.Views) != 0 || len(summary.Jumps) != 0 {
		t.Errorf("missing configuration = %#v", summary)
	}
	for name, status := range summary.Files {
		if status.Present || status.Error != "" {
			t.Errorf("%s status = %#v, want missing without error", name, status)
		}
	}
}

func TestLoadSummaryReturnsValidSiblingsWhenOneFileIsInvalid(t *testing.T) {
	directory := t.TempDir()
	writeConfigFile(t, directory, aliasesFile, "aliases:\n  po: v1/pods\n  dp: apps/v1/deployments\n")
	writeConfigFile(t, directory, hotkeysFile, "hotKeys:\n  logs:\n    shortCut: l\n    description: Logs\n    command: logs\n")
	writeConfigFile(t, directory, pluginsFile, "plugins:\n  restart:\n    scopes: [deploy]\n    shortCut: shift-r\n    description: Restart\n    command: kubectl rollout restart deployment $NAME\n")
	writeConfigFile(t, directory, viewsFile, "views: [\n")
	writeConfigFile(t, directory, jumpsFile, "jumps:\n  v1/pods:\n    targetGVR: v1/events\n")

	summary, err := LoadSummary(directory)
	if err != nil {
		t.Fatal(err)
	}
	if got := summary.Aliases; len(got) != 2 || got[0].Name != "dp" || got[1].Name != "po" {
		t.Errorf("aliases = %#v", got)
	}
	if got := summary.Hotkeys; len(got) != 1 || got[0].Name != "logs" {
		t.Errorf("hotkeys = %#v", got)
	}
	if got := summary.Plugins; len(got) != 1 || got[0].Name != "restart" {
		t.Errorf("plugins = %#v", got)
	}
	if got := summary.Jumps; len(got) != 1 || got[0].SourceGVR != "v1/pods" || got[0].TargetGVR != "v1/events" {
		t.Errorf("jumps = %#v", got)
	}
	if got := summary.Files["views"]; !got.Present || got.Error == "" {
		t.Errorf("views status = %#v, want present parse error", got)
	}
}

func writeConfigFile(t *testing.T, directory, name, contents string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(directory, name), []byte(contents), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestSaveDocumentValidatesAndGuardsConcurrentEdits(t *testing.T) {
	directory := t.TempDir()
	document, err := LoadDocument(directory, "aliases")
	if err != nil || document.Exists {
		t.Fatalf("initial document = %#v, %v", document, err)
	}
	saved, err := SaveDocument(directory, "aliases", document.SHA256, "aliases:\n  po: pods\n")
	if err != nil || !saved.Exists {
		t.Fatalf("save = %#v, %v", saved, err)
	}
	if _, err := SaveDocument(directory, "aliases", document.SHA256, "aliases:\n  svc: services\n"); err == nil {
		t.Fatal("stale document save unexpectedly succeeded")
	}
	if _, err := SaveDocument(directory, "aliases", saved.SHA256, "aliases: [invalid"); err == nil {
		t.Fatal("invalid YAML save unexpectedly succeeded")
	}
}

// useOwnedAccountHome replaces the account-home lookup with a temporary
// directory the test owns, so no assertion depends on (or touches) the host
// account. It also points HOME at a separate isolated directory, mirroring the
// fixtures in CI and Scripts/*.sh.
func useOwnedAccountHome(t *testing.T) (accountHome, isolatedHome string) {
	t.Helper()
	accountHome = t.TempDir()
	isolatedHome = t.TempDir()
	accountHomeMu.Lock()
	previous := accountHomeDirectory
	accountHomeDirectory = func() (string, error) { return accountHome, nil }
	accountHomeMu.Unlock()
	t.Cleanup(func() {
		accountHomeMu.Lock()
		accountHomeDirectory = previous
		accountHomeMu.Unlock()
	})
	t.Setenv("HOME", isolatedHome)
	return accountHome, isolatedHome
}

func TestDefaultDirectoryRefusesPersonalConfigInDisposableOnlyMode(t *testing.T) {
	useOwnedAccountHome(t)
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")
	t.Setenv("K9S_CONFIG_DIR", t.TempDir())
	t.Setenv("XDG_CONFIG_HOME", "")

	if dir, err := DefaultDirectory(); err == nil {
		t.Fatalf("DefaultDirectory() under disposable-only without XDG_CONFIG_HOME = %q, want error", dir)
	}

	xdg := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", xdg)
	dir, err := DefaultDirectory()
	if err != nil {
		t.Fatalf("DefaultDirectory() with isolated XDG_CONFIG_HOME = %v", err)
	}
	want := filepath.Join(xdg, "k9s")
	if dir != want {
		t.Fatalf("DefaultDirectory() = %q, want %q", dir, want)
	}
}

func TestLoadSummaryFileErrorsRedactHomeDirectory(t *testing.T) {
	home := t.TempDir()
	directory := filepath.Join(home, ".config", "k9s")
	// A directory in place of aliases.yaml forces the read to fail.
	if err := os.MkdirAll(filepath.Join(directory, aliasesFile), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	t.Setenv("K9K_DISPOSABLE_ONLY", "")

	summary, err := LoadSummary(directory)
	if err != nil {
		t.Fatal(err)
	}
	got := summary.Files["aliases"].Error
	if got == "" || strings.Contains(got, home) || !strings.Contains(got, "~/.config/k9s/aliases.yaml") {
		t.Fatalf("aliases error = %q, want a ~ path without %q", got, home)
	}
}

func TestSaveDocumentConcurrentWritesOnlyOneWins(t *testing.T) {
	directory := t.TempDir()
	initial, err := LoadDocument(directory, "aliases")
	if err != nil {
		t.Fatal(err)
	}
	const writers = 8
	var successes atomic.Int32
	var wg sync.WaitGroup
	start := make(chan struct{})
	for i := 0; i < writers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			content := "aliases:\n  a" + string(rune('a'+idx)) + ": v1/pods\n"
			if _, err := SaveDocument(directory, "aliases", initial.SHA256, content); err == nil {
				successes.Add(1)
			}
		}(i)
	}
	close(start)
	wg.Wait()
	if got := successes.Load(); got != 1 {
		t.Fatalf("concurrent SaveDocument successes = %d, want exactly 1", got)
	}
}

func TestLoadSummaryLoadsPluginsDirectoryAndIgnoresRelativeXDG(t *testing.T) {
	directory := t.TempDir()
	pluginsDir := filepath.Join(directory, "plugins")
	if err := os.MkdirAll(pluginsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	writeConfigFile(t, pluginsDir, "extra.yaml", "shortCut: shift-e\ndescription: Extra plugin\nscopes: [po]\ncommand: echo\n")
	writeConfigFile(t, directory, pluginsFile, "plugins:\n  base:\n    shortCut: shift-b\n    description: Base plugin\n    scopes: [po]\n    command: echo\n")

	summary, err := LoadSummary("  " + directory + "  ")
	if err != nil {
		t.Fatal(err)
	}
	if len(summary.Plugins) != 2 || summary.Plugins[0].Name != "base" || summary.Plugins[1].Name != "extra" {
		t.Fatalf("plugins = %#v", summary.Plugins)
	}

	home := t.TempDir()
	t.Setenv("K9K_DISPOSABLE_ONLY", "")
	t.Setenv("K9S_CONFIG_DIR", "")
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "relative/xdg")
	dir, err := DefaultDirectory()
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(home, ".config", "k9s"); dir != want {
		t.Fatalf("DefaultDirectory() with relative XDG = %q, want %q", dir, want)
	}

	if _, err := LoadDocument(directory, "../evil"); err == nil {
		t.Fatal("invalid document name accepted")
	}
	if _, err := SaveDocument(directory, "aliases", initialSHA(t, directory), "aliases:\n  big: "+strings.Repeat("x", maxConfigFileBytes+1)+"\n"); err == nil {
		t.Fatal("oversized SaveDocument accepted")
	}
}

func initialSHA(t *testing.T, dir string) string {
	t.Helper()
	doc, err := LoadDocument(dir, "aliases")
	if err != nil {
		t.Fatal(err)
	}
	return doc.SHA256
}
