package main

// The daemon (`build-gate run`): one event loop owns the Gate. Ring buffer
// events, pidfd exits, a 1 s tick and socket requests arrive on channels; no
// handler reads the disk, and the stderr notice and the journal lines are
// written by other goroutines.

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/cilium/ebpf"
	"github.com/cilium/ebpf/link"
	"github.com/cilium/ebpf/ringbuf"
	"golang.org/x/sys/unix"
)

// Options are the run flags. The overrides exist for test instances: a
// fake agent root comm, a separate pin dir and socket.
type Options struct {
	PinDir string
	Socket string
	Roots  string
	// OffloadUsers: Config.OffloadUsers.
	OffloadUsers []string
}

const maxRequest = 256 << 10

// parseRequest splits a request into its verb and the rest; the rest of a
// would-wait request is shell text and may span lines, so the client ends
// the request by closing its write side.
func parseRequest(req string) (string, string) {
	req = strings.TrimSuffix(req, "\n")
	verb, rest, _ := strings.Cut(req, " ")
	return strings.TrimSpace(verb), rest
}

type request struct {
	verb, text string
	uid        uint32
	reply      chan string
}

// logger writes journal lines from its own goroutine; when stdout blocks
// the lines queue, and past 4096 they are dropped and counted.
type logger struct {
	lines   chan string
	dropped int
}

func newLogger() *logger {
	l := &logger{lines: make(chan string, 4096)}
	go func() {
		for line := range l.lines {
			fmt.Fprintln(os.Stdout, line)
		}
	}()
	return l
}

func (l *logger) log(line string) {
	select {
	case l.lines <- line:
	default:
		l.dropped++
	}
}

// sdNotify sends a state line to systemd when run under Type=notify.
func sdNotify(state string) {
	addr := os.Getenv("NOTIFY_SOCKET")
	if addr == "" {
		return
	}
	if strings.HasPrefix(addr, "@") {
		addr = "\x00" + addr[1:]
	}
	conn, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: addr, Net: "unixgram"})
	if err != nil {
		return
	}
	defer conn.Close()
	_, _ = conn.Write([]byte(state))
}

func decodeEvent(raw []byte) (Exec, error) {
	var e gateEvent
	if err := binary.Read(bytes.NewReader(raw), binary.LittleEndian, &e); err != nil {
		return Exec{}, err
	}
	comm := make([]byte, 0, len(e.Comm))
	for _, c := range e.Comm {
		if c == 0 {
			break
		}
		comm = append(comm, byte(c))
	}
	n := int(e.ArgvLen)
	if n > len(e.Argv) {
		n = len(e.Argv)
	}
	argv := make([]byte, n)
	for i := 0; i < n; i++ {
		argv[i] = byte(e.Argv[i])
	}
	return Exec{PID: int(e.Pid), Start: e.Start, UID: e.Uid, PGID: int(e.Pgid), Comm: string(comm), Argv: splitArgv(argv)}, nil
}

func loadUsers() userNames {
	b, err := os.ReadFile("/etc/passwd")
	if err != nil {
		return userNames{}
	}
	return parsePasswd(string(b))
}

// markRunningAgents marks the agent trees that were running before the
// programs were first loaded: each running root and its descendants, except
// below a tmux. Task storage updates by pidfd reach thread-group leaders
// only, so threads that already exist stay unmarked until their session
// restarts (plan.md, "Start").
func markRunningAgents(marks *ebpf.Map, roots []Root, log func(string)) {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return
	}
	children := map[int][]int{}
	comms := map[int]string{}
	var rootPIDs []int
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		st, _, err := readStat(pid)
		if err != nil {
			continue
		}
		children[st.PPID] = append(children[st.PPID], pid)
		comms[pid] = st.Comm
		argv, _ := readCmdline(pid)
		if RootMatches(roots, st.Comm, strings.Join(argv, " ")) {
			rootPIDs = append(rootPIDs, pid)
		}
	}
	marked := 0
	seen := map[int]bool{}
	queue := rootPIDs
	for len(queue) > 0 {
		pid := queue[0]
		queue = queue[1:]
		if seen[pid] || comms[pid] == ClearComm {
			continue
		}
		seen[pid] = true
		if fd, err := unix.PidfdOpen(pid, 0); err == nil {
			if marks.Update(uint32(fd), gateMark{Agent: 1}, ebpf.UpdateAny) == nil {
				marked++
			}
			unix.Close(fd)
		}
		queue = append(queue, children[pid]...)
	}
	log(fmt.Sprintf("build-gate: event=start marked=%d roots=%d", marked, len(rootPIDs)))
}

