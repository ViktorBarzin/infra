package main

// How the gate holds a waiting command: the cgroup v2 freezer.
//
// The kernel side never stops anything. When the daemon decides a heavy
// command must wait, it makes a child cgroup of the command's own cgroup,
// freezes it, and moves the command and the processes it has started into it.
// On admission it thaws the child, moves the processes back and removes it.
//
// Why not SIGSTOP, as until 2026-12-28: a stopped child is reported to its
// parent. Claude Code's shell snapshot turns job control on (set -o monitor),
// so bash saw a held build as a stopped job, ran the next step at once and
// killed the job when it exited (infra#359). A frozen task is not reported to
// its parent: bash keeps waiting until the thaw. Checked on the devvm,
// kernel 6.8.
//
// A child of the command's own cgroup keeps the memory and IO accounting of
// its scope, and needs no record outside the cgroup tree: release-all finds
// every hold by its name. The command runs for the few milliseconds between
// its exec and the freeze.

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

const (
	holdPrefix = "build-gate-hold-"
	cgroupRoot = "/sys/fs/cgroup"
)

// freezer holds and thaws processes under a cgroup v2 mount.
type freezer struct {
	root string // /sys/fs/cgroup
}

// cgroupOf is the cgroup v2 path of pid, relative to the mount.
func (f freezer) cgroupOf(pid int) (string, error) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/cgroup", pid))
	if err != nil {
		return "", err
	}
	for _, line := range strings.Split(string(b), "\n") {
		if rest, ok := strings.CutPrefix(line, "0::"); ok {
			return rest, nil
		}
	}
	return "", fmt.Errorf("pid %d: no cgroup v2 entry", pid)
}

// children lists the direct children of every thread of pid.
func children(pid int) []int {
	tasks, _ := os.ReadDir(fmt.Sprintf("/proc/%d/task", pid))
	var out []int
	for _, t := range tasks {
		b, err := os.ReadFile(fmt.Sprintf("/proc/%d/task/%s/children", pid, t.Name()))
		if err != nil {
			continue
		}
		for _, f := range strings.Fields(string(b)) {
			if c, err := strconv.Atoi(f); err == nil {
				out = append(out, c)
			}
		}
	}
	return out
}

// tree is pid and every process below it.
func tree(pid int) []int {
	out := []int{pid}
	for i := 0; i < len(out) && len(out) < 4096; i++ {
		out = append(out, children(out[i])...)
	}
	return out
}

func write(path, value string) error {
	return os.WriteFile(path, []byte(value), 0)
}

// Hold freezes pid and the processes it started that share its cgroup.
func (f freezer) Hold(pid int) error {
	cg, err := f.cgroupOf(pid)
	if err != nil {
		return err
	}
	if strings.HasPrefix(filepath.Base(cg), holdPrefix) {
		return nil // already held
	}
	dir := filepath.Join(f.root, cg, holdPrefix+strconv.Itoa(pid))
	if err := os.Mkdir(dir, 0o755); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	if err := write(filepath.Join(dir, "cgroup.freeze"), "1"); err != nil {
		_ = os.Remove(dir)
		return err
	}
	if err := write(filepath.Join(dir, "cgroup.procs"), strconv.Itoa(pid)); err != nil {
		_ = os.Remove(dir)
		return err
	}
	// pid is frozen now and forks nothing more. Children it started before
	// the move follow; a few rounds catch the ones they started meanwhile.
	for round := 0; round < 4; round++ {
		moved := 0
		for _, p := range tree(pid)[1:] {
			if c, err := f.cgroupOf(p); err == nil && c == cg {
				if write(filepath.Join(dir, "cgroup.procs"), strconv.Itoa(p)) == nil {
					moved++
				}
			}
		}
		if moved == 0 {
			break
		}
	}
	return nil
}

// Held is true while pid sits in a frozen hold.
func (f freezer) Held(pid int) bool {
	cg, err := f.cgroupOf(pid)
	if err != nil || !strings.HasPrefix(filepath.Base(cg), holdPrefix) {
		return false
	}
	b, err := os.ReadFile(filepath.Join(f.root, cg, "cgroup.freeze"))
	return err == nil && strings.TrimSpace(string(b)) == "1"
}

// Resume thaws pid's hold, if it has one, and removes it.
func (f freezer) Resume(pid int) error {
	cg, err := f.cgroupOf(pid)
	if err != nil {
		return err
	}
	if !strings.HasPrefix(filepath.Base(cg), holdPrefix) {
		return nil // never held
	}
	return f.thaw(filepath.Join(f.root, cg))
}

// thaw unfreezes a hold, moves its processes back to the parent and removes
// it. A process that cannot move back stays in the thawed hold, which is
// still inside its scope.
func (f freezer) thaw(dir string) error {
	if err := write(filepath.Join(dir, "cgroup.freeze"), "0"); err != nil {
		return err
	}
	parent := filepath.Join(filepath.Dir(dir), "cgroup.procs")
	if b, err := os.ReadFile(filepath.Join(dir, "cgroup.procs")); err == nil {
		for _, p := range strings.Fields(string(b)) {
			_ = write(parent, p) // ESRCH: it exited meanwhile
		}
	}
	// EBUSY: a process that ended as it was thawed is still exiting. The
	// empty, thawed directory is harmless, and systemd removes it with the
	// scope.
	if err := os.Remove(dir); err != nil && !errors.Is(err, syscall.EBUSY) {
		return err
	}
	return nil
}

// ThawAll thaws every hold under the mount: release-all's fail-open.
func (f freezer) ThawAll() (int, error) {
	var holds []string
	err := filepath.WalkDir(f.root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || !d.IsDir() {
			return nil
		}
		if strings.HasPrefix(d.Name(), holdPrefix) {
			holds = append(holds, path)
			return filepath.SkipDir
		}
		return nil
	})
	for _, h := range holds {
		_ = f.thaw(h)
	}
	return len(holds), err
}
