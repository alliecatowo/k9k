package config

import (
	"errors"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"

	"go.yaml.in/yaml/v3"
)

const maxYAMLAliasDepth = 16

var (
	// ErrNoSortColumn is returned when a view has no sortColumn setting.
	ErrNoSortColumn = errors.New("no sort column specified")
)

// SortColumnError identifies an invalid K9s sortColumn value.
type SortColumnError struct{ Value string }

func (e *SortColumnError) Error() string {
	return fmt.Sprintf("invalid sort column spec %q: must be col-name:asc|desc", e.Value)
}

// ParseAliases parses K9s' aliases.yaml format.
func ParseAliases(data []byte) (map[string]Alias, error) {
	doc, err := parseRootMapping(data, "parse aliases")
	if err != nil {
		return nil, err
	}
	node, ok := lookupMappingKey(doc, "aliases")
	if !ok {
		return nil, errors.New("parse aliases: aliases is required")
	}
	pairs, err := decodeUniqueMapping(node, "parse aliases")
	if err != nil {
		return nil, err
	}
	aliases := make(map[string]Alias, len(pairs))
	for _, pair := range pairs {
		if pair.key == "" {
			return nil, errors.New("parse aliases: alias name is required")
		}
		var target string
		if err := pair.value.Decode(&target); err != nil {
			return nil, fmt.Errorf("parse alias %q: %w", pair.key, err)
		}
		target = strings.TrimSpace(target)
		if target == "" {
			return nil, fmt.Errorf("parse alias %q: target is required", pair.key)
		}
		aliases[pair.key] = Alias{Name: pair.key, Target: target}
	}
	return aliases, nil
}

// ParseHotkeys parses K9s' hotkeys.yaml format.
func ParseHotkeys(data []byte) (map[string]Hotkey, error) {
	doc, err := parseRootMapping(data, "parse hotkeys")
	if err != nil {
		return nil, err
	}
	node, ok := lookupMappingKey(doc, "hotKeys")
	if !ok {
		return nil, errors.New("parse hotkeys: hotKeys is required")
	}
	pairs, err := decodeUniqueMapping(node, "parse hotkeys")
	if err != nil {
		return nil, err
	}
	hotkeys := make(map[string]Hotkey, len(pairs))
	for _, pair := range pairs {
		if pair.key == "" {
			return nil, errors.New("parse hotkeys: hotkey name is required")
		}
		var hotkey rawHotkey
		if err := pair.value.Decode(&hotkey); err != nil {
			return nil, fmt.Errorf("parse hotkey %q: %w", pair.key, err)
		}
		shortcut := strings.TrimSpace(hotkey.Shortcut)
		command := strings.TrimSpace(hotkey.Command)
		if shortcut == "" {
			return nil, fmt.Errorf("parse hotkey %q: shortCut is required", pair.key)
		}
		if command == "" {
			return nil, fmt.Errorf("parse hotkey %q: command is required", pair.key)
		}
		hotkeys[pair.key] = Hotkey{
			Name:        pair.key,
			Shortcut:    shortcut,
			Override:    hotkey.Override,
			Description: strings.TrimSpace(hotkey.Description),
			Command:     command,
			KeepHistory: hotkey.KeepHistory,
		}
	}
	return hotkeys, nil
}

// ParsePlugins parses all three K9s plugin file layouts:
//
//   - plugins: { name: ... } (the normal plugins.yaml layout)
//   - name: ...              (the multi-plugin file layout)
//   - shortCut: ...          (a single plugin named from sourceName)
func ParsePlugins(data []byte, sourceName string) (map[string]Plugin, error) {
	rootNode, err := parseRootMapping(data, "parse plugins")
	if err != nil {
		return nil, err
	}
	pairs, err := decodeUniqueMapping(rootNode, "parse plugins")
	if err != nil {
		return nil, err
	}
	if len(pairs) == 0 {
		return map[string]Plugin{}, nil
	}

	rootMap := make(map[string]*yaml.Node, len(pairs))
	for _, pair := range pairs {
		rootMap[pair.key] = pair.value
	}

	if node, ok := rootMap["plugins"]; ok {
		if len(pairs) != 1 {
			return nil, errors.New("parse plugins: plugins cannot be combined with other top-level fields")
		}
		plugins, err := parsePluginMap(node)
		if err != nil {
			return nil, fmt.Errorf("parse plugins: %w", err)
		}
		return plugins, nil
	}

	if isPluginNode(rootMap) {
		base := strings.TrimSpace(filepath.Base(sourceName))
		ext := filepath.Ext(base)
		name := strings.TrimSpace(strings.TrimSuffix(base, ext))
		if name == "" || name == "." || name == "/" || name == ".." {
			return nil, errors.New("parse plugins: source name is required for a single plugin")
		}
		plugin, err := parsePluginNode(rootNode)
		if err != nil {
			return nil, fmt.Errorf("parse plugin %q: %w", name, err)
		}
		plugin.Name = name
		return map[string]Plugin{name: plugin}, nil
	}

	plugins := make(map[string]Plugin, len(pairs))
	for _, pair := range pairs {
		if pair.key == "" {
			return nil, errors.New("parse plugins: plugin name is required")
		}
		plugin, err := parsePluginNode(pair.value)
		if err != nil {
			return nil, fmt.Errorf("parse plugin %q: %w", pair.key, err)
		}
		plugin.Name = pair.key
		plugins[pair.key] = plugin
	}
	return plugins, nil
}

