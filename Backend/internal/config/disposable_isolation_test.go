package config

import (
	"os"
	"path/filepath"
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
			if _, err := SaveDocument("", "aliases", document(aliasesFile, "", true, []byte(personalAliases)).SHA256, "aliases:\n  hijack: v1/pods\n"); err == nil {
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
	if _, err := SaveDocument(isolated, "aliases", document(aliasesFile, "", true, []byte(personalAliases)).SHA256, "aliases:\n  hijack: v1/pods\n"); err == nil {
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
	previous := accountHomeDirectory
	accountHomeDirectory = func() (string, error) { return "", os.ErrNotExist }
	t.Cleanup(func() { accountHomeDirectory = previous })
	t.Setenv("K9K_DISPOSABLE_ONLY", "1")
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())

	if dir, err := DefaultDirectory(); err == nil {
		t.Fatalf("DefaultDirectory() = %q, want refusal when account home is unknown", dir)
	}
}