func peerUID(c *net.UnixConn) (uint32, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *unix.Ucred
	var serr error
	if err := raw.Control(func(fd uintptr) {
		cred, serr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return 0, err
	}
	if serr != nil {
		return 0, serr
	}
	return cred.Uid, nil
}

func serve(ln *net.UnixListener, reqs chan<- request) {
	for {
		c, err := ln.AcceptUnix()
		if err != nil {
			return
		}
		go func(c *net.UnixConn) {
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(2 * time.Second))
			uid, err := peerUID(c)
			if err != nil {
				return
			}
			b, err := io.ReadAll(io.LimitReader(c, maxRequest))
			if err != nil && len(b) == 0 {
				return
			}
			verb, text := parseRequest(string(b))
			r := request{verb: verb, text: text, uid: uid, reply: make(chan string, 1)}
			select {
			case reqs <- r:
			case <-time.After(time.Second):
				return
			}
			select {
			case out := <-r.reply:
				_, _ = c.Write([]byte(out + "\n"))
			case <-time.After(time.Second):
			}
		}(c)
	}
}

func listen(path string) (*net.UnixListener, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	_ = os.Remove(path)
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o666); err != nil {
		ln.Close()
		return nil, err
	}
	return ln, nil
}

func dropCount(m *ebpf.Map) uint64 {
	var per []uint64
	if err := m.Lookup(uint32(0), &per); err != nil {
		return 0
	}
	var n uint64
	for _, v := range per {
		n += v
	}
	return n
}

// run is `build-gate run`.
func run(o Options) error {
	roots, err := ParseRoots(o.Roots)
	if err != nil {
		return err
	}
	lg := newLogger()
	users := loadUsers()
	bpf, first, err := openBPF(o.PinDir, roots)
	if err != nil {
		return fmt.Errorf("load BPF: %w", err)
	}
	k, err := newProcKernel(&bpf.objs)
	if err != nil {
		return err
	}
	cfg := DefaultConfig(runtime.NumCPU())
	cfg.OffloadUsers = o.OffloadUsers
	gate := NewGate(cfg, k, users.name, lg.log)
	if first {
		markRunningAgents(bpf.objs.Marks, roots, lg.log)
	}
	gate.Adopt(time.Now(), readHeld(bpf.objs.Held), readHolders(bpf.objs.Holders))

	rd, err := ringbuf.NewReader(bpf.objs.Events)
	if err != nil {
		return err
	}
	ln, err := listen(o.Socket)
	if err != nil {
		return err
	}
	defer os.Remove(o.Socket)
	if err := unix.Mlockall(unix.MCL_CURRENT | unix.MCL_FUTURE); err != nil {
		lg.log("build-gate: event=warn mlockall=" + err.Error())
	}

	events := make(chan Exec, 256)
	go func() {
		for {
			rec, err := rd.Read()
			if err != nil {
				if errors.Is(err, ringbuf.ErrClosed) {
					return
				}
				continue
			}
			if e, err := decodeEvent(rec.RawSample); err == nil {
				events <- e
			}
		}
	}()
	reqs := make(chan request, 64)
	go serve(ln, reqs)
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	tick := time.NewTicker(time.Second)
	defer tick.Stop()

	_ = k.stamp()
	gate.Tick(time.Now())
	sdNotify("READY=1")
	lg.log(fmt.Sprintf("build-gate: event=ready pin_dir=%s first_load=%v", o.PinDir, first))
	var drops uint64
	for {
		select {
		case e := <-events:
			gate.Exec(time.Now(), e)
		case pid := <-k.exits:
			gate.Exit(time.Now(), pid)
		case r := <-reqs:
			r.reply <- answer(gate, r)
		case <-tick.C:
			_ = k.stamp()
			sdNotify("WATCHDOG=1")
			gate.Tick(time.Now())
			if n := dropCount(bpf.objs.Drops); n != drops {
				lg.log(fmt.Sprintf("build-gate: event=drop count=%d", n))
				drops = n
			}
		case <-stop:
			// A stop asked for is a fail-open like any other: resume what
			// is held now rather than leave it for ExecStopPost.
			ln.Close()
			rd.Close()
			err := releaseAll(o.PinDir, lg.log)
			time.Sleep(100 * time.Millisecond) // let the logger drain
			return err
		}
	}
}

