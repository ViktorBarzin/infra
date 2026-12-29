package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// workCleanGrace is how long `work clean` waits after SIGTERM before it sends
// SIGKILL to what still runs in the worktree. A variable so tests can shorten it.
var workCleanGrace = 5 * time.Second

// stopWorktreeProcesses stops the current user's processes whose working
// directory is inside dir, including one whose directory was already deleted
// (the kernel then shows the path with " (deleted)" appended). On 2026-12-29 a
// dev server ran 4 hours on the devvm after its worktree was removed under it.
//
// It never stops itself or one of its ancestors: the shell or agent that ran
// `homelab work clean` may sit in the worktree.
func stopWorktreeProcesses(dir string) {
	if real, err := filepath.EvalSymlinks(dir); err == nil {
		dir = real
	}
	procs := processesIn(dir)
	if len(procs) == 0 {
		return
	}
	fmt.Printf("homelab: stopping %d process(es) still running in %s:\n", len(procs), dir)
	for _, pid := range procs {
		fmt.Printf("  pid %d: %s\n", pid, procCmdline(pid))
		syscall.Kill(pid, syscall.SIGTERM)
	}
	deadline := time.Now().Add(workCleanGrace)
	for time.Now().Before(deadline) {
		if len(processesIn(dir)) == 0 {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	for _, pid := range processesIn(dir) {
		fmt.Printf("  pid %d ignored SIGTERM for %s; sending SIGKILL\n", pid, workCleanGrace)
		syscall.Kill(pid, syscall.SIGKILL)
	}
}

// processesIn lists the pids of the current user's processes, other than this
// one and its ancestors, whose cwd is dir or below it.
func processesIn(dir string) []int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	spare := ancestors()
	uid := uint32(os.Getuid())
	var pids []int
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil || spare[pid] {
			continue
		}
		var st syscall.Stat_t
		if syscall.Stat(filepath.Join("/proc", e.Name()), &st) != nil || st.Uid != uid {
			continue
		}
		cwd, err := os.Readlink(filepath.Join("/proc", e.Name(), "cwd"))
		if err != nil {
			continue
		}
		cwd = strings.TrimSuffix(cwd, " (deleted)")
		if cwd == dir || strings.HasPrefix(cwd, dir+"/") {
			pids = append(pids, pid)
		}
	}
	return pids
}

// ancestors is this process and every process above it, up to pid 1.
func ancestors() map[int]bool {
	seen := map[int]bool{}
	for pid := os.Getpid(); pid > 1 && !seen[pid]; {
		seen[pid] = true
		status, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid))
		if err != nil {
			break
		}
		next := 0
		for _, line := range strings.Split(string(status), "\n") {
			if v, ok := strings.CutPrefix(line, "PPid:"); ok {
				next, _ = strconv.Atoi(strings.TrimSpace(v))
				break
			}
		}
		pid = next
	}
	return seen
}

func procCmdline(pid int) string {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid))
	if err != nil {
		return "?"
	}
	return strings.TrimSpace(strings.ReplaceAll(string(b), "\x00", " "))
}
