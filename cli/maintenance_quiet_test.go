package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// The quiet gate (spec 005 start.quiet-gate): start and drill outage refuse
// while another user of /etc/ttyd-user-map was active in the last 30 min.

// start.quiet-gate: the map is "<authuser>=<osuser>", generated from
// roster.yaml, with a comment header.
func TestQuietGate_ParseUserMap(t *testing.T) {
	raw := []byte(`# Generated from roster.yaml by roster_engine.py
# <authentik_user>=<os_user>

vbarzin=wizard
emil.barzin = emo
ancaelena98=anca
second.login=emo
broken-line
empty=
`)
	got := mtParseUserMap(raw)
	want := []string{"anca", "emo", "wizard"}
	if !slices.Equal(got, want) {
		t.Fatalf("users = %v, want %v", got, want)
	}
}

func mtQuietWriteMap(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "ttyd-user-map")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

// mtQuietFakeProbe answers from a table and records who was probed.
type mtQuietFakeProbe struct {
	why    map[string]string
	fail   map[string]error
	probed []string
}

func (f *mtQuietFakeProbe) probe(_ context.Context, user string) (bool, string, error) {
	f.probed = append(f.probed, user)
	if err := f.fail[user]; err != nil {
		return false, "", err
	}
	why, ok := f.why[user]
	return ok, why, nil
}

// start.quiet-gate: the operator is skipped, quiet users pass.
func TestQuietGate_PassesWhenOthersAreQuiet(t *testing.T) {
	path := mtQuietWriteMap(t, "vbarzin=wizard\nemil.barzin=emo\nancaelena98=anca\n")
	f := &mtQuietFakeProbe{}
	if err := mtQuietGate(context.Background(), path, "wizard", f.probe); err != nil {
		t.Fatalf("gate: %v", err)
	}
	if !slices.Equal(f.probed, []string{"anca", "emo"}) {
		t.Fatalf("probed %v, want anca and emo only", f.probed)
	}
}

// start.quiet-gate: the refusal names every active user and the way past it.
func TestQuietGate_RefusesAndNamesActiveUsers(t *testing.T) {
	path := mtQuietWriteMap(t, "vbarzin=wizard\nemil.barzin=emo\nancaelena98=anca\nx=quiet\n")
	f := &mtQuietFakeProbe{why: map[string]string{
		"emo":    "tmux activity 3m ago",
		"anca":   "session file /home/anca/.claude/projects/a.jsonl changed in the last 30 min",
		"wizard": "the operator is always active",
	}}
	err := mtQuietGate(context.Background(), path, "wizard", f.probe)
	if err == nil {
		t.Fatal("gate passed with two active users")
	}
	msg := err.Error()
	for _, want := range []string{"emo", "anca", "tmux activity 3m ago", "--despite-users"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal %q does not name %q", msg, want)
		}
	}
	if strings.Contains(msg, "quiet (") || strings.Contains(msg, "operator is always") {
		t.Errorf("refusal %q names a quiet user or the operator", msg)
	}
}

// start.quiet-gate: a machine without the map cannot tell who is online.
func TestQuietGate_MissingMapRefuses(t *testing.T) {
	f := &mtQuietFakeProbe{}
	err := mtQuietGate(context.Background(), filepath.Join(t.TempDir(), "absent"), "wizard", f.probe)
	if err == nil || !strings.Contains(err.Error(), "--despite-users") {
		t.Fatalf("gate = %v, want a refusal naming --despite-users", err)
	}
}

// start.quiet-gate: a map that lists nobody is as good as a missing one.
func TestQuietGate_EmptyMapRefuses(t *testing.T) {
	path := mtQuietWriteMap(t, "# header only\n")
	if err := mtQuietGate(context.Background(), path, "wizard", (&mtQuietFakeProbe{}).probe); err == nil {
		t.Fatal("gate passed on a map with no users")
	}
}

