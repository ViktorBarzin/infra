package main

import (
	"bufio"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// The agent-tool keys of a devvm user (MEMORY_API_KEY, PAGES_API_KEY and
// the like) live in ~/.config/agents/keys.env, mode 0600, which
// t3-provision-users writes from Vault (docs/runbooks/devvm-credentials.md).
// Every harness runs homelab, so homelab reads the file itself: Claude Code,
// Pi and Codex need no copy of the keys in their own environment. A variable
// in the environment still wins.
//
// The file is one NAME=value per line; blank lines and lines starting with #
// are skipped, and the value is the rest of the line, unquoted. Only the
// names below count: the file must never hand homelab, or the shells that
// export it (claude-command-scope, agent-shell), a name such as
// ANTHROPIC_API_KEY that a nested harness would pick up.

var agentKeyNames = map[string]bool{
	"MEMORY_API_KEY": true, "MEMORY_API_URL": true,
	"PAGES_API_KEY": true, "PAGES_API_URL": true,
}

// agentKeysPath is ~/.config/agents/keys.env, or "" when there is no home.
func agentKeysPath() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, ".config", "agents", "keys.env")
}

// agentEnv returns the first of names set in the environment, else the first
// set in keys.env, else "". The error is a keys.env that cannot be trusted or
// read; a missing file is no error.
func agentEnv(names ...string) (string, error) {
	if v := firstEnv(names...); v != "" {
		return v, nil
	}
	vals, err := readAgentKeys(agentKeysPath())
	if err != nil {
		return "", err
	}
	for _, n := range names {
		if v := vals[n]; v != "" {
			return v, nil
		}
	}
	return "", nil
}

// readAgentKeys parses path. It refuses a file another user could read or
// one that is not the caller's: a key there may already have leaked, and
// homelab must not carry on as if it had not.
func readAgentKeys(path string) (map[string]string, error) {
	if path == "" {
		return nil, nil
	}
	f, err := os.Open(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	if perm := st.Mode().Perm(); perm&0o077 != 0 {
		return nil, fmt.Errorf("%s is mode %04o; it holds keys, so homelab reads it only when no one else can: chmod 600 %s",
			path, perm, path)
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok && int(sys.Uid) != os.Getuid() {
		return nil, fmt.Errorf("%s belongs to uid %d, not to you; homelab does not read it", path, sys.Uid)
	}
	vals := map[string]string{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		name, value, ok := strings.Cut(line, "=")
		if !ok || !agentKeyNames[name] {
			continue
		}
		vals[name] = value
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	return vals, nil
}
