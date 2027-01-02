package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

// The quiet gate (spec 005 start.quiet-gate): start and drill outage refuse
// while a user of the devvm other than the operator was active in the last
// mtQuietWindow. Activity is a message a Claude, Codex or Pi session
// recorded, or tmux activity. A session file's mtime alone is not: an open
// but idle Claude session appends lines without a timestamp (title, mode,
// permission mode) about hourly, which kept the gate refusing all night on
// 2027-01-02 while nobody worked. The reads run as each user with sudo -n,
// because homes are private.

// mtQuietWindow is how recent activity must be to count.
const mtQuietWindow = 30 * time.Minute

// mtQuietMap is the file that lists the devvm's users, generated from
// roster.yaml by t3-provision-users.
const mtQuietMap = "/etc/ttyd-user-map"

// mtQuietSessionTrees are the agent session trees under a user's home and
// the depth of their session files: Claude's <project>/<id>.jsonl, Codex's
// YYYY/MM/DD/<file>.jsonl, Pi's <cwd>/<file>.jsonl. The find goes no
// deeper: ~/.claude/projects holds GBs of subagent transcripts on the disk
// etcd shares, and the devvm scan guard forbids a full walk of it.
var mtQuietSessionTrees = []mtQuietTree{
	{".claude/projects", 2},
	{".codex/sessions", 4},
	{".pi/agent/sessions", 2},
}

type mtQuietTree struct {
	dir   string
	depth int
}

// arg is the tree as mtQuietFindScript takes it: "<depth>:<path>".
func (t mtQuietTree) arg(home string) string {
	return strconv.Itoa(t.depth) + ":" + filepath.Join(home, t.dir)
}

// mtQuietProbe says whether user was active in the last mtQuietWindow, and
// why. An error means it could not tell.
type mtQuietProbe func(ctx context.Context, user string) (active bool, why string, err error)

// mtQuietRun runs argv on the devvm and returns its stdout and stderr.
type mtQuietRun func(ctx context.Context, argv ...string) (stdout, stderr string, err error)

// mtParseUserMap returns the OS users of /etc/ttyd-user-map, whose lines
// are "<authuser>=<osuser>", unique and sorted. Blank lines, comments and
// lines without an OS user are skipped.
func mtParseUserMap(raw []byte) []string {
	var users []string
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		_, osUser, ok := strings.Cut(line, "=")
		if osUser = strings.TrimSpace(osUser); ok && osUser != "" {
			users = append(users, osUser)
		}
	}
	slices.Sort(users)
	return slices.Compact(users)
}

// mtQuietGate refuses while a user in mapPath other than operator is
// active, and names each one. A missing or empty map, or a read that
// fails, refuses too: the gate cannot tell who is online.
func mtQuietGate(ctx context.Context, mapPath, operator string, probe mtQuietProbe) error {
	const override = "pass --despite-users to go ahead anyway"
	raw, err := os.ReadFile(mapPath)
	if err != nil {
		return fmt.Errorf("quiet gate: cannot tell who is online: %v; %s", err, override)
	}
	users := mtParseUserMap(raw)
	if len(users) == 0 {
		return fmt.Errorf("quiet gate: cannot tell who is online: %s lists no users; %s", mapPath, override)
	}
	var active, failed []string
	for _, u := range users {
		if u == operator {
			continue
		}
		on, why, err := probe(ctx, u)
		switch {
		case err != nil:
			failed = append(failed, fmt.Sprintf("%s (%v)", u, err))
		case on:
			active = append(active, fmt.Sprintf("%s (%s)", u, why))
		}
	}
	var parts []string
	if len(active) > 0 {
		parts = append(parts, fmt.Sprintf("active in the last %d min: %s",
			int(mtQuietWindow.Minutes()), strings.Join(active, ", ")))
	}
	if len(failed) > 0 {
		parts = append(parts, "cannot tell whether these users are online: "+strings.Join(failed, ", "))
	}
	if len(parts) == 0 {
		return nil
	}
	return fmt.Errorf("quiet gate: %s; wait for them or %s", strings.Join(parts, "; "), override)
}

// newMtQuietProbe is the real probe: sudo -n on the devvm, homes from the
// password database, the system clock.
func newMtQuietProbe() mtQuietProbe {
	home := func(name string) (string, error) {
		u, err := user.Lookup(name)
		if err != nil {
			return "", err
		}
		return u.HomeDir, nil
	}
	return mtQuietProbeWith(mtQuietExec, home, time.Now)
}