// start.quiet-gate: a read that fails refuses and names the user it failed on.
func TestQuietGate_FailedReadRefuses(t *testing.T) {
	path := mtQuietWriteMap(t, "vbarzin=wizard\nemil.barzin=emo\nancaelena98=anca\n")
	f := &mtQuietFakeProbe{fail: map[string]error{"emo": errors.New("sudo: a password is required")}}
	err := mtQuietGate(context.Background(), path, "wizard", f.probe)
	if err == nil || !strings.Contains(err.Error(), "emo") || !strings.Contains(err.Error(), "password is required") {
		t.Fatalf("gate = %v, want a refusal naming emo and the sudo error", err)
	}
}

// ---- the real probe --------------------------------------------------------

type mtQuietCall struct {
	argv []string
}

// mtQuietFakeRun answers the find and tmux commands the probe runs.
type mtQuietFakeRun struct {
	calls      []mtQuietCall
	findOut    string
	findErr    error
	tmuxOut    string
	tmuxStderr string
	tmuxErr    error
}

func (f *mtQuietFakeRun) run(_ context.Context, argv ...string) (string, string, error) {
	f.calls = append(f.calls, mtQuietCall{argv: argv})
	switch {
	case slices.Contains(argv, "find") || slices.Contains(argv, "sh"):
		return f.findOut, "", f.findErr
	case slices.Contains(argv, "tmux"):
		return f.tmuxOut, f.tmuxStderr, f.tmuxErr
	}
	return "", "", fmt.Errorf("unexpected command %v", argv)
}

func mtQuietHome(u string) (string, error) { return "/home/" + u, nil }

var mtQuietNow = time.Date(2027, 1, 1, 23, 0, 0, 0, time.UTC)

func mtQuietEpoch(ago time.Duration) string {
	return strconv.FormatInt(mtQuietNow.Add(-ago).Unix(), 10)
}

// start.quiet-gate: both reads run as the user with sudo -n, the find is
// bounded by -mmin -30 over the three session trees, and each file is read
// from its end.
func TestQuietGate_ProbeRunsBoundedReadsAsTheUser(t *testing.T) {
	r := &mtQuietFakeRun{tmuxStderr: "no server running on /tmp/tmux-1001/default", tmuxErr: errors.New("exit status 1")}
	probe := mtQuietProbeWith(r.run, mtQuietHome, func() time.Time { return mtQuietNow })
	active, why, err := probe(context.Background(), "emo")
	if err != nil || active {
		t.Fatalf("probe = %v %q %v, want quiet", active, why, err)
	}
	if len(r.calls) != 2 {
		t.Fatalf("calls = %v, want find and tmux", r.calls)
	}
	for _, c := range r.calls {
		if !slices.Equal(c.argv[:5], []string{"sudo", "-n", "-u", "emo", "--"}) {
			t.Errorf("argv %v does not start with sudo -n -u emo --", c.argv)
		}
	}
	find := strings.Join(r.calls[0].argv, " ")
	for _, want := range []string{
		"/home/emo/.claude/projects", "/home/emo/.codex/sessions", "/home/emo/.pi/agent/sessions",
		"-mmin -30", "tac --",
	} {
		if !strings.Contains(find, want) {
			t.Errorf("find argv %q lacks %q", find, want)
		}
	}
	if got := r.calls[1].argv[5:]; !slices.Equal(got, []string{"tmux", "list-sessions", "-F", "#{session_activity}"}) {
		t.Errorf("tmux argv = %v", got)
	}
}

