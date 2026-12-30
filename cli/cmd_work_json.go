package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
)

// `work land` ends in one of these outcomes. A build pool lands through one
// small agent that runs `homelab work land --json` and returns what it printed,
// because a Workflow script cannot run a command itself; the script then
// spawns a fixer only for a conflict or a failed check. Before this, every land
// in a pool was a full agent that merged, verified, polled and read logs
// (537 of them at about $3.90 each in one three-week run, 2026-12).
const (
	landOutcomeLanded       = "landed"        // on master, CI green or nothing to watch
	landOutcomeConflict     = "conflict"      // merging master stopped on conflicts; nothing pushed
	landOutcomeVerifyFailed = "verify-failed" // the land checks failed; nothing pushed
	landOutcomeCIFailed     = "ci-failed"     // on master, but its pipeline (or infra apply) failed
	landOutcomeCIPending    = "ci-pending"    // on master; --timeout ran out while CI still ran
	landOutcomeNotLanded    = "not-landed"    // anything else that stopped the land
)

// Exit codes per outcome, so a caller can branch without parsing. 1 stays the
// generic failure every homelab verb uses.
const (
	exitLandNotLanded    = 1
	exitLandConflict     = 3
	exitLandVerifyFailed = 4
	exitLandCIFailed     = 5
	exitLandCIPending    = 6
)

// landResult is the one line `work land --json` prints on stdout.
type landResult struct {
	Outcome   string   `json:"outcome"`
	Landed    bool     `json:"landed"`
	Branch    string   `json:"branch,omitempty"`
	SHA       string   `json:"sha,omitempty"`
	Worktree  string   `json:"worktree,omitempty"`
	Conflicts []string `json:"conflicts,omitempty"`
	Message   string   `json:"message,omitempty"`
}

func (r landResult) exitCode() int {
	switch r.Outcome {
	case landOutcomeLanded:
		return 0
	case landOutcomeConflict:
		return exitLandConflict
	case landOutcomeVerifyFailed:
		return exitLandVerifyFailed
	case landOutcomeCIFailed:
		return exitLandCIFailed
	case landOutcomeCIPending:
		return exitLandCIPending
	}
	return exitLandNotLanded
}

// verifyFailedError marks a land stopped by its own checks, as opposed to git
// or the network.
type verifyFailedError struct{ err error }

func (e *verifyFailedError) Error() string { return e.err.Error() }
func (e *verifyFailedError) Unwrap() error { return e.err }

// exitCodeError carries a verb's exit code to main. It is a concrete type on
// purpose: *exec.ExitError also has ExitCode(), and a child's exit code must
// not leak out as homelab's own.
type exitCodeError struct {
	code int
	err  error
}

func (e *exitCodeError) Error() string { return e.err.Error() }
func (e *exitCodeError) Unwrap() error { return e.err }

// exitCodeOf is the process exit code main uses for a verb's error.
func exitCodeOf(err error) int {
	if err == nil {
		return 0
	}
	var ec *exitCodeError
	if errors.As(err, &ec) {
		return ec.code
	}
	return 1
}

// finishLand turns a land's result into the verb's error and, with --json,
// prints the result to out. A failed outcome keeps its message on stderr
// through main, so a person reading a --json run still sees why.
func finishLand(res landResult, err error, asJSON bool, out *os.File) error {
	if err != nil && res.Message == "" {
		res.Message = err.Error()
	}
	if asJSON {
		b, _ := json.Marshal(res)
		fmt.Fprintln(out, string(b))
	}
	if code := res.exitCode(); code != 0 {
		if err == nil {
			err = errors.New(res.Message)
		}
		return &exitCodeError{code: code, err: err}
	}
	return nil
}
