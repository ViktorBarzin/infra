package main

// The real Kernel: the pinned BPF maps, pidfds, signals and /proc. Nothing
// here reads the disk after start: /proc and bpffs are in memory, and
// /etc/passwd is read once before the event loop.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/cilium/ebpf"
	"github.com/cilium/ebpf/link"
	"golang.org/x/sys/unix"
)

const (
	rootAgent = 1 // ROOT_AGENT in gate.bpf.c
	rootClear = 2 // ROOT_CLEAR
	slotNone  = 255
	userHZ    = 100 // USER_HZ: /proc start times are in these ticks
)

// Pin names under the pin directory. The maps are pinned by name by
// cilium/ebpf from the LIBBPF_PIN_BY_NAME attribute.
const (
	pinExec = "link_exec"
	pinFork = "link_fork"
)

var mapPins = []string{"marks", "held", "holders", "candidates", "roots", "alive", "events", "drops"}

// startTicks converts the BPF start_boottime (ns) into /proc's starttime.
func startTicks(ns uint64) uint64 { return ns / (1_000_000_000 / userHZ) }

// parseStat reads /proc/<pid>/stat: state, ppid, pgrp and starttime.
func parseStat(line string) (ProcStat, uint64, error) {
	open, closing := strings.IndexByte(line, '('), strings.LastIndexByte(line, ')')
	if open < 0 || closing < open {
		return ProcStat{}, 0, fmt.Errorf("bad stat line")
	}
	f := strings.Fields(line[closing+1:])
	if len(f) < 20 || len(f[0]) != 1 {
		return ProcStat{}, 0, fmt.Errorf("bad stat line")
	}
	ppid, err1 := strconv.Atoi(f[1])
	pgid, err2 := strconv.Atoi(f[2])
	start, err3 := strconv.ParseUint(f[19], 10, 64)
	if err := errors.Join(err1, err2, err3); err != nil {
		return ProcStat{}, 0, err
	}
	return ProcStat{Comm: line[open+1 : closing], State: f[0][0], PPID: ppid, PGID: pgid}, start, nil
}

func readStat(pid int) (ProcStat, uint64, error) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return ProcStat{}, 0, err
	}
	return parseStat(string(b))
}

// parsePSI returns full avg10 of a /proc/pressure file.
func parsePSI(text string) (float64, error) {
	for _, line := range strings.Split(text, "\n") {
		if !strings.HasPrefix(line, "full ") {
			continue
		}
		for _, f := range strings.Fields(line) {
			if v, ok := strings.CutPrefix(f, "avg10="); ok {
				return strconv.ParseFloat(v, 64)
			}
		}
	}
	return 0, fmt.Errorf("no full avg10")
}

func splitArgv(b []byte) []string {
	s := strings.TrimRight(string(b), "\x00")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\x00")
}

func readCmdline(pid int) ([]string, error) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid))
	if err != nil {
		return nil, err
	}
	return splitArgv(b), nil
}

func readUID(pid int) (uint32, error) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid))
	if err != nil {
		return 0, err
	}
	for _, line := range strings.Split(string(b), "\n") {
		if rest, ok := strings.CutPrefix(line, "Uid:"); ok {
			f := strings.Fields(rest)
			if len(f) > 0 {
				uid, err := strconv.ParseUint(f[0], 10, 32)
				return uint32(uid), err
			}
		}
	}
	return 0, fmt.Errorf("no Uid line")
}

// userNames maps uids to names, read once at start.
type userNames map[uint32]string

func parsePasswd(text string) userNames {
	u := userNames{}
	for _, line := range strings.Split(text, "\n") {
		f := strings.Split(line, ":")
		if len(f) < 3 {
			continue
		}
		if uid, err := strconv.ParseUint(f[2], 10, 32); err == nil {
			u[uint32(uid)] = f[0]
		}
	}
	return u
}

