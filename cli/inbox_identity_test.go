package main

import (
	"os"
	"strconv"
	"syscall"
	"testing"
	"unsafe"
)

// research R4: the calling session and tool come from the harness variables,
// in presence's order; T3CODE_THREAD_ID marks t3; none is a terminal.
// Covers send.from-any-session and read.records-reader.
func TestInboxIdentityFromEnvironment(t *testing.T) {
	cases := []struct {
		name        string
		vars        map[string]string
		tool, sessn string
	}{
		{"plain shell", nil, "terminal", ""},
		{"claude", map[string]string{"CLAUDE_CODE_SESSION_ID": "c1"}, "claude", "c1"},
		{"pi", map[string]string{"PI_SESSION_ID": "p1"}, "pi", "p1"},
		{"codex thread", map[string]string{"CODEX_THREAD_ID": "x1"}, "codex", "x1"},
		{"codex session", map[string]string{"CODEX_SESSION_ID": "x2"}, "codex", "x2"},
		{"claude before pi", map[string]string{"CLAUDE_CODE_SESSION_ID": "c1", "PI_SESSION_ID": "p1"}, "claude", "c1"},
		{"inside pi started from claude", map[string]string{"CLAUDE_CODE_SESSION_ID": "c1", "PI_SESSION_ID": "p1", "PI_CODING_AGENT": "true"}, "pi", "p1"},
		{"agent shell wrapper names the inner pi", map[string]string{"AGENT_SESSION_ID": "p1", "CLAUDE_CODE_SESSION_ID": "c1", "PI_SESSION_ID": "p1"}, "pi", "p1"},
		{"t3 running claude", map[string]string{"CLAUDE_CODE_SESSION_ID": "c1", "T3CODE_THREAD_ID": "t1"}, "t3", "c1"},
		{"t3 alone", map[string]string{"T3CODE_THREAD_ID": "t1"}, "t3", "t1"},
	}
	for _, c := range cases {
		tool, session := inboxIdentity(func(k string) string { return c.vars[k] })
		if tool != c.tool || session != c.sessn {
			t.Errorf("%s: got (%s, %q), want (%s, %q)", c.name, tool, session, c.tool, c.sessn)
		}
	}
}

// loop.person-is-terminal: /dev/null and a pipe are not terminals (an agent's
// shell tool), a pseudo-terminal is.
func TestIsTerminalFD(t *testing.T) {
	null, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer null.Close()
	if isTerminalFD(null.Fd()) {
		t.Error("/dev/null counted as a terminal")
	}
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	if isTerminalFD(r.Fd()) || isTerminalFD(w.Fd()) {
		t.Error("a pipe counted as a terminal")
	}

	ptmx, err := os.OpenFile("/dev/ptmx", os.O_RDWR, 0)
	if err != nil {
		t.Skipf("no /dev/ptmx: %v", err)
	}
	defer ptmx.Close()
	var unlock int32
	if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), syscall.TIOCSPTLCK, uintptr(unsafe.Pointer(&unlock))); e != 0 {
		t.Skipf("unlockpt: %v", e)
	}
	var n uint32
	if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), syscall.TIOCGPTN, uintptr(unsafe.Pointer(&n))); e != 0 {
		t.Skipf("ptsname: %v", e)
	}
	pts, err := os.OpenFile("/dev/pts/"+strconv.FormatUint(uint64(n), 10), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("open pts: %v", err)
	}
	defer pts.Close()
	if !isTerminalFD(pts.Fd()) {
		t.Error("a pseudo-terminal did not count as a terminal")
	}
}

// read.saves-files: a stored name cannot leave the reader's folder.
func TestInboxSafeName(t *testing.T) {
	for in, want := range map[string]string{
		"../../.bashrc": ".._.._.bashrc",
		"..":            "file",
		"":              "file",
		"a\nb.txt":      "a_b.txt",
		"report.pdf":    "report.pdf",
	} {
		if got := inboxSafeName(in); got != want {
			t.Errorf("inboxSafeName(%q) = %q, want %q", in, got, want)
		}
	}
}

// read.saves-files: name clashes add -1, -2 before the extension.
func TestInboxSaveFileNumbersClashes(t *testing.T) {
	dir := t.TempDir()
	for i, want := range []string{"log.txt", "log-1.txt", "log-2.txt"} {
		p, err := inboxSaveFile(dir, "log.txt", []byte{byte('a' + i)})
		if err != nil || p != dir+"/"+want {
			t.Errorf("save %d: %s %v, want %s", i, p, err, want)
		}
	}
	if p, _ := inboxSaveFile(dir, ".env", []byte("x")); p != dir+"/.env" {
		t.Errorf("dotfile %s", p)
	}
	if p, _ := inboxSaveFile(dir, ".env", []byte("y")); p != dir+"/.env-1" {
		t.Errorf("dotfile clash %s, want .env-1", p)
	}
}

// loop.person-is-terminal: a message is a person's only with a real terminal
// on stdin and stdout and outside every agent session. An agent that runs
// the command under a pty still sets its session variable, so it counts as
// an agent.
func TestInboxPersonNeedsTerminalAndNoAgentSession(t *testing.T) {
	cases := []struct {
		name            string
		stdin, stdout   bool
		vars            map[string]string
		wantPersonCount bool
	}{
		{"person in a terminal", true, true, nil, true},
		{"stdin not a terminal", false, true, nil, false},
		{"stdout not a terminal", true, false, nil, false},
		{"neither a terminal", false, false, nil, false},
	}
	for _, v := range []string{"AGENT_SESSION_ID", "CLAUDE_CODE_SESSION_ID", "PI_SESSION_ID", "CODEX_THREAD_ID", "CODEX_SESSION_ID", "T3CODE_THREAD_ID"} {
		cases = append(cases, struct {
			name            string
			stdin, stdout   bool
			vars            map[string]string
			wantPersonCount bool
		}{"agent under a pty, " + v, true, true, map[string]string{v: "s1"}, false})
	}
	for _, c := range cases {
		got := inboxIsPerson(func(k string) string { return c.vars[k] }, c.stdin, c.stdout)
		if got != c.wantPersonCount {
			t.Errorf("%s: person %v, want %v", c.name, got, c.wantPersonCount)
		}
	}
}

// read.saves-files: reading the same message again keeps one copy of each file.
func TestInboxSaveFileRereadKeepsOneCopy(t *testing.T) {
	dir := t.TempDir()
	first, err := inboxSaveFile(dir, "attach.log", []byte("same"))
	if err != nil {
		t.Fatal(err)
	}
	again, err := inboxSaveFile(dir, "attach.log", []byte("same"))
	if err != nil || again != first {
		t.Fatalf("re-read saved %q (err %v), want the existing %q", again, err, first)
	}
	other, err := inboxSaveFile(dir, "attach.log", []byte("different"))
	if err != nil || other == first {
		t.Fatalf("a different file with the same name got %q (err %v)", other, err)
	}
}