// start.quiet-gate: the find walks each session tree only as deep as its
// session files, because a full walk of ~/.claude/projects (GBs, on the
// disk etcd shares) is what the devvm scan guard forbids. A fresh file
// deeper than that, such as a subagent transcript, is not read.
func TestQuietGate_FindScriptIsDepthBounded(t *testing.T) {
	home := t.TempDir()
	mk := func(rel string, age time.Duration) {
		p := filepath.Join(home, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, nil, 0o644); err != nil {
			t.Fatal(err)
		}
		when := time.Now().Add(-age)
		if err := os.Chtimes(p, when, when); err != nil {
			t.Fatal(err)
		}
	}
	run := func() string {
		args := []string{"-c", mtQuietFindScript, "sh"}
		for _, tr := range mtQuietSessionTrees {
			args = append(args, tr.arg(home))
		}
		out, err := exec.Command("sh", args...).Output()
		if err != nil {
			t.Fatal(err)
		}
		return strings.TrimSpace(string(out))
	}
	mk(".claude/projects/p/old.jsonl", 2*time.Hour)
	mk(".claude/projects/p/s1/subagents/agent-a.jsonl", time.Minute)
	mk(".codex/sessions/2027/01/01/old.jsonl", 2*time.Hour)
	if got := run(); got != "" {
		t.Fatalf("found %q below the session depth or outside the window", got)
	}
	mk(".codex/sessions/2027/01/01/new.jsonl", time.Minute)
	if got := run(); !strings.HasSuffix(got, ".codex/sessions/2027/01/01/new.jsonl") {
		t.Fatalf("codex session: got %q", got)
	}
	mk(".pi/agent/sessions/--home--/new.jsonl", time.Minute)
	mk(".claude/projects/p/new.jsonl", time.Minute)
	if got := run(); got == "" {
		t.Fatal("no recent session found")
	}
}

// start.quiet-gate: a recent message makes the user active; a file with no
// message inside the window does not.
func TestQuietGate_ProbeSessionFileIsActivity(t *testing.T) {
	r := &mtQuietFakeRun{findOut: "2027-01-01T22:10:00Z\t/home/emo/.claude/projects/p/idle.jsonl\n" +
		"\t/home/emo/.claude/projects/p/meta-only.jsonl\n" +
		"2027-01-01T22:55:00.123Z\t/home/emo/.codex/sessions/2027/01/01/x.jsonl\n", tmuxErr: errors.New("exit status 1"),
		tmuxStderr: "error connecting to /tmp/tmux-1001/default (No such file or directory)"}
	probe := mtQuietProbeWith(r.run, mtQuietHome, func() time.Time { return mtQuietNow })
	active, why, err := probe(context.Background(), "emo")
	if err != nil || !active || !strings.Contains(why, "/home/emo/.codex/sessions/2027/01/01/x.jsonl") {
		t.Fatalf("probe = %v %q %v, want active naming the file", active, why, err)
	}
}

// start.quiet-gate: tmux activity inside 30 min is activity, older is not.
func TestQuietGate_ProbeTmuxActivity(t *testing.T) {
	for _, tc := range []struct {
		name   string
		out    string
		active bool
	}{
		{"recent", mtQuietEpoch(2*time.Hour) + "\n" + mtQuietEpoch(5*time.Minute) + "\n", true},
		{"old", mtQuietEpoch(2*time.Hour) + "\n" + mtQuietEpoch(31*time.Minute) + "\n", false},
		{"none", "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &mtQuietFakeRun{tmuxOut: tc.out}
			probe := mtQuietProbeWith(r.run, mtQuietHome, func() time.Time { return mtQuietNow })
			active, why, err := probe(context.Background(), "anca")
			if err != nil || active != tc.active {
				t.Fatalf("probe = %v %q %v, want active=%v", active, why, err, tc.active)
			}
			if tc.active && !strings.Contains(why, "tmux") {
				t.Errorf("why %q does not say tmux", why)
			}
		})
	}
}

