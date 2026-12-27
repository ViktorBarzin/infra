package main

import (
	"strings"
	"testing"
)

// /proc/<pid>/stat: comm may hold spaces and parentheses; the fields after
// the last ')' are state, ppid, pgrp ... starttime (field 22).
func TestParseStat(t *testing.T) {
	line := "4242 (go test (x)) T 4200 4199 4199 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 10 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0"
	st, start, err := parseStat(line)
	if err != nil {
		t.Fatal(err)
	}
	if st.Comm != "go test (x)" || st.State != 'T' || st.PPID != 4200 || st.PGID != 4199 || start != 987654 {
		t.Fatalf("parseStat = %+v start=%d", st, start)
	}
	if _, _, err := parseStat("garbage"); err == nil {
		t.Fatal("garbage must fail")
	}
}

// The BPF start time is start_boottime in ns; /proc shows it in USER_HZ
// (100) ticks, nsec_to_clock_t in fs/proc/array.c.
func TestStartTicks(t *testing.T) {
	if got := startTicks(9876543210); got != 987 {
		t.Fatalf("startTicks = %d", got)
	}
}

// slots.pressure-admit-floor reads full avg10 of /proc/pressure/io.
func TestParsePSI(t *testing.T) {
	text := "some avg10=22.51 avg60=25.65 avg300=33.83 total=47169706896\nfull avg10=20.11 avg60=22.84 avg300=30.02 total=43533102451\n"
	got, err := parsePSI(text)
	if err != nil || got != 20.11 {
		t.Fatalf("parsePSI = %v, %v", got, err)
	}
	if _, err := parsePSI("some avg10=1.00\n"); err == nil {
		t.Fatal("no full line must fail")
	}
}

func TestSplitArgv(t *testing.T) {
	got := splitArgv([]byte("go\x00test\x00./...\x00"))
	if strings.Join(got, "|") != "go|test|./..." {
		t.Fatalf("splitArgv = %q", got)
	}
	// A record cut at 512 bytes ends without a NUL.
	if got := splitArgv([]byte("npm\x00c")); strings.Join(got, "|") != "npm|c" {
		t.Fatalf("cut record = %q", got)
	}
}

func TestParsePasswd(t *testing.T) {
	users := parsePasswd("root:x:0:0:root:/root:/bin/bash\nwizard:x:1000:1000::/home/wizard:/bin/zsh\n# c\nbad\n")
	if users.name(1000) != "wizard" || users.name(0) != "root" || users.name(4242) != "uid4242" {
		t.Fatalf("users = %v", users)
	}
}

// The candidates and roots maps are generated from the classification
// tables (contracts/classification.md).
func TestMapEntries(t *testing.T) {
	roots, err := ParseRoots(DefaultRoots)
	if err != nil {
		t.Fatal(err)
	}
	entries := rootEntries(roots)
	node, ok := entries[commKey("node")]
	if !ok || node.Action != rootAgent || node.Needles != 2 || node.Len[0] == 0 || node.Len[1] == 0 {
		t.Fatalf("node root entry = %+v", node)
	}
	if c := entries[commKey("claude")]; c.Action != rootAgent || c.Needles != 0 {
		t.Fatalf("claude root entry = %+v", c)
	}
	if tm := entries[commKey("tmux")]; tm.Action != rootClear {
		t.Fatalf("tmux must clear marks: %+v", tm)
	}
	if k := commKey("python3.12"); string(k[:10]) != "python3.12" || k[10] != 0 {
		t.Fatalf("commKey = %q", k)
	}
}

// would-wait framing: the request may hold a multi-line command.
func TestParseRequest(t *testing.T) {
	verb, text := parseRequest("would-wait cd x &&\nnpm ci\n")
	if verb != "would-wait" || text != "cd x &&\nnpm ci" {
		t.Fatalf("parseRequest = %q %q", verb, text)
	}
	if verb, _ := parseRequest("status\n"); verb != "status" {
		t.Fatalf("status verb = %q", verb)
	}
}

// safety.signals-work: the /proc/<pid>/status masks of a held process with
// a SIGTERM pending (ShdPnd bit 15, measured on the devvm 2026-12-27) and
// SIGINT ignored by its `&` parent.
func TestPendingFatalFromStatus(t *testing.T) {
	status := func(pnd, shd, blk, ign string) string {
		return "Name:\tsh\nSigQ:\t1/1\nSigPnd:\t" + pnd + "\nShdPnd:\t" + shd + "\nSigBlk:\t" + blk + "\nSigIgn:\t" + ign + "\nSigCgt:\t0000000000000000\n"
	}
	cases := []struct {
		name, text string
		want       bool
	}{
		{"SIGTERM pending", status("0000000000000000", "0000000000004000", "0000000000000000", "0000000000000006"), true},
		{"SIGINT pending, not ignored", status("0000000000000002", "0000000000000000", "0000000000000000", "0000000000000000"), true},
		{"SIGINT pending, ignored by the & parent", status("0000000000000000", "0000000000000002", "0000000000000000", "0000000000000006"), false},
		{"SIGTERM blocked", status("0000000000000000", "0000000000004000", "0000000000004000", "0000000000000000"), false},
		{"SIGCHLD and SIGWINCH do not end it", status("0000000000000000", "0000000008010000", "0000000000000000", "0000000000000000"), false},
		{"nothing pending", status("0000000000000000", "0000000000000000", "0000000000000000", "0000000000000000"), false},
	}
	for _, c := range cases {
		if got := pendingFatal(c.text); got != c.want {
			t.Errorf("%s: pendingFatal = %v, want %v", c.name, got, c.want)
		}
	}
}