func answer(g *Gate, r request) string {
	switch r.verb {
	case "status":
		b, _ := json.Marshal(g.Status(time.Now()))
		return string(b)
	case "would-wait":
		if yes, notice := g.WouldWait(time.Now(), r.uid, r.text); yes {
			return "yes " + notice
		}
		return "no"
	}
	return "error unknown request"
}

// releaseAll is `build-gate release-all`, run from ExecStopPost: zero the
// dead-man stamp so the exec program holds nothing more, then thaw every
// hold (freezer.go). A heavy one gets a job mark
// and a slotless holders entry, so the next daemon counts it; the held map
// ends empty (safety.fail-open).
func releaseAll(pinDir string, log func(string)) error {
	p, err := openPinned(pinDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	defer p.close()
	if err := p.alive.Put(uint32(0), uint64(0)); err != nil {
		return err
	}
	users := loadUsers()
	// Twice: an exec that passed the stamp check just before it was zeroed
	// may land its held entry after the first pass.
	for pass := 0; pass < 2; pass++ {
		for _, e := range readHeld(p.held) {
			releaseOne(p, e, users, log)
		}
		time.Sleep(50 * time.Millisecond)
	}
	n, err := newFreezer(cgroupRoot).ThawAll()
	log(fmt.Sprintf("build-gate: event=fail-open thawed=%d", n))
	return err
}

func releaseOne(p *pinnedMaps, e HeldEntry, users userNames, log func(string)) {
	defer func() { _ = p.held.Delete(uint32(e.PID)) }()
	fd, err := openPidfd(e.PID, e.Start)
	if err != nil {
		log(fmt.Sprintf("build-gate: event=fail-open pid=%d skipped=gone-or-pid-reused", e.PID))
		return
	}
	defer unix.Close(fd)
	st, _, _ := readStat(e.PID)
	uid, _ := readUID(e.PID)
	argv, _ := readCmdline(e.PID)
	if Classify(st.Comm, argv).Heavy {
		_ = p.marks.Update(uint32(fd), gateMark{Agent: 1, Job: uint32(e.PID)}, ebpf.UpdateAny)
		_ = p.holders.Put(uint32(e.PID), holderValue(HolderRecord{Start: e.Start, UID: uid, PGID: st.PGID, Slot: NoSlot}))
	}
	log(fmt.Sprintf("build-gate: event=fail-open user=%s pid=%d wait_s=0 slot=-1 argv=%q",
		users.name(uid), e.PID, shortArgv(argv)))
}

// detach is `build-gate detach`: release everything, then unpin the links
// and maps, which detaches the programs.
func detach(pinDir string, log func(string)) error {
	if err := releaseAll(pinDir, log); err != nil {
		return err
	}
	for _, name := range []string{pinExec, pinFork} {
		if l, err := link.LoadPinnedLink(filepath.Join(pinDir, name), nil); err == nil {
			_ = l.Unpin()
			l.Close()
		}
	}
	for _, name := range mapPins {
		_ = os.Remove(filepath.Join(pinDir, name))
	}
	if err := os.Remove(pinDir); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// ask sends one request to the socket and returns the reply line.
func ask(socket, req string) (string, error) {
	c, err := net.DialTimeout("unix", socket, time.Second)
	if err != nil {
		return "", err
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := c.Write([]byte(req)); err != nil {
		return "", err
	}
	if uc, ok := c.(*net.UnixConn); ok {
		_ = uc.CloseWrite()
	}
	b, err := io.ReadAll(c)
	return strings.TrimSuffix(string(b), "\n"), err
}