// ParseViews parses K9s' views.yaml format.
func ParseViews(data []byte) (map[string]View, error) {
	doc, err := parseRootMapping(data, "parse views")
	if err != nil {
		return nil, err
	}
	node, ok := lookupMappingKey(doc, "views")
	if !ok {
		return nil, errors.New("parse views: views is required")
	}
	pairs, err := decodeUniqueMapping(node, "parse views")
	if err != nil {
		return nil, err
	}
	views := make(map[string]View, len(pairs))
	for _, pair := range pairs {
		if pair.key == "" {
			return nil, errors.New("parse views: view key is required")
		}
		var raw rawView
		if err := pair.value.Decode(&raw); err != nil {
			return nil, fmt.Errorf("parse view %q: %w", pair.key, err)
		}
		if raw.Columns == nil {
			return nil, fmt.Errorf("parse view %q: columns is required", pair.key)
		}
		columns := trimStrings(raw.Columns)
		if len(columns) == 0 {
			return nil, fmt.Errorf("parse view %q: columns cannot be empty", pair.key)
		}
		for _, col := range columns {
			if col == "" {
				return nil, fmt.Errorf("parse view %q: column name cannot be empty", pair.key)
			}
		}
		view := View{
			Key:        pair.key,
			Columns:    columns,
			SortColumn: strings.TrimSpace(raw.SortColumn),
		}
		if view.SortColumn != "" {
			if _, _, err := view.Sort(); err != nil {
				return nil, fmt.Errorf("parse view %q: %w", pair.key, err)
			}
		}
		views[pair.key] = view
	}
	return views, nil
}

// ParseJumps parses K9s' jumps.yaml mapping. Both source GVR and targetGVR
// are required; a jump without selectors simply opens the target collection.
func ParseJumps(data []byte) (map[string]Jump, error) {
	doc, err := parseRootMapping(data, "parse jumps")
	if err != nil {
		return nil, err
	}
	node, ok := lookupMappingKey(doc, "jumps")
	if !ok {
		return nil, errors.New("parse jumps: jumps is required")
	}
	pairs, err := decodeUniqueMapping(node, "parse jumps")
	if err != nil {
		return nil, err
	}
	result := make(map[string]Jump, len(pairs))
	for _, pair := range pairs {
		if pair.key == "" {
			return nil, errors.New("parse jumps: source GVR is required")
		}
		var rule rawJump
		if err := pair.value.Decode(&rule); err != nil {
			return nil, fmt.Errorf("parse jump %q: %w", pair.key, err)
		}
		target := strings.TrimSpace(rule.TargetGVR)
		if target == "" {
			return nil, fmt.Errorf("parse jump %q: targetGVR is required", pair.key)
		}
		result[pair.key] = Jump{
			SourceGVR:       pair.key,
			TargetGVR:       target,
			LabelSelector:   strings.TrimSpace(rule.LabelSelector),
			FieldSelector:   strings.TrimSpace(rule.FieldSelector),
			TargetNamespace: strings.TrimSpace(rule.TargetNamespace),
		}
	}
	return result, nil
}

type rawHotkey struct {
	Shortcut    string `yaml:"shortCut"`
	Override    bool   `yaml:"override"`
	Description string `yaml:"description"`
	Command     string `yaml:"command"`
	KeepHistory bool   `yaml:"keepHistory"`
}

type rawPlugin struct {
	Scopes          []string    `yaml:"scopes"`
	Shortcut        string      `yaml:"shortCut"`
	Override        bool        `yaml:"override"`
	Description     string      `yaml:"description"`
	Command         string      `yaml:"command"`
	Args            []yaml.Node `yaml:"args"`
	Background      bool        `yaml:"background"`
	OverwriteOutput bool        `yaml:"overwriteOutput"`
	Confirm         *bool       `yaml:"confirm"`
	Dangerous       bool        `yaml:"dangerous"`
	Inputs          []yaml.Node `yaml:"inputs"`
	Pipes           []yaml.Node `yaml:"pipes"`
}

