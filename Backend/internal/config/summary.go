package config

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"runtime"
	"sort"
	"strings"

	"github.com/k9k-app/k9k/backend/internal/protocol"
)

const (
	aliasesFile = "aliases.yaml"
	hotkeysFile = "hotkeys.yaml"
	pluginsFile = "plugins.yaml"
	viewsFile   = "views.yaml"
	jumpsFile   = "jumps.yaml"
)

type Document struct {
	Name    string `json:"name"`
	Path    string `json:"path"`
	Exists  bool   `json:"exists"`
	Content string `json:"content"`
	SHA256  string `json:"sha256"`
}

func LoadDocument(directory, name string) (Document, error) {
	if !validDocument(name) {
		return Document{}, fmt.Errorf("unsupported K9s configuration file %q", name)
	}
	if strings.TrimSpace(directory) == "" {
		var err error
		directory, err = DefaultDirectory()
		if err != nil {
			return Document{}, err
		}
	}
	path := filepath.Join(filepath.Clean(directory), name+".yaml")
	if err := checkDisposablePath(path); err != nil {
		return Document{}, err
	}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return document(name, path, false, nil), nil
	}
	if err != nil {
		return Document{}, fmt.Errorf("read %q: %w", path, err)
	}
	return document(name, path, true, data), nil
}

func SaveDocument(directory, name, expectedSHA, content string) (Document, error) {
	current, err := LoadDocument(directory, name)
	if err != nil {
		return Document{}, err
	}
	if expectedSHA == "" || expectedSHA != current.SHA256 {
		return Document{}, fmt.Errorf("configuration changed on disk; reload before saving")
	}
	data := []byte(content)
	if len(data) > 1<<20 {
		return Document{}, errors.New("configuration content exceeds 1 MiB")
	}
	if err := validateDocument(name, data); err != nil {
		return Document{}, err
	}
	if err := os.MkdirAll(filepath.Dir(current.Path), 0o700); err != nil {
		return Document{}, err
	}
	temporary, err := os.CreateTemp(filepath.Dir(current.Path), ".k9k-config-")
	if err != nil {
		return Document{}, err
	}
	temporaryName := temporary.Name()
	defer os.Remove(temporaryName)
	if _, err = temporary.Write(data); err == nil {
		err = temporary.Chmod(0o600)
	}
	if closeErr := temporary.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return Document{}, err
	}
	if err := os.Rename(temporaryName, current.Path); err != nil {
		return Document{}, err
	}
	return document(name, current.Path, true, data), nil
}

func document(name, path string, exists bool, data []byte) Document {
	return Document{Name: name, Path: path, Exists: exists, Content: string(data), SHA256: fmt.Sprintf("%x", sha256.Sum256(data))}
}
func validDocument(name string) bool {
	return name == "aliases" || name == "hotkeys" || name == "plugins" || name == "views" || name == "jumps"
}
func validateDocument(name string, data []byte) error {
	var err error
	switch name {
	case "aliases":
		_, err = ParseAliases(data)
	case "hotkeys":
		_, err = ParseHotkeys(data)
	case "plugins":
		_, err = ParsePlugins(data, "plugins.yaml")
	case "views":
		_, err = ParseViews(data)
	case "jumps":
		_, err = ParseJumps(data)
	}
	return err
}

// FileStatus describes one optional K9s configuration file. A missing file is
// normal: K9s treats every customization file as optional.
type FileStatus struct {
	Path    string `json:"path"`
	Present bool   `json:"present"`
	Error   string `json:"error,omitempty"`
}

// Summary is the read-only, JSON-friendly representation of K9s user
// configuration consumed by K9k's native UI. Invalid individual files are
// reported on Files while valid sibling files remain available.
type Summary struct {
	Directory string                `json:"directory"`
	Files     map[string]FileStatus `json:"files"`
	Aliases   []Alias               `json:"aliases"`
	Hotkeys   []Hotkey              `json:"hotkeys"`
	Plugins   []Plugin              `json:"plugins"`
	Views     []View                `json:"views"`
	Jumps     []Jump                `json:"jumps"`
}

func disposableOnly() bool {
	value := strings.ToLower(strings.TrimSpace(os.Getenv("K9K_DISPOSABLE_ONLY")))
	return value == "1" || value == "true" || value == "yes"
}

