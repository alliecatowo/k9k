package config

import "strings"

// Alias is one K9s aliases.yaml entry. Target is K9s' GVR-or-alias string,
// for example "apps/v1/deployments" or another configured alias.
type Alias struct {
	Name   string `json:"name"`
	Target string `json:"target"`
}

// Hotkey is one K9s hotKeys entry. Shortcut corresponds to K9s' shortCut
// YAML spelling; the Go name is normalized for callers.
type Hotkey struct {
	Name        string `json:"name"`
	Shortcut    string `json:"shortcut"`
	Override    bool   `json:"override"`
	Description string `json:"description"`
	Command     string `json:"command"`
	KeepHistory bool   `json:"keepHistory"`
}

// Plugin is the native representation of a K9s plugin declaration. Confirm
// remains a pointer because K9s distinguishes an omitted confirm value from
// an explicit false value.
type Plugin struct {
	Name            string   `json:"name"`
	Scopes          []string `json:"scopes"`
	Shortcut        string   `json:"shortcut"`
	Override        bool     `json:"override"`
	Description     string   `json:"description"`
	Command         string   `json:"command"`
	Args            []string `json:"args"`
	Background      bool     `json:"background"`
	OverwriteOutput bool     `json:"overwriteOutput,omitempty"`
	Confirm         *bool    `json:"confirm,omitempty"`
	Dangerous       bool     `json:"dangerous"`
	HasInputs       bool     `json:"hasInputs,omitempty"`
	HasPipes        bool     `json:"hasPipes,omitempty"`
}

// ShouldConfirm mirrors K9s' behaviour: explicit confirm values win; when
// omitted, confirmation defaults to true if input controls are configured.
func (p Plugin) ShouldConfirm() bool {
	if p.Confirm != nil {
		return *p.Confirm
	}
	return p.HasInputs
}

// AppliesTo reports K9s scope eligibility. A scope of "all" applies to every
// resource; all other scopes are exact aliases, as in K9s' action binding.
func (p Plugin) AppliesTo(aliases ...string) bool {
	for _, scope := range p.Scopes {
		if scope == "all" {
			return true
		}
		for _, alias := range aliases {
			if scope == alias {
				return true
			}
		}
	}
	return false
}

// View is one K9s custom-view entry, keyed by its GVR (optionally followed by
// @namespace or @namespace-regexp). Columns retain their declared order.
type View struct {
	Key        string   `json:"key"`
	Columns    []string `json:"columns"`
	SortColumn string   `json:"sortColumn"`
}

// Jump mirrors K9s jumps.yaml. SourceGVR identifies the selected resource;
// target and selectors are applied by the native browser when the user invokes
// the configured jump.
type Jump struct {
	SourceGVR       string `json:"sourceGVR"`
	TargetGVR       string `json:"targetGVR"`
	LabelSelector   string `json:"labelSelector"`
	FieldSelector   string `json:"fieldSelector"`
	TargetNamespace string `json:"targetNamespace"`
}

// Sort parses K9s' sortColumn syntax: column-name:asc or column-name:desc.
// Whitespace around the separator is trimmed and direction matching is
// case-insensitive.
func (v View) Sort() (column string, ascending bool, err error) {
	if strings.TrimSpace(v.SortColumn) == "" {
		return "", false, ErrNoSortColumn
	}
	col, dir, found := strings.Cut(v.SortColumn, ":")
	if !found || strings.Contains(dir, ":") {
		return "", false, &SortColumnError{Value: v.SortColumn}
	}
	col = strings.TrimSpace(col)
	dir = strings.ToLower(strings.TrimSpace(dir))
	if col == "" {
		return "", false, &SortColumnError{Value: v.SortColumn}
	}
	switch dir {
	case "asc":
		return col, true, nil
	case "desc":
		return col, false, nil
	default:
		return "", false, &SortColumnError{Value: v.SortColumn}
	}
}
