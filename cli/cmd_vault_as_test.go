package main

import (
	"strings"
	"testing"
)

func TestSplitAsFlag(t *testing.T) {
	cases := []struct {
		in       []string
		wantRest []string
		wantAs   string
		wantErr  string
	}{
		{[]string{"github", "--field", "username"}, []string{"github", "--field", "username"}, "", ""},
		{[]string{"github", "--as", "ancamilea"}, []string{"github"}, "ancamilea", ""},
		{[]string{"--as=ancamilea", "list"}, []string{"list"}, "ancamilea", ""},
		{[]string{"github", "--as"}, nil, "", "--as needs"},
		{[]string{"--as", "../viktor"}, nil, "", "invalid --as"},
		{[]string{"--as", "a", "--as", "b"}, nil, "", "once"},
	}
	for _, c := range cases {
		rest, as, err := splitAsFlag(c.in)
		if c.wantErr != "" {
			if err == nil || !strings.Contains(err.Error(), c.wantErr) {
				t.Errorf("splitAsFlag(%q) err=%v, want containing %q", c.in, err, c.wantErr)
			}
			continue
		}
		if err != nil || as != c.wantAs || strings.Join(rest, "|") != strings.Join(c.wantRest, "|") {
			t.Errorf("splitAsFlag(%q) = (%q,%q,%v), want (%q,%q)", c.in, rest, as, err, c.wantRest, c.wantAs)
		}
	}
}

func TestAsTargetsOtherUsersStateOnly(t *testing.T) {
	if got := bwAppDataDir("1000", ""); got != "/run/user/1000/homelab-bw" {
		t.Fatalf("own appdata = %q", got)
	}
	if got := bwAppDataDir("1000", "ancamilea"); got != "/run/user/1000/homelab-bw-as-ancamilea" {
		t.Fatalf("--as appdata = %q", got)
	}
	if got := vaultLockPath("1000", "ancamilea"); got != "/run/user/1000/homelab-vault-as-ancamilea.lock" {
		t.Fatalf("--as lock = %q", got)
	}
}

func TestAsNeverUsesScopedToken(t *testing.T) {
	// The scoped token only reaches the caller's own path, so with --as the
	// native ~/.vault-token must be used even when a scoped token exists.
	if tok, src := vaultTokenSource("", true, "s.scoped", true); tok != "" || src != "file" {
		t.Fatalf("--as with scoped token = (%q,%q), want native file", tok, src)
	}
}

func TestAsOpLogNamesActorAndTarget(t *testing.T) {
	line := opLogLine(opRecord{User: "wizard", As: "ancamilea", Verb: "get", PID: 2, PPID: 1, ParentComm: "claude"})
	if !strings.Contains(line, "user=wizard") || !strings.Contains(line, "as=ancamilea") {
		t.Fatalf("op-log line %q must name the actor and the target", line)
	}
	if strings.Contains(opLogLine(opRecord{User: "wizard", Verb: "get"}), "as=") {
		t.Fatal("own-vault op-log line must not carry as=")
	}
}

func TestAsMissingCredsSaysWhoAndWhere(t *testing.T) {
	vaultAs = "ancamilea"
	defer func() { vaultAs = "" }()
	f := &fakeRunner{}
	_, err := loadCreds(f.run, "ancamilea")
	if err == nil || !strings.Contains(err.Error(), "ancamilea") || !strings.Contains(err.Error(), "secret/workstation/claude-users/ancamilea") {
		t.Fatalf("err = %v, want it to name the user and the path", err)
	}
}

func TestAsSwitchesWhoseCredsAreRead(t *testing.T) {
	t.Setenv("USER", "wizard")
	var seen string
	run := withAs(func([]string) error { seen = vaultCurrentUser(); return nil })
	if err := run([]string{"--as", "ancamilea"}); err != nil || seen != "ancamilea" {
		t.Fatalf("under --as, vaultCurrentUser() = %q (err %v), want ancamilea", seen, err)
	}
	if err := run(nil); err != nil || seen != "wizard" {
		t.Fatalf("without --as, vaultCurrentUser() = %q, want wizard", seen)
	}
}