// accountHomeDirectory reports the real account home from the operating
// system's user database. It deliberately ignores $HOME: isolated fixtures set
// HOME to a temporary directory, and an inherited XDG_CONFIG_HOME may still
// point at the real account's ~/.config. Tests replace it with an owned
// temporary directory so they never depend on the host account.
var accountHomeDirectory = func() (string, error) {
	current, err := user.Current()
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(current.HomeDir) == "" {
		return "", errors.New("account home directory is empty")
	}
	return current.HomeDir, nil
}

// resolveExisting resolves symlinks in the longest existing prefix of path and
// re-appends any components that do not exist yet. A dangling symlink is
// followed to its (not yet existing) target rather than skipped.
func resolveExisting(path string) string {
	return resolveExistingDepth(path, 0)
}

func resolveExistingDepth(path string, depth int) string {
	cursor := filepath.Clean(path)
	var tail []string
	for {
		if resolved, err := filepath.EvalSymlinks(cursor); err == nil {
			return filepath.Join(append([]string{resolved}, tail...)...)
		}
		if info, err := os.Lstat(cursor); err == nil && info.Mode()&os.ModeSymlink != 0 && depth < 40 {
			if target, err := os.Readlink(cursor); err == nil {
				if !filepath.IsAbs(target) {
					target = filepath.Join(filepath.Dir(cursor), target)
				}
				return resolveExistingDepth(filepath.Join(append([]string{target}, tail...)...), depth+1)
			}
		}
		parent := filepath.Dir(cursor)
		if parent == cursor {
			return filepath.Clean(path)
		}
		tail = append([]string{filepath.Base(cursor)}, tail...)
		cursor = parent
	}
}

func pathWithin(candidate, directory string) bool {
	if runtime.GOOS == "darwin" {
		// The default APFS volume is case-insensitive.
		candidate, directory = strings.ToLower(candidate), strings.ToLower(directory)
	}
	if candidate == directory {
		return true
	}
	return strings.HasPrefix(candidate, strings.TrimSuffix(directory, string(filepath.Separator))+string(filepath.Separator))
}

// checkDisposablePath rejects, only under K9K_DISPOSABLE_ONLY, any K9s
// configuration path that lexically or through symlinks lies inside the real
// account home. Ordinary mode is unaffected.
func checkDisposablePath(path string) error {
	if !disposableOnly() {
		return nil
	}
	if !filepath.IsAbs(path) {
		return fmt.Errorf("disposable-only mode requires an absolute K9s configuration path, got %q", path)
	}
	home, err := accountHomeDirectory()
	if err != nil {
		return fmt.Errorf("disposable-only mode cannot verify K9s configuration isolation: %w", err)
	}
	homes := []string{filepath.Clean(home), resolveExisting(home)}
	candidates := []string{filepath.Clean(path), resolveExisting(path)}
	for _, candidate := range candidates {
		for _, protected := range homes {
			if pathWithin(candidate, protected) {
				return fmt.Errorf("disposable-only mode refuses K9s configuration %q inside the personal home directory", path)
			}
		}
	}
	return nil
}

// DefaultDirectory resolves the K9s configuration directory without reading
// any configuration. K9S_CONFIG_DIR matches K9s' explicit override; otherwise
// K9s follows XDG_CONFIG_HOME and finally ~/.config/k9s. Under
// K9K_DISPOSABLE_ONLY=1, K9k never reads K9S_CONFIG_DIR, never falls back to
// the user's real ~/.config/k9s when XDG_CONFIG_HOME is unset, and refuses an
// XDG_CONFIG_HOME that is relative or lies (lexically or via symlinks) inside
// the real account home.
func DefaultDirectory() (string, error) {
	if disposableOnly() {
		base := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME"))
		if base == "" {
			return "", errors.New("disposable-only mode disables reading personal ~/.config/k9s without an isolated XDG_CONFIG_HOME")
		}
		directory := filepath.Join(filepath.Clean(base), "k9s")
		if err := checkDisposablePath(directory); err != nil {
			return "", err
		}
		return directory, nil
	}
	if directory := strings.TrimSpace(os.Getenv("K9S_CONFIG_DIR")); directory != "" {
		return filepath.Clean(directory), nil
	}
	if base := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME")); base != "" {
		return filepath.Join(base, "k9s"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolve home directory for K9s configuration: %w", err)
	}
	return filepath.Join(home, ".config", "k9s"), nil
}

