package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

// `homelab etcd watch` streams etcd events for a fixed time without leaving a
// process behind in the etcd container.
//
// A process that `kubectl exec` starts keeps running in the container after
// kubectl ends (a local `timeout`, Ctrl-C, a closed agent session), and the
// etcd image has no shell and no `timeout` to bound it from inside. On
// 2026-12-27 and 12-28 eight `etcdctl watch --prefix /` runs from agents'
// write-mix measurements were left that way; nothing read their output, they
// held up to 5.7 GiB on k8s-master and fired NodeLowFreeMemory.
//
// This verb runs etcdctl's interactive watch (`watch -i`), which reads its
// watch request from stdin and exits when stdin ends. The verb owns that stdin:
// it closes it after --seconds, on Ctrl-C, or by dying, and containerd then
// closes the process's stdin too, so etcdctl's life is tied to this client's.
// Checked on 2026-12-30 with etcd 3.6.6 in a test pod: kubectl killed with
// SIGKILL while stdin was open left no etcdctl behind; a plain watch did.
// The agent hook etcd-exec-guard refuses the plain form and points here.

// The etcd static pod. Variables so a test can point the verb at a test pod.
var (
	etcdNamespace = "kube-system"
	etcdPod       = "etcd-k8s-master"
)

const (
	etcdMaxSeconds = 3600
	// etcdctl's exit when its interactive stdin ends: the normal end here.
	etcdctlEOFExit = 3
	etcdctlEOFMsg  = "error reading watch request line: EOF"
)

var etcdctlTLS = []string{
	"--endpoints=https://127.0.0.1:2379",
	"--cacert=/etc/kubernetes/pki/etcd/ca.crt",
	"--cert=/etc/kubernetes/pki/etcd/server.crt",
	"--key=/etc/kubernetes/pki/etcd/server.key",
}

func etcdCommands() []Command {
	return []Command{
		{Path: []string{"etcd", "watch"}, Tier: TierRead,
			Summary: "stream etcd events as JSON for a bounded time: etcd watch [--seconds 120] [--prefix /]; never leaves an etcdctl behind",
			Run:     etcdWatch},
	}
}

func etcdWatchArgs() []string {
	a := []string{"-n", etcdNamespace, "exec", "-i", etcdPod, "-c", "etcd", "--", "etcdctl"}
	a = append(a, etcdctlTLS...)
	return append(a, "-w", "json", "watch", "-i")
}

func etcdWatch(args []string) error {
	fs := flag.NewFlagSet("etcd watch", flag.ContinueOnError)
	seconds := fs.Int("seconds", 120, "how long to watch, 1 to 3600")
	prefix := fs.String("prefix", "/", "key prefix to watch")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *seconds < 1 || *seconds > etcdMaxSeconds {
		return fmt.Errorf("--seconds must be 1 to %d, got %d", etcdMaxSeconds, *seconds)
	}
	if *prefix == "" || strings.ContainsAny(*prefix, " \t\n") {
		return fmt.Errorf("--prefix must be one key prefix without spaces, got %q", *prefix)
	}
	cmd := exec.Command("kubectl", etcdWatchArgs()...)
	cmd.Stdout = os.Stdout
	var stderr bytes.Buffer
	cmd.Stderr = &stderr

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(stop)
	fmt.Fprintf(os.Stderr, "etcd watch: prefix %s for %ds (JSON lines on stdout)\n", *prefix, *seconds)
	err := runWithBoundedStdin(cmd, "watch --prefix "+*prefix+"\n", time.Duration(*seconds)*time.Second, stop)
	return etcdWatchResult(err, stderr.String())
}

// runWithBoundedStdin starts cmd, writes first to its stdin and keeps stdin
// open until d passes or stop fires, then closes it and waits for cmd to end.
func runWithBoundedStdin(cmd *exec.Cmd, first string, d time.Duration, stop <-chan os.Signal) error {
	in, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	if _, err := io.WriteString(in, first); err != nil {
		in.Close()
		return <-done
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case err := <-done: // ended on its own: a bad prefix, a lost connection
		in.Close()
		return err
	case <-timer.C:
	case <-stop:
	}
	in.Close()
	return <-done
}

// etcdWatchResult maps etcdctl's end-of-stdin exit to success and reports
// any other failure with kubectl's stderr.
func etcdWatchResult(err error, stderr string) error {
	if err == nil {
		return nil
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == etcdctlEOFExit && strings.Contains(stderr, etcdctlEOFMsg) {
		return nil
	}
	return fmt.Errorf("etcd watch: %v\n%s", err, strings.TrimSpace(stderr))
}