func (u userNames) name(uid uint32) string {
	if n, ok := u[uid]; ok {
		return n
	}
	return fmt.Sprintf("uid%d", uid)
}

func commKey(comm string) [16]byte {
	var k [16]byte
	copy(k[:commLen], comm)
	return k
}

// rootEntries is the roots map: the agent roots plus tmux, which clears.
// A comm with an any-argv row matches any argv; otherwise its rows' needles
// are searched.
func rootEntries(roots []Root) map[[16]byte]gateRoot {
	out := map[[16]byte]gateRoot{commKey(ClearComm): {Action: rootClear}}
	anyArgv := map[string]bool{}
	for _, r := range roots {
		if r.Needle == "" {
			anyArgv[r.Comm] = true
		}
	}
	for _, r := range roots {
		key := commKey(r.Comm)
		e := out[key]
		e.Action = rootAgent
		if !anyArgv[r.Comm] {
			n := e.Needles
			for i := 0; i < len(r.Needle); i++ {
				e.Needle[n][i] = int8(r.Needle[i])
			}
			e.Len[n] = uint32(len(r.Needle))
			e.Needles = n + 1
		}
		out[key] = e
	}
	return out
}

// gateBPF is the loaded, pinned BPF side.
type gateBPF struct {
	objs   gateObjects
	pinDir string
}

// openBPF loads the programs, reusing pinned maps so marks, held entries
// and holders survive a daemon restart, fills the candidates and roots
// maps, and swaps the pinned links to the new programs. first is true when
// no maps were pinned before.
func openBPF(pinDir string, roots []Root) (*gateBPF, bool, error) {
	if err := os.MkdirAll(pinDir, 0o700); err != nil {
		return nil, false, err
	}
	_, statErr := os.Stat(filepath.Join(pinDir, "marks"))
	first := errors.Is(statErr, os.ErrNotExist)

	g := &gateBPF{pinDir: pinDir}
	opts := &ebpf.CollectionOptions{Maps: ebpf.MapOptions{PinPath: pinDir}}
	if err := loadGateObjects(&g.objs, opts); err != nil {
		var ve *ebpf.VerifierError
		if errors.As(err, &ve) {
			return nil, false, fmt.Errorf("verifier: %+v", ve)
		}
		return nil, false, err
	}
	if err := g.fillTables(roots); err != nil {
		g.objs.Close()
		return nil, false, err
	}
	for _, l := range []struct {
		pin  string
		prog *ebpf.Program
	}{{pinFork, g.objs.GateFork}, {pinExec, g.objs.GateExec}} {
		if err := swapLink(filepath.Join(pinDir, l.pin), l.prog); err != nil {
			g.objs.Close()
			return nil, false, err
		}
	}
	return g, first, nil
}

// swapLink attaches prog, then detaches the program a previous daemon
// pinned, then pins the new link. For a moment both run; the daemon drops
// the duplicate event by pid and start time.
func swapLink(pin string, prog *ebpf.Program) error {
	old, oldErr := link.LoadPinnedLink(pin, nil)
	l, err := link.AttachTracing(link.TracingOptions{Program: prog})
	if err != nil {
		if oldErr == nil {
			old.Close()
		}
		return err
	}
	if oldErr == nil {
		_ = old.Unpin()
		old.Close()
	}
	if err := l.Pin(pin); err != nil {
		l.Close()
		return err
	}
	return l.Close() // the pin keeps it attached
}

func (g *gateBPF) fillTables(roots []Root) error {
	want := map[[16]byte]bool{}
	for _, c := range CandidateComms() {
		want[commKey(c)] = true
	}
	if err := syncMap(g.objs.Candidates, want, func(k [16]byte) error {
		return g.objs.Candidates.Put(k, uint8(1))
	}); err != nil {
		return fmt.Errorf("candidates: %w", err)
	}
	entries := rootEntries(roots)
	keep := map[[16]byte]bool{}
	for k := range entries {
		keep[k] = true
	}
	return syncMap(g.objs.Roots, keep, func(k [16]byte) error {
		return g.objs.Roots.Put(k, entries[k])
	})
}

