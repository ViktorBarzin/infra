package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// keysHome points HOME at a temp dir holding ~/.config/agents/keys.env with
// the given text and mode, and clears the agent-tool variables.
func keysHome(t *testing.T, text string, mode os.FileMode) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	for _, k := range []string{"MEMORY_API_KEY", "CLAUDE_MEMORY_API_KEY", "MEMORY_API_URL",
		"CLAUDE_MEMORY_API_URL", "PAGES_API_KEY"} {
		t.Setenv(k, "")
	}
	if text == "" {
		return home
	}
	dir := filepath.Join(home, ".config", "agents")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "keys.env")
	if err := os.WriteFile(path, []byte(text), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
	return home
}

func TestAgentEnvReadsKeysFile(t *testing.T) {
	keysHome(t, "# written by t3-provision-users\n\nMEMORY_API_KEY=mem-k\nPAGES_API_KEY=pages-k\n", 0o600)
	for name, want := range map[string]string{"MEMORY_API_KEY": "mem-k", "PAGES_API_KEY": "pages-k"} {
		got, err := agentEnv(name)
		if err != nil || got != want {
			t.Errorf("agentEnv(%s) = %q, %v; want %q", name, got, err, want)
		}
	}
}

func TestAgentEnvPrefersTheEnvironment(t *testing.T) {
	keysHome(t, "MEMORY_API_KEY=from-file\n", 0o600)
	t.Setenv("MEMORY_API_KEY", "from-env")
	if got, err := agentEnv("MEMORY_API_KEY"); err != nil || got != "from-env" {
		t.Fatalf("agentEnv = %q, %v; want from-env", got, err)
	}
}

func TestAgentEnvTakesTheFirstNameThatIsSet(t *testing.T) {
	keysHome(t, "MEMORY_API_KEY=plain\n", 0o600)
	if got, _ := agentEnv("CLAUDE_MEMORY_API_KEY", "MEMORY_API_KEY"); got != "plain" {
		t.Fatalf("agentEnv = %q, want plain", got)
	}
	t.Setenv("CLAUDE_MEMORY_API_KEY", "claude")
	if got, _ := agentEnv("CLAUDE_MEMORY_API_KEY", "MEMORY_API_KEY"); got != "claude" {
		t.Fatalf("agentEnv = %q, want claude (an env name beats the file)", got)
	}
}

func TestAgentEnvWithoutAFileIsEmpty(t *testing.T) {
	keysHome(t, "", 0)
	if got, err := agentEnv("MEMORY_API_KEY"); err != nil || got != "" {
		t.Fatalf("agentEnv = %q, %v; want empty, nil", got, err)
	}
}

func TestKeysFileReadableByOthersIsRefused(t *testing.T) {
	keysHome(t, "MEMORY_API_KEY=mem-k\n", 0o644)
	got, err := agentEnv("MEMORY_API_KEY")
	if err == nil || got != "" {
		t.Fatalf("agentEnv = %q, %v; want a refusal", got, err)
	}
	if !strings.Contains(err.Error(), "0644") || !strings.Contains(err.Error(), "chmod 600") {
		t.Fatalf("the refusal should name the mode and the fix: %v", err)
	}
}

func TestKeysFileIgnoresLinesThatAreNotAssignments(t *testing.T) {
	keysHome(t, "junk\n=nokey\nlower=x\n  # comment\nPAGES_API_KEY=a=b\n", 0o600)
	if got, _ := agentEnv("PAGES_API_KEY"); got != "a=b" {
		t.Fatalf("agentEnv = %q, want a=b (the value is the rest of the line)", got)
	}
	if got, _ := agentEnv("lower"); got != "" {
		t.Fatalf("a lower-case name is not a key: %q", got)
	}
}

func TestKeysFileYieldsOnlyTheAgentToolKeys(t *testing.T) {
	home := keysHome(t, "ANTHROPIC_API_KEY=leak\nOPENAI_API_KEY=o\nCLAUDE_MEMORY_API_KEY=old\n"+
		"MEMORY_API_KEY=mk\nMEMORY_API_URL=mu\nPAGES_API_KEY=pk\nPAGES_API_URL=pu\n", 0o600)
	vals, err := readAgentKeys(filepath.Join(home, ".config", "agents", "keys.env"))
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"MEMORY_API_KEY": "mk", "MEMORY_API_URL": "mu",
		"PAGES_API_KEY": "pk", "PAGES_API_URL": "pu"}
	if len(vals) != len(want) {
		t.Fatalf("readAgentKeys = %v, want only %v", vals, want)
	}
	for k, v := range want {
		if vals[k] != v {
			t.Fatalf("readAgentKeys[%s] = %q, want %q", k, vals[k], v)
		}
	}
	t.Setenv("ANTHROPIC_API_KEY", "")
	if got, _ := agentEnv("ANTHROPIC_API_KEY"); got != "" {
		t.Fatalf("agentEnv(ANTHROPIC_API_KEY) = %q from keys.env; want empty", got)
	}
}

func TestMemoryClientReadsTheKeysFile(t *testing.T) {
	keysHome(t, "MEMORY_API_KEY=mem-k\n", 0o600)
	c, err := newMemoryClient()
	if err != nil || c.key != "mem-k" {
		t.Fatalf("newMemoryClient = %+v, %v", c, err)
	}
	keysHome(t, "", 0)
	if _, err := newMemoryClient(); err == nil || !strings.Contains(err.Error(), "no memory API key") ||
		!strings.Contains(err.Error(), "keys.env") {
		t.Fatalf("no key anywhere should name both places: %v", err)
	}
}

func TestPagesClientReadsTheKeysFile(t *testing.T) {
	keysHome(t, "PAGES_API_KEY=pages-k\n", 0o600)
	c, err := newPagesClient()
	if err != nil || c.key != "pages-k" {
		t.Fatalf("newPagesClient = %+v, %v", c, err)
	}
	keysHome(t, "PAGES_API_KEY=pages-k\n", 0o640)
	if _, err := newPagesClient(); err == nil || !strings.Contains(err.Error(), "chmod 600") {
		t.Fatalf("a group-readable file should be refused: %v", err)
	}
}

func TestMemoryBaseFromTheKeysFile(t *testing.T) {
	keysHome(t, "MEMORY_API_URL=https://m.example/\n", 0o600)
	if got := resolveMemoryBase(); got != "https://m.example" {
		t.Fatalf("resolveMemoryBase = %q", got)
	}
}
