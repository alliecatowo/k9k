// Package config parses the K9s configuration files that K9k can present in
// its native UI. It intentionally models the portable, user-facing parts of
// the K9s formats rather than importing K9s' internal packages.
package config

import "fmt"

// LoadAliases reads an aliases.yaml-compatible file with disposable isolation
// and size bounds enforced.
func LoadAliases(path string) (map[string]Alias, error) {
	data, err := readConfigFile(path, maxConfigFileBytes)
	if err != nil {
		return nil, fmt.Errorf("read aliases %q: %w", path, err)
	}
	return ParseAliases(data)
}

// LoadHotkeys reads a hotkeys.yaml-compatible file with disposable isolation
// and size bounds enforced.
func LoadHotkeys(path string) (map[string]Hotkey, error) {
	data, err := readConfigFile(path, maxConfigFileBytes)
	if err != nil {
		return nil, fmt.Errorf("read hotkeys %q: %w", path, err)
	}
	return ParseHotkeys(data)
}

// LoadPlugins reads a K9s plugins file with disposable isolation and size
// bounds enforced. The file basename is used as the plugin name for K9s'
// single-plugin file format.
func LoadPlugins(path string) (map[string]Plugin, error) {
	data, err := readConfigFile(path, maxConfigFileBytes)
	if err != nil {
		return nil, fmt.Errorf("read plugins %q: %w", path, err)
	}
	return ParsePlugins(data, path)
}

// LoadViews reads a views.yaml-compatible file with disposable isolation and
// size bounds enforced.
func LoadViews(path string) (map[string]View, error) {
	data, err := readConfigFile(path, maxConfigFileBytes)
	if err != nil {
		return nil, fmt.Errorf("read views %q: %w", path, err)
	}
	return ParseViews(data)
}

// LoadJumps reads a jumps.yaml-compatible file with disposable isolation and
// size bounds enforced.
func LoadJumps(path string) (map[string]Jump, error) {
	data, err := readConfigFile(path, maxConfigFileBytes)
	if err != nil {
		return nil, fmt.Errorf("read jumps %q: %w", path, err)
	}
	return ParseJumps(data)
}
