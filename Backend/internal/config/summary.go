package config

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"syscall"

	"golang.org/x/text/unicode/norm"

	"github.com/k9k-app/k9k/backend/internal/protocol"
)

const (
	aliasesFile        = "aliases.yaml"
	hotkeysFile        = "hotkeys.yaml"
	pluginsFile        = "plugins.yaml"
	viewsFile          = "views.yaml"
	jumpsFile          = "jumps.yaml"
	maxConfigFileBytes = 1 << 20
	maxPluginDirFiles  = 64
	maxSymlinkHops     = 40
)

type Document struct {
	Name    string `json:"name"`
	Path    string `json:"path"`
	Exists  bool   `json:"exists"`
	Content string `json:"content"`
	SHA256  string `json:"sha256"`
}

var (
	accountHomeMu        sync.RWMutex
	accountHomeDirectory = defaultAccountHomeDirectory

	saveLocksMu sync.Mutex
	saveLocks   = map[string]*sync.Mutex{}
)

func defaultAccountHomeDirectory() (string, error) {
	current, err := user.Current()
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(current.HomeDir) == "" {
		return "", errors.New("account home directory is empty")
	}
	return current.HomeDir, nil
}

func currentAccountHomeDirectory() (string, error) {
	accountHomeMu.RLock()
	fn := accountHomeDirectory
	accountHomeMu.RUnlock()
	return fn()
}

func pathSaveMutex(key string) *sync.Mutex {
	saveLocksMu.Lock()
	defer saveLocksMu.Unlock()
	mu, ok := saveLocks[key]
	if !ok {
		mu = &sync.Mutex{}
		saveLocks[key] = mu
	}
	return mu
}

// readConfigFile reads a configuration file enforcing disposable isolation,
// regular-file type checking (rejecting FIFOs, directories, and device nodes),
// and a strict maximum byte limit.
func readConfigFile(path string, maxBytes int64) ([]byte, error) {
	data, exists, err := readOptionalConfigFile(path, maxBytes)
	if err != nil {
		return nil, err
	}
	if !exists {
		return nil, os.ErrNotExist
	}
	return data, nil
}

func readOptionalConfigFile(path string, maxBytes int64) ([]byte, bool, error) {
	path = strings.TrimSpace(path)
	if err := checkDisposablePath(path); err != nil {
		return nil, false, err
	}
	dir := filepath.Dir(path)
	name := filepath.Base(path)

	var (
		file *os.File
		err  error
	)
	if disposableOnly() {
		// Pin the open inside the validated parent directory fd to prevent
		// symlink TOCTOU swaps between checkDisposablePath and open.
		root, openErr := os.OpenRoot(dir)
		if errors.Is(openErr, os.ErrNotExist) {
			return nil, false, nil
		}
		if openErr != nil {
			return nil, false, openErr
		}
		defer root.Close()
		file, err = root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	} else {
		file, err = os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	}
	if errors.Is(err, os.ErrNotExist) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	defer file.Close()

	info, err := file.Stat()
	if err != nil {
		return nil, false, err
	}
	if !info.Mode().IsRegular() {
		return nil, false, fmt.Errorf("configuration path %q is not a regular file", path)
	}
	if info.Size() > maxBytes {
		return nil, false, fmt.Errorf("configuration content exceeds %d bytes", maxBytes)
	}
	data, err := io.ReadAll(io.LimitReader(file, maxBytes+1))
	if err != nil {
		return nil, false, err
	}
	if int64(len(data)) > maxBytes {
		return nil, false, fmt.Errorf("configuration content exceeds %d bytes", maxBytes)
	}
	return data, true, nil
}

func LoadDocument(directory, name string) (Document, error) {
	if !validDocument(name) {
		return Document{}, fmt.Errorf("unsupported K9s configuration file %q", name)
	}
	directory = strings.TrimSpace(directory)
	if directory == "" {
		var err error
		directory, err = DefaultDirectory()
		if err != nil {
			return Document{}, err
		}
	}
	path := filepath.Join(filepath.Clean(directory), name+".yaml")
	data, exists, err := readOptionalConfigFile(path, maxConfigFileBytes)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return document(name, path, false, nil), nil
		}
		return Document{}, fmt.Errorf("read %q: %w", path, err)
	}
	if !exists {
		return document(name, path, false, nil), nil
	}
	return document(name, path, true, data), nil
}

