package main

import (
	"strings"
	"testing"
)

// `homelab <group>`, `homelab <group> --help` and `homelab <group> help` list
// the group's verbs and succeed, instead of `unknown command: "ci --help"`.
func TestGroupHelpListsVerbs(t *testing.T) {
	reg := []Command{
		{Path: []string{"ci", "status"}, Tier: TierRead, Summary: "pipeline status"},
		{Path: []string{"ci", "watch"}, Tier: TierRead, Summary: "watch a pipeline"},
		{Path: []string{"ha", "yiko", "drive", "stop"}, Tier: TierWrite, Summary: "stop the robot"},
		{Path: []string{"tf", "plan"}, Tier: TierRead, Summary: "plan a stack"},
	}
	for _, args := range [][]string{{"ci"}, {"ci", "--help"}, {"ci", "-h"}, {"ci", "help"}} {
		out, ok := groupHelp(reg, args)
		if !ok {
			t.Fatalf("%v: not treated as group help", args)
		}
		if !strings.Contains(out, "ci status") || !strings.Contains(out, "ci watch") || strings.Contains(out, "tf plan") {
			t.Fatalf("%v: wrong listing:\n%s", args, out)
		}
		if err := dispatch(reg, args); err != nil {
			t.Fatalf("dispatch %v: %v", args, err)
		}
	}
	if out, ok := groupHelp(reg, []string{"ha", "yiko"}); !ok || !strings.Contains(out, "ha yiko drive stop") {
		t.Fatalf("nested group: ok=%v\n%s", ok, out)
	}
	for _, args := range [][]string{{"ci", "bogus"}, {"bogus"}, {"ci", "status", "--help"}} {
		if _, ok := groupHelp(reg, args); ok {
			t.Fatalf("%v: must not be group help", args)
		}
	}
	if err := dispatch(reg, []string{"ci", "bogus"}); err == nil {
		t.Fatal("an unknown verb in a group must still fail")
	}
}

// Bare `homelab tf` lists tf's verbs from the real registry.
func TestBareTfListsTfVerbs(t *testing.T) {
	out, ok := groupHelp(buildRegistry(), []string{"tf"})
	if !ok || !strings.Contains(out, "tf plan") || !strings.Contains(out, "tf apply") {
		t.Fatalf("bare tf: ok=%v\n%s", ok, out)
	}
}