// syncMap deletes keys of m not in want, then writes every wanted key.
func syncMap(m *ebpf.Map, want map[[16]byte]bool, put func([16]byte) error) error {
	var k [16]byte
	var stale [][16]byte
	it := m.Iterate()
	var raw []byte
	for it.Next(&k, &raw) {
		if !want[k] {
			stale = append(stale, k)
		}
	}
	if err := it.Err(); err != nil {
		return err
	}
	for _, s := range stale {
		_ = m.Delete(s)
	}
	for w := range want {
		if err := put(w); err != nil {
			return err
		}
	}
	return nil
}

// pinnedMaps are the maps release-all and detach open from the pin dir.
type pinnedMaps struct {
	alive, held, holders, marks *ebpf.Map
}

func openPinned(pinDir string) (*pinnedMaps, error) {
	var p pinnedMaps
	for _, m := range []struct {
		name string
		dst  **ebpf.Map
	}{{"alive", &p.alive}, {"held", &p.held}, {"holders", &p.holders}, {"marks", &p.marks}} {
		mp, err := ebpf.LoadPinnedMap(filepath.Join(pinDir, m.name), nil)
		if err != nil {
			p.close()
			return nil, err
		}
		*m.dst = mp
	}
	return &p, nil
}

func (p *pinnedMaps) close() {
	for _, m := range []*ebpf.Map{p.alive, p.held, p.holders, p.marks} {
		if m != nil {
			m.Close()
		}
	}
}

func readHeld(m *ebpf.Map) []HeldEntry {
	var out []HeldEntry
	var pid uint32
	var h gateHeld
	it := m.Iterate()
	for it.Next(&pid, &h) {
		out = append(out, HeldEntry{PID: int(pid), Start: h.Start})
	}
	return out
}

func readHolders(m *ebpf.Map) []HolderEntry {
	var out []HolderEntry
	var pid uint32
	var h gateHolder
	it := m.Iterate()
	for it.Next(&pid, &h) {
		slot := int(h.Slot)
		if h.Slot == slotNone {
			slot = NoSlot
		}
		out = append(out, HolderEntry{PID: int(pid), Rec: HolderRecord{Start: h.Start, UID: h.Uid, PGID: int(h.Pgid), Slot: slot}})
	}
	return out
}

func holderValue(r HolderRecord) gateHolder {
	slot := uint8(slotNone)
	if r.Slot >= 0 {
		slot = uint8(r.Slot)
	}
	return gateHolder{Start: r.Start, Uid: r.UID, Pgid: uint32(r.PGID), Slot: slot}
}

// openPidfd opens a pidfd for pid and checks that the process is the one
// that started at start (ns); ErrGone otherwise.
func openPidfd(pid int, start uint64) (int, error) {
	fd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		return -1, ErrGone
	}
	_, ticks, err := readStat(pid)
	if err != nil || ticks != startTicks(start) {
		unix.Close(fd)
		return -1, ErrGone
	}
	return fd, nil
}

func monotonicNow() uint64 {
	var ts unix.Timespec
	_ = unix.ClockGettime(unix.CLOCK_MONOTONIC, &ts)
	return uint64(ts.Nano())
}

// procKernel is the Kernel the daemon runs with.
type procKernel struct {
	held, holders, marks, alive *ebpf.Map
	fz                          *freezer

	mu    sync.Mutex
	fds   map[int]int // pid -> pidfd
	epfd  int
	exits chan int
}

func newProcKernel(objs *gateObjects) (*procKernel, error) {
	epfd, err := unix.EpollCreate1(unix.EPOLL_CLOEXEC)
	if err != nil {
		return nil, err
	}
	k := &procKernel{held: objs.Held, holders: objs.Holders, marks: objs.Marks, alive: objs.Alive,
		fds: map[int]int{}, epfd: epfd, exits: make(chan int, 256), fz: newFreezer(cgroupRoot)}
	go k.watchExits()
	return k, nil
}