// SaveDocument validates and atomically writes a K9s configuration document,
// guarding against concurrent updates using both an in-process per-path mutex
// and an advisory file lock. Note: in ordinary mode, os.Rename replaces a
// symlinked target (such as a dotfiles manager link) with a regular file; in
// disposable-only mode, writes are pinned to the validated directory via
// os.OpenRoot.
func SaveDocument(directory, name, expectedSHA, content string) (Document, error) {
	if !validDocument(name) {
		return Document{}, fmt.Errorf("unsupported K9s configuration file %q", name)
	}
	directory = strings.TrimSpace(directory)
	if directory == "" {
		var err error
		directory, err = DefaultDirectory()
		if err != nil {
			return Document{}, err
		}
	}
	cleanDir := filepath.Clean(directory)
	path := filepath.Join(cleanDir, name+".yaml")
	if err := checkDisposablePath(path); err != nil {
		return Document{}, err
	}
	data := []byte(content)
	if int64(len(data)) > maxConfigFileBytes {
		return Document{}, errors.New("configuration content exceeds 1 MiB")
	}
	if err := validateDocument(name, data); err != nil {
		return Document{}, err
	}

	lockKey := path
	if resolved, err := resolveExisting(path); err == nil {
		lockKey = resolved
	}
	if runtime.GOOS == "darwin" {
		lockKey = strings.ToLower(norm.NFD.String(lockKey))
	}
	mu := pathSaveMutex(lockKey)
	mu.Lock()
	defer mu.Unlock()

	// Re-check disposable path after acquiring the lock and ensure the directory exists.
	if err := checkDisposablePath(path); err != nil {
		return Document{}, err
	}
	if err := os.MkdirAll(cleanDir, 0o700); err != nil {
		return Document{}, err
	}

	// Best-effort advisory lock on the target directory for cross-process coordination.
	if dirFile, err := os.Open(cleanDir); err == nil {
		if flockErr := syscall.Flock(int(dirFile.Fd()), syscall.LOCK_EX); flockErr == nil {
			defer func() {
				_ = syscall.Flock(int(dirFile.Fd()), syscall.LOCK_UN)
				_ = dirFile.Close()
			}()
		} else {
			_ = dirFile.Close()
		}
	}

	current, err := LoadDocument(cleanDir, name)
	if err != nil {
		return Document{}, err
	}
	if expectedSHA == "" || expectedSHA != current.SHA256 {
		return Document{}, fmt.Errorf("configuration changed on disk; reload before saving")
	}

	targetBase := filepath.Base(current.Path)
	temporary, err := os.CreateTemp(cleanDir, ".k9k-config-")
	if err != nil {
		return Document{}, err
	}
	temporaryName := temporary.Name()
	defer os.Remove(temporaryName)
	if _, err = temporary.Write(data); err == nil {
		err = temporary.Sync()
	}
	if closeErr := temporary.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return Document{}, err
	}

	if disposableOnly() {
		root, err := os.OpenRoot(cleanDir)
		if err != nil {
			return Document{}, err
		}
		defer root.Close()
		if err := root.Rename(filepath.Base(temporaryName), targetBase); err != nil {
			return Document{}, err
		}
	} else {
		if err := os.Rename(temporaryName, current.Path); err != nil {
			return Document{}, err
		}
	}
	if dirFile, err := os.Open(cleanDir); err == nil {
		_ = dirFile.Sync()
		_ = dirFile.Close()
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
	default:
		return fmt.Errorf("unsupported K9s configuration file %q", name)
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

// resolveExisting resolves symlinks in path component-by-component, including
// dangling symlinks, without lexically collapsing ".." across unresolved
// symlinks. It fails closed on loops, excessive depth, or unexpected stat errors.
func resolveExisting(path string) (string, error) {
	if !filepath.IsAbs(path) {
		return "", fmt.Errorf("expected absolute path, got %q", path)
	}
	// Split raw absolute path without collapsing ".." prematurely.
	rawComponents := splitPathComponents(path)
	var resolved []string
	queue := rawComponents
	hops := 0

	for len(queue) > 0 {
		component := queue[0]
		queue = queue[1:]
		switch component {
		case "", ".":
			continue
		case "..":
			if len(resolved) > 0 {
				resolved = resolved[:len(resolved)-1]
			}
			continue
		}
		candidate := "/" + filepath.Join(append(append([]string{}, resolved...), component)...)
		info, err := os.Lstat(candidate)
		if errors.Is(err, os.ErrNotExist) {
			resolved = append(resolved, component)
			continue
		}
		if err != nil {
			return "", fmt.Errorf("stat %q: %w", candidate, err)
		}
		if info.Mode()&os.ModeSymlink != 0 {
			hops++
			if hops > maxSymlinkHops {
				return "", fmt.Errorf("too many symbolic links resolving %q", path)
			}
			target, err := os.Readlink(candidate)
			if err != nil {
				return "", fmt.Errorf("readlink %q: %w", candidate, err)
			}
			if filepath.IsAbs(target) {
				resolved = nil
			}
			targetParts := splitPathComponents(target)
			nextQueue := make([]string, 0, len(targetParts)+len(queue))
			nextQueue = append(nextQueue, targetParts...)
			nextQueue = append(nextQueue, queue...)
			queue = nextQueue
			continue
		}
		resolved = append(resolved, component)
	}
	if len(resolved) == 0 {
		return "/", nil
	}
	return "/" + filepath.Join(resolved...), nil
}

func splitPathComponents(path string) []string {
	parts := strings.Split(path, string(filepath.Separator))
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func normalizePathForCompare(p string) string {
	clean := filepath.Clean(p)
	if runtime.GOOS == "darwin" {
		clean = strings.TrimPrefix(clean, "/System/Volumes/Data")
		if clean == "" {
			clean = "/"
		}
		clean = strings.ToLower(norm.NFD.String(clean))
	}
	return clean
}

func pathWithin(candidate, directory string) bool {
	c := normalizePathForCompare(candidate)
	d := normalizePathForCompare(directory)
	if c == d {
		return true
	}
	return strings.HasPrefix(c, strings.TrimSuffix(d, string(filepath.Separator))+string(filepath.Separator))
}

func hasSameFileAncestor(candidate, protectedDir string) bool {
	homeInfo, err := os.Stat(protectedDir)
	if err != nil {
		return false
	}
	cursor := filepath.Clean(candidate)
	for {
		if info, err := os.Stat(cursor); err == nil {
			if os.SameFile(info, homeInfo) {
				return true
			}
		}
		parent := filepath.Dir(cursor)
		if parent == cursor {
			return false
		}
		cursor = parent
	}
}

// checkDisposablePath rejects, only under K9K_DISPOSABLE_ONLY, any K9s
// configuration path that lexically, through symlinks, via APFS firmlinks
// (/System/Volumes/Data/Users/...), Unicode NFC/NFD variants, or device/inode
// identity lies inside the real account home. Ordinary mode is unaffected.
func checkDisposablePath(path string) error {
	if !disposableOnly() {
		return nil
	}
	if !filepath.IsAbs(path) {
		return fmt.Errorf("disposable-only mode requires an absolute K9s configuration path, got %q", path)
	}
	home, err := currentAccountHomeDirectory()
	if err != nil {
		return fmt.Errorf("disposable-only mode cannot verify K9s configuration isolation: %w", err)
	}
	resolvedPath, err := resolveExisting(path)
	if err != nil {
		return fmt.Errorf("disposable-only mode cannot verify K9s configuration path %q: %w", path, err)
	}
	resolvedHome, err := resolveExisting(home)
	if err != nil {
		return fmt.Errorf("disposable-only mode cannot verify account home directory: %w", err)
	}
	homes := []string{filepath.Clean(home), resolvedHome}
	candidates := []string{filepath.Clean(path), resolvedPath}
	for _, candidate := range candidates {
		for _, protected := range homes {
			if pathWithin(candidate, protected) || hasSameFileAncestor(candidate, protected) {
				return fmt.Errorf("disposable-only mode refuses K9s configuration %q inside the personal home directory", path)
			}
		}
	}
	return nil
}

// DefaultDirectory resolves the K9s configuration directory without reading
// any configuration. K9S_CONFIG_DIR matches K9s' explicit override; otherwise
// K9s follows XDG_CONFIG_HOME (when absolute, per XDG spec) and finally
// ~/.config/k9s. Under K9K_DISPOSABLE_ONLY=1, K9k never reads K9S_CONFIG_DIR,
// never falls back to the user's real ~/.config/k9s when XDG_CONFIG_HOME is
// unset, and refuses an XDG_CONFIG_HOME that is relative or lies inside the
// real account home.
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
	if base := strings.TrimSpace(os.Getenv("XDG_CONFIG_HOME")); base != "" && filepath.IsAbs(base) {
		return filepath.Join(filepath.Clean(base), "k9s"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolve home directory for K9s configuration: %w", err)
	}
	return filepath.Join(home, ".config", "k9s"), nil
}

// LoadSummary loads K9s' optional customization files from directory, including
// optional single-plugin YAML files inside <directory>/plugins/*.yaml. Missing
// files are represented as present:false rather than being errors, so a fresh
// K9s installation and partially configured directories are always usable.
func LoadSummary(directory string) (Summary, error) {
	directory = strings.TrimSpace(directory)
	if directory == "" {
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

	loadSection(&summary, "aliases", LoadAliases, func(v map[string]Alias) {
		summary.Aliases = sortedValues(v, func(a, b Alias) int { return strings.Compare(a.Name, b.Name) })
	})
	loadSection(&summary, "hotkeys", LoadHotkeys, func(v map[string]Hotkey) {
		summary.Hotkeys = sortedValues(v, func(a, b Hotkey) int { return strings.Compare(a.Name, b.Name) })
	})

	pluginMap := map[string]Plugin{}
	loadSection(&summary, "plugins", LoadPlugins, func(v map[string]Plugin) {
		for k, p := range v {
			pluginMap[k] = p
		}
	})
	loadPluginDirectory(&summary, directory, pluginMap)
	if len(pluginMap) > 0 {
		summary.Plugins = sortedValues(pluginMap, func(a, b Plugin) int { return strings.Compare(a.Name, b.Name) })
	}

	loadSection(&summary, "views", LoadViews, func(v map[string]View) {
		summary.Views = sortedValues(v, func(a, b View) int { return strings.Compare(a.Key, b.Key) })
	})
	loadSection(&summary, "jumps", LoadJumps, func(v map[string]Jump) {
		summary.Jumps = sortedValues(v, func(a, b Jump) int { return strings.Compare(a.SourceGVR, b.SourceGVR) })
	})
	return summary, nil
}

func loadSection[T any](summary *Summary, name string, loader func(string) (T, error), apply func(T)) {
	status := summary.Files[name]
	if !status.Present {
		return
	}
	values, err := loader(status.Path)
	if err != nil {
		summary.setFileError(name, err)
		return
	}
	apply(values)
}

func loadPluginDirectory(summary *Summary, directory string, out map[string]Plugin) {
	pluginsDir := filepath.Join(directory, "plugins")
	if err := checkDisposablePath(pluginsDir); err != nil {
		summary.Files["plugins/"] = FileStatus{Path: pluginsDir, Error: protocol.SanitizeErrorMessage(err.Error())}
		return
	}
	entries, err := os.ReadDir(pluginsDir)
	if err != nil {
		return
	}
	var names []string
	for _, entry := range entries {
		name := entry.Name()
		ext := strings.ToLower(filepath.Ext(name))
		if ext == ".yaml" || ext == ".yml" {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	if len(names) > maxPluginDirFiles {
		names = names[:maxPluginDirFiles]
	}
	for _, name := range names {
		key := "plugins/" + name
		fullPath := filepath.Join(pluginsDir, name)
		if err := checkDisposablePath(fullPath); err != nil {
			summary.Files[key] = FileStatus{Path: fullPath, Error: protocol.SanitizeErrorMessage(err.Error())}
			continue
		}
		values, err := LoadPlugins(fullPath)
		if err != nil {
			summary.Files[key] = FileStatus{Path: fullPath, Present: true, Error: protocol.SanitizeErrorMessage(err.Error())}
			continue
		}
		summary.Files[key] = FileStatus{Path: fullPath, Present: true}
		for pluginName, plugin := range values {
			out[pluginName] = plugin
		}
	}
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

func sortedValues[T any](values map[string]T, cmp func(a, b T) int) []T {
	result := make([]T, 0, len(values))
	for _, value := range values {
		result = append(result, value)
	}
	slices.SortFunc(result, cmp)
	return result
}