type rawView struct {
	Columns    []string `yaml:"columns"`
	SortColumn string   `yaml:"sortColumn"`
}

type rawJump struct {
	TargetGVR       string `yaml:"targetGVR"`
	LabelSelector   string `yaml:"labelSelector"`
	FieldSelector   string `yaml:"fieldSelector"`
	TargetNamespace string `yaml:"targetNamespace"`
}

type mappingPair struct {
	key   string
	value *yaml.Node
}

func parseRootMapping(data []byte, context string) (*yaml.Node, error) {
	var doc yaml.Node
	if err := yaml.Unmarshal(data, &doc); err != nil {
		return nil, fmt.Errorf("%s: %w", context, err)
	}
	if doc.Kind == 0 || len(doc.Content) == 0 {
		return nil, fmt.Errorf("%s: expected a mapping", context)
	}
	root := resolveAlias(doc.Content[0], 0)
	if root == nil || root.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("%s: expected a mapping", context)
	}
	return root, nil
}

func resolveAlias(node *yaml.Node, depth int) *yaml.Node {
	for node != nil && node.Kind == yaml.AliasNode && depth < maxYAMLAliasDepth {
		node = node.Alias
		depth++
	}
	return node
}

func lookupMappingKey(mapping *yaml.Node, target string) (*yaml.Node, bool) {
	pairs, err := decodeUniqueMapping(mapping, "")
	if err != nil {
		return nil, false
	}
	for _, pair := range pairs {
		if pair.key == target {
			return pair.value, true
		}
	}
	return nil, false
}

// decodeUniqueMapping walks a YAML mapping node in document order, expanding
// aliases and YAML merge keys (<<:), while rejecting duplicate trimmed keys
// deterministically.
func decodeUniqueMapping(node *yaml.Node, context string) ([]mappingPair, error) {
	resolved := resolveAlias(node, 0)
	if resolved == nil || resolved.Tag == "!!null" {
		if context != "" {
			return nil, fmt.Errorf("%s: expected a mapping", context)
		}
		return nil, nil
	}
	if resolved.Kind != yaml.MappingNode {
		if context != "" {
			return nil, fmt.Errorf("%s: expected a mapping, got %s", context, yamlKind(resolved.Kind))
		}
		return nil, errors.New("expected a mapping")
	}

	explicit := make([]mappingPair, 0, len(resolved.Content)/2)
	explicitSet := make(map[string]struct{}, len(resolved.Content)/2)
	var mergeSources []*yaml.Node

	for i := 0; i+1 < len(resolved.Content); i += 2 {
		keyNode := resolveAlias(resolved.Content[i], 0)
		valueNode := resolveAlias(resolved.Content[i+1], 0)
		if keyNode != nil && keyNode.Tag == "!!merge" {
			switch valueNode.Kind {
			case yaml.MappingNode:
				mergeSources = append(mergeSources, valueNode)
			case yaml.SequenceNode:
				for _, item := range valueNode.Content {
					if m := resolveAlias(item, 0); m != nil && m.Kind == yaml.MappingNode {
						mergeSources = append(mergeSources, m)
					}
				}
			}
			continue
		}
		key := ""
		if keyNode != nil {
			key = strings.TrimSpace(keyNode.Value)
		}
		if _, dup := explicitSet[key]; dup {
			if context != "" {
				return nil, fmt.Errorf("%s: duplicate key %q", context, key)
			}
			return nil, fmt.Errorf("duplicate key %q", key)
		}
		explicitSet[key] = struct{}{}
		explicit = append(explicit, mappingPair{key: key, value: valueNode})
	}

	if len(mergeSources) == 0 {
		return explicit, nil
	}

	merged := make([]mappingPair, 0, len(explicit))
	seen := make(map[string]struct{}, len(explicit))
	for _, pair := range explicit {
		merged = append(merged, pair)
		seen[pair.key] = struct{}{}
	}
	for _, src := range mergeSources {
		srcPairs, err := decodeUniqueMapping(src, context)
		if err != nil {
			return nil, err
		}
		for _, pair := range srcPairs {
			if _, exists := seen[pair.key]; exists {
				continue
			}
			seen[pair.key] = struct{}{}
			merged = append(merged, pair)
		}
	}
	return merged, nil
}

