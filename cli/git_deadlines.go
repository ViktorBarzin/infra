package main

import (
	"os"
	"os/exec"
	"strings"
)

// sshDeadlines bound a git remote over ssh: 15 s to connect and read the
// server's banner, and 60 s (4 keepalives 15 s apart) of silence from a
// server mid-transfer. Without them a fetch from a blackholed host took
// 132 s per try, and one from a host that accepts and never answers hung
// until killed.
const sshDeadlines = "ssh -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

// httpLowSpeed* end an https transfer that moved under 1,000 bytes a second
// for 60 s. git (2.43) has no connect timeout for https, so a blackholed
// https host still waits for the kernel's SYN timeout, about 130 s.
const (
	httpLowSpeedLimit = "1000"
	httpLowSpeedTime  = "60"
)

// gitRemoteEnv is the environment for one git command that talks to a
// remote: homelab's own environment plus gitDeadlineVars. Only those commands
// get it; homelab's environment itself is not changed.
func gitRemoteEnv(dir string) []string {
	return append(os.Environ(), gitDeadlineVars(dir)...)
}

// gitDeadlineVars are the deadline variables, as NAME=value, for a git
// command run in dir ("" for none), less those the user chose for themselves.
func gitDeadlineVars(dir string) []string {
	var out []string
	for k, v := range gitDeadlineEnv(os.Getenv, gitConfigured(dir)) {
		out = append(out, k+"="+v)
	}
	return out
}

// gitDeadlineEnv is the environment to add. A choice the user already made
// wins: their own GIT_SSH_COMMAND, GIT_SSH or core.sshCommand keeps their
// ssh, and their own low-speed setting keeps their http cutoff.
func gitDeadlineEnv(getenv func(string) string, configured map[string]bool) map[string]string {
	env := map[string]string{}
	if getenv("GIT_SSH_COMMAND") == "" && getenv("GIT_SSH") == "" && !configured["core.sshcommand"] {
		env["GIT_SSH_COMMAND"] = sshDeadlines
	}
	if getenv("GIT_HTTP_LOW_SPEED_LIMIT") == "" && getenv("GIT_HTTP_LOW_SPEED_TIME") == "" &&
		!configured["http.lowspeedlimit"] && !configured["http.lowspeedtime"] {
		env["GIT_HTTP_LOW_SPEED_LIMIT"] = httpLowSpeedLimit
		env["GIT_HTTP_LOW_SPEED_TIME"] = httpLowSpeedTime
	}
	return env
}

// gitConfigured lists which of the keys gitDeadlineEnv defers to are set in
// git config as seen from dir (system, global, and dir's repo), lower-cased
// as git prints them.
func gitConfigured(dir string) map[string]bool {
	args := []string{"config", "--get-regexp", `^(core\.sshcommand|http\.lowspeed(limit|time))$`}
	if dir != "" {
		args = append([]string{"-C", dir}, args...)
	}
	out, _ := exec.Command("git", args...).Output()
	set := map[string]bool{}
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if k, _, _ := strings.Cut(line, " "); k != "" {
			set[strings.ToLower(k)] = true
		}
	}
	return set
}

// gitRemoteStream is gitStream for a git command that talks to a remote.
func gitRemoteStream(repoRoot string, cryptFlags []string, args ...string) error {
	full := append(append([]string{}, cryptFlags...), append([]string{"-C", repoRoot}, args...)...)
	cmd := exec.Command("git", full...)
	cmd.Env = gitRemoteEnv(repoRoot)
	cmd.Stdout, cmd.Stderr, cmd.Stdin = os.Stdout, os.Stderr, os.Stdin
	return cmd.Run()
}
