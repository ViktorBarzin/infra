package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

// mtNode runs a command as root on the Precision. The real one goes over
// ssh with sudo -n, the documented access path (docs/runbooks/physical-node.md).
type mtNode interface {
	Run(ctx context.Context, argv ...string) (string, error)
}

// mtNodeArgv builds the ssh argv for argv on target. The remote side joins
// the words with spaces and hands them to a shell, so every word is quoted.
func mtNodeArgv(target string, argv []string) []string {
	out := []string{"-o", "BatchMode=yes", "-o", "ConnectTimeout=10", target, "sudo", "-n"}
	for _, a := range argv {
		out = append(out, shellQuote(a))
	}
	return out
}

// mtNodeUnreachable is the error when ssh cannot reach the Precision at
// all (ssh exit 255), as opposed to a command that failed on it. Only this
// one means the box is down.
type mtNodeUnreachable struct{ err error }

func (e *mtNodeUnreachable) Error() string { return "the Precision is unreachable: " + e.err.Error() }
func (e *mtNodeUnreachable) Unwrap() error { return e.err }

// mtSSHNode is the real mtNode.
type mtSSHNode struct {
	Target string // user@host from maintenance-apps.yaml precision.ssh
}

func (n mtSSHNode) Run(ctx context.Context, argv ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "ssh", mtNodeArgv(n.Target, argv)...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		err = fmt.Errorf("ssh %s %s: %w: %s", n.Target, strings.Join(argv, " "), err, strings.TrimSpace(stderr.String()))
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == 255 {
			return stdout.String(), &mtNodeUnreachable{err}
		}
		return stdout.String(), err
	}
	return stdout.String(), nil
}