// start.quiet-gate: a failed read is an error, never "quiet".
func TestQuietGate_ProbeFailedReadIsAnError(t *testing.T) {
	for _, tc := range []struct {
		name string
		r    *mtQuietFakeRun
	}{
		{"find", &mtQuietFakeRun{findErr: errors.New("sudo: a password is required")}},
		{"tmux", &mtQuietFakeRun{tmuxErr: errors.New("exit status 1"), tmuxStderr: "sudo: a password is required"}},
		{"tmux output", &mtQuietFakeRun{tmuxOut: "yesterday\n"}},
		{"session timestamp", &mtQuietFakeRun{findOut: "yesterday\t/home/emo/.claude/projects/p/s.jsonl\n"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			probe := mtQuietProbeWith(tc.r.run, mtQuietHome, func() time.Time { return mtQuietNow })
			if _, _, err := probe(context.Background(), "emo"); err == nil {
				t.Fatal("probe returned no error for a failed read")
			}
		})
	}
	probe := mtQuietProbeWith((&mtQuietFakeRun{}).run, func(string) (string, error) {
		return "", errors.New("user: unknown user ghost")
	}, func() time.Time { return mtQuietNow })
	if _, _, err := probe(context.Background(), "ghost"); err == nil {
		t.Fatal("probe returned no error for an unknown user")
	}
}

// start.quiet-gate: the probe run for real over a home on disk, with sudo
// stripped. An open but idle Claude session appends lines without a
// timestamp (title, mode, permission mode) about hourly, so its file is
// fresh while nobody works in it; that is quiet. A message inside the
// window is activity, whatever the harness.
func TestQuietGate_ProbeJudgesByMessageTimeNotFileTime(t *testing.T) {
	now := time.Now().UTC()
	msg := func(ago time.Duration) string {
		return fmt.Sprintf(`{"type":"user","timestamp":%q}`, now.Add(-ago).Format(time.RFC3339Nano))
	}
	const meta = `{"type":"custom-title","customTitle":"ha-updates","sessionId":"s"}
{"type":"permission-mode","permissionMode":"bypassPermissions","sessionId":"s"}`
	probeHome := func(t *testing.T, files map[string]string) (bool, string) {
		t.Helper()
		home := t.TempDir()
		for rel, body := range files {
			p := filepath.Join(home, rel)
			if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(p, []byte(body+"\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		local := func(ctx context.Context, argv ...string) (string, string, error) {
			argv = argv[5:] // sudo -n -u <user> --
			if argv[0] == "tmux" {
				return "", "no server running on /tmp/tmux-1/default", errors.New("exit status 1")
			}
			return mtQuietExec(ctx, argv...)
		}
		probe := mtQuietProbeWith(local, func(string) (string, error) { return home, nil }, func() time.Time { return now })
		active, why, err := probe(context.Background(), "emo")
		if err != nil {
			t.Fatal(err)
		}
		return active, why
	}

	if active, why := probeHome(t, map[string]string{
		".claude/projects/-home-emo/idle.jsonl": msg(2*time.Hour) + "\n" + meta + "\n" + meta,
	}); active {
		t.Fatalf("idle session whose file only got metadata reads as active: %q", why)
	}
	if active, why := probeHome(t, map[string]string{
		".claude/projects/-home-emo/idle.jsonl":         msg(2*time.Hour) + "\n" + meta,
		".claude/projects/p/s1/subagents/agent-a.jsonl": msg(time.Minute),
	}); active {
		t.Fatalf("a subagent transcript below the session depth was read: %q", why)
	}
	for name, rel := range map[string]string{
		"claude": ".claude/projects/-home-emo/busy.jsonl",
		"codex":  ".codex/sessions/2027/01/01/rollout.jsonl",
		"pi":     ".pi/agent/sessions/--home--/s.jsonl",
	} {
		active, why := probeHome(t, map[string]string{
			".claude/projects/-home-emo/idle.jsonl": msg(2*time.Hour) + "\n" + meta,
			rel:                                     msg(time.Hour) + "\n" + msg(4*time.Minute) + "\n" + meta,
		})
		if !active || !strings.Contains(why, rel) || !strings.Contains(why, "recorded a message 4m0s ago") {
			t.Errorf("%s: a message 4 min ago gives active=%v %q, want active naming %s and 4m0s ago", name, active, why, rel)
		}
	}
}