// mtQuietFindScript runs as the user. Each argument is "<depth>:<tree>";
// it skips a tree that does not exist, because a user who never ran Codex
// has no ~/.codex. For each session file changed inside the window it
// prints "<newest timestamp>\t<path>", the timestamp taken from the last
// line that has one (empty when none does). tac reads from the end, so
// grep stops at the last message without reading the whole file. -H
// follows a tree that is a symlink. No argument is interpolated.
var mtQuietFindScript = `files=$(for a do
  d=${a#*:}
  [ -d "$d" ] || continue
  find -H "$d" -maxdepth "${a%%:*}" -type f -name '*.jsonl' -mmin -` + strconv.Itoa(int(mtQuietWindow.Minutes())) + ` -print || exit 1
done) || exit 1
printf '%s\n' "$files" | while IFS= read -r f; do
  [ -n "$f" ] || continue
  [ -r "$f" ] || { echo "cannot read $f" >&2; exit 1; }
  t=$(tac -- "$f" | grep -m1 -o '"timestamp":"[^"]*"' | sort | tail -n 1)
  t=${t#'"timestamp":"'}
  printf '%s\t%s\n' "${t%'"'}" "$f"
done`

// mtQuietLastMessage reads mtQuietFindScript's output and returns the
// newest message and its file, or the zero time when no file holds one.
func mtQuietLastMessage(out string) (time.Time, string, error) {
	var last time.Time
	var file string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		ts, path, ok := strings.Cut(line, "\t")
		if !ok || ts == "" {
			continue
		}
		t, err := time.Parse(time.RFC3339Nano, ts)
		if err != nil {
			return time.Time{}, "", fmt.Errorf("reading session files: %s has timestamp %q", path, ts)
		}
		if t.After(last) {
			last, file = t, path
		}
	}
	return last, file, nil
}

// mtQuietProbeWith builds the probe from its effects, for tests.
func mtQuietProbeWith(run mtQuietRun, home func(string) (string, error), now func() time.Time) mtQuietProbe {
	return func(ctx context.Context, name string) (bool, string, error) {
		dir, err := home(name)
		if err != nil {
			return false, "", err
		}
		as := []string{"sudo", "-n", "-u", name, "--"}
		var why []string

		find := append(slices.Clone(as), "sh", "-c", mtQuietFindScript, "sh")
		for _, t := range mtQuietSessionTrees {
			find = append(find, t.arg(dir))
		}
		out, _, err := run(ctx, find...)
		if err != nil {
			return false, "", fmt.Errorf("reading session files: %w", err)
		}
		last, path, err := mtQuietLastMessage(out)
		if err != nil {
			return false, "", err
		}
		if ago := now().Sub(last); !last.IsZero() && ago < mtQuietWindow {
			why = append(why, fmt.Sprintf("session %s recorded a message %s ago", path, ago.Round(time.Minute)))
		}

		out, stderr, err := run(ctx, append(slices.Clone(as), "tmux", "list-sessions", "-F", "#{session_activity}")...)
		if err != nil && !mtTmuxNoServer(stderr) {
			return false, "", fmt.Errorf("reading tmux sessions: %w: %s", err, strings.TrimSpace(stderr))
		}
		if err == nil {
			last, err := mtTmuxLastActivity(out)
			if err != nil {
				return false, "", err
			}
			if ago := now().Sub(last); !last.IsZero() && ago < mtQuietWindow {
				why = append(why, fmt.Sprintf("tmux activity %s ago", ago.Round(time.Minute)))
			}
		}
		return len(why) > 0, strings.Join(why, ", "), nil
	}
}

// mtTmuxNoServer is true when tmux failed only because the user runs no
// tmux server: no socket, or a stale one.
func mtTmuxNoServer(stderr string) bool {
	return strings.Contains(stderr, "no server running") || strings.Contains(stderr, "error connecting to")
}

// mtTmuxLastActivity returns the newest session_activity, in Unix seconds
// one per line, or the zero time when there are no sessions.
func mtTmuxLastActivity(out string) (time.Time, error) {
	var last time.Time
	for _, line := range strings.Fields(out) {
		sec, err := strconv.ParseInt(line, 10, 64)
		if err != nil {
			return time.Time{}, fmt.Errorf("reading tmux sessions: session_activity %q is not a time", line)
		}
		if t := time.Unix(sec, 0); t.After(last) {
			last = t
		}
	}
	return last, nil
}

// mtQuietExec is the real mtQuietRun.
func mtQuietExec(ctx context.Context, argv ...string) (string, string, error) {
	if len(argv) == 0 {
		return "", "", errors.New("empty command")
	}
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err != nil {
		err = fmt.Errorf("%s: %w: %s", strings.Join(argv[:min(len(argv), 6)], " "), err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), stderr.String(), err
}
