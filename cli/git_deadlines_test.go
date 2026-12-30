package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The ssh a real `git fetch` runs through gitFetchRetry: homelab's deadlines
// when the user chose nothing, else the user's own GIT_SSH_COMMAND or
// core.sshCommand untouched. homelab's own environment never changes.
func TestGitFetchUsesTheUsersOwnSSHElseTheDeadlines(t *testing.T) {
	bin := t.TempDir()
	log := filepath.Join(t.TempDir(), "ssh.log")
	// An ssh on PATH, and a user's own ssh, that record how they were run.
	for name, tag := range map[string]string{"ssh": "homelab-ssh", "my-ssh": "user-ssh"} {
		script := "#!/bin/sh\necho \"" + tag + " $*\" >> " + log + "\nexit 1\n"
		if err := os.WriteFile(filepath.Join(bin, name), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	userSSH := filepath.Join(bin, "my-ssh")

	cases := []struct {
		name      string
		env       map[string]string
		repoConf  []string
		want, not string
	}{
		{"no choice of the user's", nil, nil, "homelab-ssh -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4", "user-ssh"},
		{"GIT_SSH_COMMAND", map[string]string{"GIT_SSH_COMMAND": userSSH}, nil, "user-ssh", "ConnectTimeout"},
		{"core.sshCommand", nil, []string{"core.sshCommand", userSSH}, "user-ssh", "ConnectTimeout"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			t.Setenv("GIT_CONFIG_NOSYSTEM", "1")
			t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
			unsetenv(t, "GIT_SSH_COMMAND")
			unsetenv(t, "GIT_SSH")
			for k, v := range c.env {
				t.Setenv(k, v)
			}
			os.Remove(log)
			dir, run := scratchRepo(t)
			run("remote", "add", "origin", "ssh://git@127.0.0.1/x.git")
			if c.repoConf != nil {
				run(append([]string{"config"}, c.repoConf...)...)
			}
			if err := gitFetchRetry(dir, nil, "origin", 1, 0); err == nil {
				t.Fatal("fetch from the recording ssh must fail")
			}
			got, _ := os.ReadFile(log)
			if !strings.Contains(string(got), c.want) || strings.Contains(string(got), c.not) {
				t.Errorf("ssh ran as %q, want %q and not %q", got, c.want, c.not)
			}
			if v := os.Getenv("GIT_SSH_COMMAND"); v != c.env["GIT_SSH_COMMAND"] {
				t.Errorf("homelab's own GIT_SSH_COMMAND changed to %q", v)
			}
		})
	}
}

// A low-speed cutoff the user set, in the environment or in git config,
// keeps homelab's out of the remote command's environment.
func TestGitDeadlineVarsKeepTheUsersLowSpeedSetting(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("GIT_CONFIG_NOSYSTEM", "1")
	unsetenv(t, "GIT_HTTP_LOW_SPEED_TIME")
	unsetenv(t, "GIT_HTTP_LOW_SPEED_LIMIT")
	dir, run := scratchRepo(t)
	has := func(vars []string) bool { return strings.Contains(strings.Join(vars, " "), "GIT_HTTP_LOW_SPEED") }
	if !has(gitDeadlineVars(dir)) {
		t.Fatal("no setting of the user's: want the low-speed cutoff")
	}
	run("config", "http.lowSpeedTime", "5")
	if vars := gitDeadlineVars(dir); has(vars) {
		t.Errorf("http.lowSpeedTime in git config, yet homelab adds %v", vars)
	}
	if _, err := exec.Command("git", "-C", dir, "config", "--unset", "http.lowSpeedTime").CombinedOutput(); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GIT_HTTP_LOW_SPEED_TIME", "5")
	if vars := gitDeadlineVars(dir); has(vars) {
		t.Errorf("GIT_HTTP_LOW_SPEED_TIME set, yet homelab adds %v", vars)
	}
}

// unsetenv removes k for one test; git treats an empty variable as set.
func unsetenv(t *testing.T, k string) {
	t.Setenv(k, "")
	os.Unsetenv(k)
}