// LoadSummary loads K9s' optional customization files from directory. Missing
// files are represented as present:false rather than being errors, so a fresh
// K9s installation and partially configured directories are always usable.
func LoadSummary(directory string) (Summary, error) {
	if strings.TrimSpace(directory) == "" {
		var err error
		directory, err = DefaultDirectory()
		if err != nil {
			return Summary{}, err
		}
	}
	directory = filepath.Clean(directory)
	if err := checkDisposablePath(directory); err != nil {
		return Summary{}, err
	}

	summary := Summary{
		Directory: directory,
		Files: map[string]FileStatus{
			"aliases": fileStatus(directory, aliasesFile),
			"hotkeys": fileStatus(directory, hotkeysFile),
			"plugins": fileStatus(directory, pluginsFile),
			"views":   fileStatus(directory, viewsFile),
			"jumps":   fileStatus(directory, jumpsFile),
		},
		Aliases: []Alias{}, Hotkeys: []Hotkey{}, Plugins: []Plugin{}, Views: []View{}, Jumps: []Jump{},
	}

	if summary.Files["aliases"].Present {
		if values, err := LoadAliases(summary.Files["aliases"].Path); err != nil {
			summary.setFileError("aliases", err)
		} else {
			summary.Aliases = sortedAliases(values)
		}
	}
	if summary.Files["hotkeys"].Present {
		if values, err := LoadHotkeys(summary.Files["hotkeys"].Path); err != nil {
			summary.setFileError("hotkeys", err)
		} else {
			summary.Hotkeys = sortedHotkeys(values)
		}
	}
	if summary.Files["plugins"].Present {
		if values, err := LoadPlugins(summary.Files["plugins"].Path); err != nil {
			summary.setFileError("plugins", err)
		} else {
			summary.Plugins = sortedPlugins(values)
		}
	}
	if summary.Files["views"].Present {
		if values, err := LoadViews(summary.Files["views"].Path); err != nil {
			summary.setFileError("views", err)
		} else {
			summary.Views = sortedViews(values)
		}
	}
	if summary.Files["jumps"].Present {
		if values, err := LoadJumps(summary.Files["jumps"].Path); err != nil {
			summary.setFileError("jumps", err)
		} else {
			summary.Jumps = sortedJumps(values)
		}
	}
	return summary, nil
}

func fileStatus(directory, name string) FileStatus {
	path := filepath.Join(directory, name)
	if err := checkDisposablePath(path); err != nil {
		// A file symlinked into the personal home is reported, never read.
		return FileStatus{Path: path, Error: protocol.SanitizeErrorMessage(err.Error())}
	}
	_, err := os.Stat(path)
	if err == nil {
		return FileStatus{Path: path, Present: true}
	}
	if errors.Is(err, os.ErrNotExist) {
		return FileStatus{Path: path}
	}
	return FileStatus{Path: path, Error: protocol.SanitizeErrorMessage(fmt.Sprintf("inspect %q: %v", path, err))}
}

func (s *Summary) setFileError(name string, err error) {
	status := s.Files[name]
	status.Error = protocol.SanitizeErrorMessage(err.Error())
	s.Files[name] = status
}

func sortedAliases(values map[string]Alias) []Alias {
	result := make([]Alias, 0, len(values))
	for _, value := range values {
		result = append(result, value)
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Name < result[j].Name })
	return result
}

func sortedHotkeys(values map[string]Hotkey) []Hotkey {
	result := make([]Hotkey, 0, len(values))
	for _, value := range values {
		result = append(result, value)
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Name < result[j].Name })
	return result
}

func sortedPlugins(values map[string]Plugin) []Plugin {
	result := make([]Plugin, 0, len(values))
	for _, value := range values {
		result = append(result, value)
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Name < result[j].Name })
	return result
}

func sortedViews(values map[string]View) []View {
	result := make([]View, 0, len(values))
	for _, value := range values {
		result = append(result, value)
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Key < result[j].Key })
	return result
}

func sortedJumps(values map[string]Jump) []Jump {
	result := make([]Jump, 0, len(values))
	for _, value := range values {
		result = append(result, value)
	}
	sort.Slice(result, func(i, j int) bool { return result[i].SourceGVR < result[j].SourceGVR })
	return result
}