// watchExits turns readable pidfds into exit notices for the event loop.
func (k *procKernel) watchExits() {
	events := make([]unix.EpollEvent, 32)
	for {
		n, err := unix.EpollWait(k.epfd, events, -1)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return
		}
		for _, ev := range events[:n] {
			k.exits <- int(ev.Fd)
		}
	}
}

func (k *procKernel) fd(pid int) (int, bool) {
	k.mu.Lock()
	defer k.mu.Unlock()
	fd, ok := k.fds[pid]
	return fd, ok
}

func (k *procKernel) Watch(pid int, start uint64) error {
	fd, err := openPidfd(pid, start)
	if err != nil {
		return err
	}
	k.Forget(pid)
	ev := unix.EpollEvent{Events: unix.EPOLLIN | unix.EPOLLONESHOT, Fd: int32(pid)}
	if err := unix.EpollCtl(k.epfd, unix.EPOLL_CTL_ADD, fd, &ev); err != nil {
		unix.Close(fd)
		return err
	}
	k.mu.Lock()
	k.fds[pid] = fd
	k.mu.Unlock()
	return nil
}

func (k *procKernel) Exited(pid int) bool {
	fd, ok := k.fd(pid)
	if !ok {
		return false
	}
	pfd := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
	n, err := unix.Poll(pfd, 0)
	return err == nil && n == 1 && pfd[0].Revents&unix.POLLIN != 0
}

func (k *procKernel) Forget(pid int) {
	k.fz.Drop(pid)
	k.mu.Lock()
	fd, ok := k.fds[pid]
	delete(k.fds, pid)
	k.mu.Unlock()
	if ok {
		_ = unix.EpollCtl(k.epfd, unix.EPOLL_CTL_DEL, fd, nil)
		unix.Close(fd)
	}
}

func (k *procKernel) signal(pid int, sig syscall.Signal) error {
	fd, ok := k.fd(pid)
	if !ok {
		return ErrGone
	}
	return unix.PidfdSendSignal(fd, sig, nil, 0)
}

func (k *procKernel) Hold(pid int) error                     { return k.fz.Hold(pid) }
func (k *procKernel) Held(pid int) bool                      { return k.fz.Held(pid) }
func (k *procKernel) Resume(pid int) error                   { return k.fz.Resume(pid) }
func (k *procKernel) Kill(pid int, sig syscall.Signal) error { return k.signal(pid, sig) }

func (k *procKernel) SetJob(pid int, job uint32) error {
	fd, ok := k.fd(pid)
	if !ok {
		return ErrGone
	}
	return k.marks.Update(uint32(fd), gateMark{Agent: 1, Job: job}, ebpf.UpdateAny)
}

func (k *procKernel) SetCPUs(pid int, cpus []int) error {
	var set unix.CPUSet
	for _, c := range cpus {
		set.Set(c)
	}
	if err := unix.SchedSetaffinity(pid, &set); err != nil {
		return err
	}
	// The command ran for a few milliseconds before the daemon saw it, so
	// it may have threads and children already; sched_setaffinity sets one
	// thread. Pin every thread below it too.
	for _, p := range tree(pid) {
		tasks, _ := os.ReadDir(fmt.Sprintf("/proc/%d/task", p))
		for _, t := range tasks {
			if tid, err := strconv.Atoi(t.Name()); err == nil && tid != pid {
				_ = unix.SchedSetaffinity(tid, &set)
			}
		}
	}
	if k.Exited(pid) {
		return ErrGone // the pid may have been reused between the check and the call
	}
	return nil
}

func (k *procKernel) Stat(pid int) (ProcStat, error) {
	st, _, err := readStat(pid)
	return st, err
}

