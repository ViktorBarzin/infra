package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"
)

// Tier classifies whether a command observes (read) or mutates (write) state.
// v0.1 allows everything; the tier is recorded so a classifier hook can gate
// writes later without restructuring (see docs/adr/0005).
type Tier string

const (
	TierRead  Tier = "read"
	TierWrite Tier = "write"
)

// Command is one homelab verb. Path is the token sequence that selects it,
// e.g. ["claim"] or ["tf", "plan"]. Run receives the args after the path.
type Command struct {
	Path    []string
	Tier    Tier
	Summary string
	Run     func(args []string) error
}

// dispatch routes args to the command whose Path is the longest matching prefix
// of args, passing the remaining args to its Run.
func dispatch(reg []Command, args []string) error {
	best := -1
	bestLen := 0
	for i, c := range reg {
		if len(c.Path) > len(args) {
			continue
		}
		match := true
		for j, p := range c.Path {
			if args[j] != p {
				match = false
				break
			}
		}
		if match && len(c.Path) >= bestLen {
			best = i
			bestLen = len(c.Path)
		}
	}
	if best < 0 {
		if out, ok := groupHelp(reg, args); ok {
			fmt.Print(out)
			return nil
		}
		return fmt.Errorf("unknown command: %q", strings.Join(args, " "))
	}
	matched := reg[best]
	runErr := matched.Run(args[bestLen:])
	emitUsage(matched.name(), runErr) // best-effort usage telemetry; never affects the command
	return runErr
}

// groupHelp lists a verb group's verbs for `homelab <group>`, `homelab
// <group> --help` and `homelab <group> help`, the same lines as the manifest.
// ok=false when args, less one trailing help token, are not a strict prefix of
// some verb's path. Without it those forms failed with `unknown command`,
// which reads as the verb not existing (about 1,500 failures in 90 days).
func groupHelp(reg []Command, args []string) (string, bool) {
	group := args
	if n := len(group); n > 0 {
		switch group[n-1] {
		case "-h", "--help", "help":
			group = group[:n-1]
		}
	}
	if len(group) == 0 {
		return "", false
	}
	var verbs []Command
	for _, c := range reg {
		if len(c.Path) > len(group) && slices.Equal(c.Path[:len(group)], group) {
			verbs = append(verbs, c)
		}
	}
	if len(verbs) == 0 {
		return "", false
	}
	var b strings.Builder
	fmt.Fprintf(&b, "homelab %s verbs:\n", strings.Join(group, " "))
	for _, line := range strings.Split(strings.TrimRight(manifestText(verbs), "\n"), "\n") {
		b.WriteString("  homelab " + line + "\n")
	}
	return b.String(), true
}

// name is the space-joined verb path, e.g. "tf plan".
func (c Command) name() string { return strings.Join(c.Path, " ") }

// sortedByName returns a copy of reg ordered by verb path for stable output.
func sortedByName(reg []Command) []Command {
	out := make([]Command, len(reg))
	copy(out, reg)
	sort.Slice(out, func(i, j int) bool { return out[i].name() < out[j].name() })
	return out
}

// manifestText renders one aligned line per command: "<path>  <tier>  <summary>".
// This is the cheap progressive-discovery entrypoint (see docs/adr/0004).
func manifestText(reg []Command) string {
	cmds := sortedByName(reg)
	width := 0
	for _, c := range cmds {
		if n := len(c.name()); n > width {
			width = n
		}
	}
	var b strings.Builder
	for _, c := range cmds {
		fmt.Fprintf(&b, "%-*s  %-5s  %s\n", width, c.name(), c.Tier, c.Summary)
	}
	return b.String()
}

// manifestJSON renders the registry as a JSON array of {command, tier, summary}
// so agents can parse the full surface in one call.
func manifestJSON(reg []Command) (string, error) {
	type entry struct {
		Command string `json:"command"`
		Tier    string `json:"tier"`
		Summary string `json:"summary"`
	}
	entries := make([]entry, 0, len(reg))
	for _, c := range sortedByName(reg) {
		entries = append(entries, entry{Command: c.name(), Tier: string(c.Tier), Summary: c.Summary})
	}
	b, err := json.MarshalIndent(entries, "", "  ")
	if err != nil {
		return "", err
	}
	return string(b), nil
}