func parsePluginMap(node *yaml.Node) (map[string]Plugin, error) {
	pairs, err := decodeUniqueMapping(node, "plugins")
	if err != nil {
		return nil, err
	}
	plugins := make(map[string]Plugin, len(pairs))
	for _, pair := range pairs {
		if pair.key == "" {
			return nil, errors.New("plugin name is required")
		}
		plugin, err := parsePluginNode(pair.value)
		if err != nil {
			return nil, fmt.Errorf("plugin %q: %w", pair.key, err)
		}
		plugin.Name = pair.key
		plugins[pair.key] = plugin
	}
	return plugins, nil
}

func parsePluginNode(node *yaml.Node) (Plugin, error) {
	resolved := resolveAlias(node, 0)
	if resolved == nil || resolved.Kind != yaml.MappingNode {
		return Plugin{}, errors.New("plugin definition must be a mapping")
	}
	var raw rawPlugin
	if err := resolved.Decode(&raw); err != nil {
		return Plugin{}, err
	}
	if raw.Scopes == nil {
		return Plugin{}, errors.New("scopes is required")
	}
	scopes := trimStrings(raw.Scopes)
	if len(scopes) == 0 {
		return Plugin{}, errors.New("scopes cannot be empty")
	}
	for _, scope := range scopes {
		if scope == "" {
			return Plugin{}, errors.New("scopes cannot contain empty entries")
		}
	}
	if strings.TrimSpace(raw.Shortcut) == "" {
		return Plugin{}, errors.New("shortCut is required")
	}
	if strings.TrimSpace(raw.Description) == "" {
		return Plugin{}, errors.New("description is required")
	}
	if strings.TrimSpace(raw.Command) == "" {
		return Plugin{}, errors.New("command is required")
	}
	args, err := normalizeArgs(raw.Args)
	if err != nil {
		return Plugin{}, err
	}
	return Plugin{
		Scopes:          scopes,
		Shortcut:        strings.TrimSpace(raw.Shortcut),
		Override:        raw.Override,
		Description:     strings.TrimSpace(raw.Description),
		Command:         strings.TrimSpace(raw.Command),
		Args:            args,
		Background:      raw.Background,
		OverwriteOutput: raw.OverwriteOutput,
		Confirm:         raw.Confirm,
		Dangerous:       raw.Dangerous,
		HasInputs:       len(raw.Inputs) > 0,
		HasPipes:        len(raw.Pipes) > 0,
	}, nil
}

func normalizeArgs(nodes []yaml.Node) ([]string, error) {
	args := make([]string, 0, len(nodes))
	for i := range nodes {
		node := resolveAlias(&nodes[i], 0)
		if node == nil || node.Kind != yaml.ScalarNode {
			kind := yamlKind(nodes[i].Kind)
			if node != nil {
				kind = yamlKind(node.Kind)
			}
			return nil, fmt.Errorf("args entries must be strings, numbers, or booleans, got %s", kind)
		}
		switch node.Tag {
		case "!!str", "!!int", "!!float", "!!bool":
			args = append(args, node.Value)
		default:
			return nil, fmt.Errorf("args entries must be strings, numbers, or booleans, got %s", node.Tag)
		}
	}
	return args, nil
}

// isPluginNode distinguishes a single-plugin document from a multi-plugin map
// by checking both field names and expected YAML value kinds. For example, a
// multi-plugin file containing a plugin named "pipes" or "command" has a
// MappingNode value and is therefore recognized as a multi-plugin layout.
func isPluginNode(root map[string]*yaml.Node) bool {
	matched := 0
	for field, value := range root {
		if value == nil {
			continue
		}
		switch field {
		case "shortCut", "description", "command":
			if value.Kind != yaml.ScalarNode {
				return false
			}
			matched++
		case "override", "confirm", "dangerous", "background", "overwriteOutput":
			if value.Kind != yaml.ScalarNode || value.Tag != "!!bool" {
				return false
			}
			matched++
		case "scopes", "args", "inputs", "pipes":
			if value.Kind != yaml.SequenceNode {
				return false
			}
			matched++
		}
	}
	return matched > 0
}

func trimStrings(values []string) []string {
	trimmed := make([]string, len(values))
	for i, value := range values {
		trimmed[i] = strings.TrimSpace(value)
	}
	return trimmed
}

func yamlKind(kind yaml.Kind) string {
	switch kind {
	case yaml.DocumentNode:
		return "document"
	case yaml.SequenceNode:
		return "sequence"
	case yaml.MappingNode:
		return "mapping"
	case yaml.ScalarNode:
		return "scalar"
	case yaml.AliasNode:
		return "alias"
	default:
		return strconv.Itoa(int(kind))
	}
}