func (k *procKernel) UID(pid int) (uint32, error)       { return readUID(pid) }
func (k *procKernel) Cmdline(pid int) ([]string, error) { return readCmdline(pid) }
func (k *procKernel) DeleteHeld(pid int)                { _ = k.held.Delete(uint32(pid)) }
func (k *procKernel) DeleteHolder(pid int)              { _ = k.holders.Delete(uint32(pid)) }

func (k *procKernel) PutHolder(pid int, h HolderRecord) {
	_ = k.holders.Put(uint32(pid), holderValue(h))
}

// Notify writes line to the process's stderr from its own goroutine: fd 2
// of an agent's command is often a file on the slow disk, and the event
// loop must never wait on it (plan.md, "Notice").
func (k *procKernel) Notify(pid int, line string, then syscall.Signal) {
	fd, ok := k.fd(pid)
	if !ok {
		return
	}
	dup, err := unix.Dup(fd)
	if err != nil {
		return
	}
	go func() {
		defer unix.Close(dup)
		writeStderr(pid, dup, line)
		if then != 0 {
			_ = unix.PidfdSendSignal(dup, then, nil, 0)
		}
	}()
}

// writeStderr appends line to fd 2 of pid. A regular file is written
// through a copy of the process's own descriptor, so the line lands at its
// offset; a pipe or terminal is opened afresh with O_NONBLOCK, so a full
// pipe drops the line instead of hanging; a socket gets MSG_DONTWAIT.
func writeStderr(pid, pidfd int, line string) {
	path := fmt.Sprintf("/proc/%d/fd/2", pid)
	var st unix.Stat_t
	if err := unix.Stat(path, &st); err != nil {
		return
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
		fd, err := unix.PidfdGetfd(pidfd, 2, 0)
		if err != nil {
			return
		}
		defer unix.Close(fd)
		_, _ = unix.Write(fd, []byte(line))
	case unix.S_IFSOCK:
		fd, err := unix.PidfdGetfd(pidfd, 2, 0)
		if err != nil {
			return
		}
		defer unix.Close(fd)
		_ = unix.Send(fd, []byte(line), unix.MSG_DONTWAIT|unix.MSG_NOSIGNAL)
	default:
		fd, err := unix.Open(path, unix.O_WRONLY|unix.O_NONBLOCK|unix.O_NOCTTY|unix.O_CLOEXEC, 0)
		if err != nil {
			return
		}
		defer unix.Close(fd)
		_, _ = unix.Write(fd, []byte(line))
	}
}

func (k *procKernel) PSI() (float64, error) {
	b, err := os.ReadFile("/proc/pressure/io")
	if err != nil {
		return 0, err
	}
	return parsePSI(string(b))
}

// stamp writes the dead-man time the exec program checks.
func (k *procKernel) stamp() error {
	return k.alive.Put(uint32(0), monotonicNow())
}

// notFatal are the signals whose default action does not end a process:
// SIGCHLD, SIGCONT, SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU, SIGURG, SIGWINCH.
const notFatal = 1<<(17-1) | 1<<(18-1) | 1<<(19-1) | 1<<(20-1) | 1<<(21-1) | 1<<(22-1) | 1<<(23-1) | 1<<(28-1)

// pendingFatal reads /proc/<pid>/status: a signal pending on the thread or
// the group that is neither blocked, ignored nor harmless by default.
func pendingFatal(status string) bool {
	masks := map[string]uint64{}
	for _, line := range strings.Split(status, "\n") {
		name, val, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		switch name {
		case "SigPnd", "ShdPnd", "SigBlk", "SigIgn":
			if v, err := strconv.ParseUint(strings.TrimSpace(val), 16, 64); err == nil {
				masks[name] = v
			}
		}
	}
	pending := (masks["SigPnd"] | masks["ShdPnd"]) &^ (masks["SigBlk"] | masks["SigIgn"] | notFatal)
	return pending != 0
}

func (k *procKernel) PendingFatal(pid int) bool {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid))
	return err == nil && pendingFatal(string(b))
}
