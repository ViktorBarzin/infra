package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// Quiet mode for a planned host restart (spec 007, quiet.*, infra#330).
// Three pieces, each set up to end by itself at the end time on its own
// system, because in a hung boot the devvm is down too:
//
//   - an Alertmanager silence, whose endsAt is the end time;
//   - a HetrixTools scheduled maintenance window per uptime monitor;
//   - the rpi-sofia uplink watcher stopped, with a transient systemd timer
//     on the Pi that starts it again at the end time.
//
// `homelab restart quiet on|off|status` drives it by hand: on before a
// planned restart (runbook.steps), and each piece ends by itself, or off
// lifts them. Gatus is left alone (quiet.gatus). Each piece is
// best-effort: one that fails is named, and the others still go ahead.

const (
	rsQuietComment = "homelab restart quiet mode (planned host restart)"
	rsAMNamespace  = "monitoring"
	rsAMPod        = "prometheus-alertmanager-0"
	rsAMContainer  = "alertmanager"
	rsAMURL        = "http://localhost:9093"
	rsAMMatcher    = `alertname=~".+"`
	rsPiTarget     = "pi@192.168.1.10"
	rsPiWatcher    = "home-uplink-watch.timer"
	rsPiResume     = "homelab-quiet-resume"
)

// rsSilencer is Alertmanager.
type rsSilencer interface {
	Add(ctx context.Context, until time.Time, comment string) (string, error)
	Expire(ctx context.Context, id string) error
	Show(ctx context.Context, id string) (string, error)
}

// rsHetrix is the HetrixTools v3 API.
type rsHetrix interface {
	Monitors(ctx context.Context) ([]rsHetrixMonitor, error)
	Schedule(ctx context.Context, monitorID string, start, end time.Time) (rsHetrixWindow, error)
	Delete(ctx context.Context, id string) error
	EndMaintenance(ctx context.Context, monitorID string) error
	Windows(ctx context.Context) ([]rsHetrixWindow, error)
}

// rsUplink is the uplink watcher on rpi-sofia.
type rsUplink interface {
	// Pause sets the resume timer for until, then stops the watcher. When
	// the timer cannot be set it leaves the watcher running.
	Pause(ctx context.Context, until time.Time) error
	// Resume stops the resume timer and starts the watcher.
	Resume(ctx context.Context) error
	Show(ctx context.Context) (string, error)
}

type rsQuietEnv struct {
	Silence rsSilencer
	Hetrix  rsHetrix
	Uplink  rsUplink
	Now     func() time.Time
	Out     io.Writer
	Path    string
}

// rsQuietWindow is one HetrixTools window quiet mode created.
type rsQuietWindow struct {
	ID        string `json:"id"`
	MonitorID string `json:"monitor_id"`
	Monitor   string `json:"monitor"`
}

// rsQuietRecord is what quiet mode set up, so lifting it lifts exactly
// those (quiet.record).
type rsQuietRecord struct {
	SetAt    time.Time       `json:"set_at"`
	Until    time.Time       `json:"until"`
	Silences []string        `json:"silences,omitempty"`
	Windows  []rsQuietWindow `json:"hetrix_windows,omitempty"`
	// Uplink is the Pi's resume unit while the watcher is stopped.
	Uplink string `json:"uplink_resume_unit,omitempty"`
}

func (r rsQuietRecord) empty() bool {
	return len(r.Silences) == 0 && len(r.Windows) == 0 && r.Uplink == ""
}

// rsStateDir is where quiet mode keeps its record and its lock on this
// machine: ~/.local/state/homelab, or HOMELAB_RESTART_STATE_DIR.
func rsStateDir() (string, error) {
	if d := os.Getenv("HOMELAB_RESTART_STATE_DIR"); d != "" {
		return d, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".local", "state", "homelab"), nil
}

func rsQuietPath() (string, error) {
	d, err := rsStateDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(d, "restart-quiet.json"), nil
}

func rsRemoveFile(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// errRsBusy is another quiet on or off of this user that is running.
var errRsBusy = errors.New("another homelab restart quiet on or off is running")

// rsLock keeps two quiet on or off runs of this user from writing the
// record at the same time.
func rsLock() (func(), error) {
	dir, err := rsStateDir()
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(filepath.Join(dir, "restart.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, errRsBusy
		}
		return nil, err
	}
	return func() { f.Close() }, nil
}

func rsSleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// rsReadQuiet reads the record. A record past its end time is returned
// with live false.
func rsReadQuiet(path string, now time.Time) (rec rsQuietRecord, exists, live bool, err error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return rec, false, false, nil
	}
	if err != nil {
		return rec, false, false, err
	}
	if err := json.Unmarshal(raw, &rec); err != nil {
		return rec, false, false, fmt.Errorf("read %s: %w", path, err)
	}
	return rec, true, now.Before(rec.Until), nil
}

func rsSaveQuiet(path string, rec rsQuietRecord) error {
	if rec.empty() {
		return rsRemoveFile(path)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(rec, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(raw, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// rsQuietOn starts quiet mode until until (quiet.on, quiet.again). It
// returns one line for each piece that is not quiet.
func rsQuietOn(ctx context.Context, env rsQuietEnv, until time.Time) []string {
	out := env.Out
	until = until.UTC().Truncate(time.Second)
	old, _, live, err := rsReadQuiet(env.Path, env.Now())
	var problems []string
	if err != nil {
		problems = append(problems, "quiet record: "+err.Error())
	}
	if !live {
		old = rsQuietRecord{}
	}
	rec := rsQuietRecord{SetAt: env.Now().UTC(), Until: until}
	save := func() {
		if err := rsSaveQuiet(env.Path, rec); err != nil {
			problems = append(problems, fmt.Sprintf("quiet record %s: %v", env.Path, err))
		}
	}
	fmt.Fprintf(out, "Quiet mode until %s:\n", until.Format(time.RFC3339))

	// 1. Alertmanager.
	if id, err := env.Silence.Add(ctx, until, rsQuietComment); err != nil {
		problems = append(problems, "Alertmanager is not silenced: "+err.Error())
		rec.Silences = old.Silences
	} else {
		rec.Silences = []string{id}
		fmt.Fprintf(out, "  Alertmanager: silence %s (%s) ends at %s\n", id, rsAMMatcher, until.Format(time.RFC3339))
		for _, o := range old.Silences {
			if o == id {
				continue
			}
			if err := env.Silence.Expire(ctx, o); err != nil {
				fmt.Fprintf(out, "  Alertmanager: could not expire the earlier silence %s, kept in the record: %v\n", o, err)
				rec.Silences = append(rec.Silences, o)
			}
		}
	}
	save()

	// 2. HetrixTools.
	rec.Windows = old.Windows
	if mons, err := env.Hetrix.Monitors(ctx); err != nil {
		problems = append(problems, "HetrixTools monitors are not in maintenance: "+err.Error())
	} else {
		start := env.Now()
		replaced := map[string]bool{}
		var fresh []rsQuietWindow
		var missed []string
		var firstErr error
		for _, m := range mons {
			// After one failure the rest would most likely fail the same
			// way, and each call spends the budget (quiet.hetrix-budget).
			if firstErr != nil {
				missed = append(missed, m.Name)
				continue
			}
			w, err := env.Hetrix.Schedule(ctx, m.ID, start, until)
			if err != nil {
				missed = append(missed, m.Name)
				firstErr = err
				continue
			}
			replaced[m.ID] = true
			fresh = append(fresh, rsQuietWindow{ID: w.ID, MonitorID: m.ID, Monitor: m.Name})
		}
		var kept []rsQuietWindow
		for _, o := range old.Windows {
			if !replaced[o.MonitorID] {
				kept = append(kept, o)
				continue
			}
			if err := env.Hetrix.Delete(ctx, o.ID); err != nil && !rsHetrixNotFound(err) {
				fmt.Fprintf(out, "  HetrixTools: could not delete the earlier window %s (%s), kept in the record: %v\n", o.ID, o.Monitor, err)
				kept = append(kept, o)
			}
		}
		rec.Windows = append(fresh, kept...)
		if len(fresh) > 0 {
			fmt.Fprintf(out, "  HetrixTools: %d of %d uptime monitors in maintenance without notifications, %s to %s UTC\n",
				len(fresh), len(mons), rsHetrixStart(start).Format(rsHetrixTime), rsCeilMinute(until).Format(rsHetrixTime))
		}
		if len(missed) > 0 {
			problems = append(problems, fmt.Sprintf("HetrixTools: %d of %d monitors are not in maintenance (%s): %v",
				len(missed), len(mons), strings.Join(missed, ", "), firstErr))
		}
	}
	save()

	// 3. The uplink watcher on rpi-sofia.
	if err := env.Uplink.Pause(ctx, until); err != nil {
		problems = append(problems, "the rpi-sofia uplink watcher is not stopped: "+err.Error())
		rec.Uplink = old.Uplink
	} else {
		rec.Uplink = rsPiResume
		fmt.Fprintf(out, "  rpi-sofia: %s stopped; %s.timer starts it at %s\n", rsPiWatcher, rsPiResume, until.Format(time.RFC3339))
	}
	save()
	fmt.Fprintf(out, "  Recorded in %s. Gatus still posts to #alerts.\n", env.Path)
	return problems
}

// rsQuietOff lifts every recorded piece and returns one line for each it
// could not lift (quiet.off).
func rsQuietOff(ctx context.Context, env rsQuietEnv) []string {
	out := env.Out
	rec, exists, live, err := rsReadQuiet(env.Path, env.Now())
	if err != nil {
		return []string{"quiet record: " + err.Error()}
	}
	if !exists {
		fmt.Fprintln(out, "Quiet mode is off: nothing is recorded.")
		return nil
	}
	if !live {
		fmt.Fprintf(out, "Quiet mode ended by itself at %s; the record is removed.\n", rec.Until.Format(time.RFC3339))
		if err := rsRemoveFile(env.Path); err != nil {
			return []string{"quiet record: " + err.Error()}
		}
		return nil
	}
	var problems []string
	fmt.Fprintln(out, "Lifting quiet mode:")

	var silences []string
	for _, id := range rec.Silences {
		if err := env.Silence.Expire(ctx, id); err != nil {
			problems = append(problems, fmt.Sprintf("Alertmanager silence %s is not expired: %v", id, err))
			silences = append(silences, id)
			continue
		}
		fmt.Fprintf(out, "  Alertmanager: silence %s expired\n", id)
	}
	rec.Silences = silences

	var windows []rsQuietWindow
	deleted := 0
	for _, w := range rec.Windows {
		// Delete the window first, so it cannot start maintenance again,
		// then end the maintenance it may have started.
		if err := env.Hetrix.Delete(ctx, w.ID); err != nil && !rsHetrixNotFound(err) {
			problems = append(problems, fmt.Sprintf("HetrixTools window %s (%s) is not deleted: %v", w.ID, w.Monitor, err))
			windows = append(windows, w)
			continue
		}
		if err := env.Hetrix.EndMaintenance(ctx, w.MonitorID); err != nil {
			problems = append(problems, fmt.Sprintf("HetrixTools monitor %s may still be in maintenance: %v", w.Monitor, err))
			windows = append(windows, w)
			continue
		}
		deleted++
	}
	if deleted > 0 {
		fmt.Fprintf(out, "  HetrixTools: deleted %d maintenance windows and took their monitors out of maintenance\n", deleted)
	}
	rec.Windows = windows

	if rec.Uplink != "" {
		if err := env.Uplink.Resume(ctx); err != nil {
			problems = append(problems, "the rpi-sofia uplink watcher is not started: "+err.Error())
		} else {
			fmt.Fprintf(out, "  rpi-sofia: %s.timer stopped, %s started\n", rsPiResume, rsPiWatcher)
			rec.Uplink = ""
		}
	}
	if err := rsSaveQuiet(env.Path, rec); err != nil {
		problems = append(problems, "quiet record: "+err.Error())
	}
	if rec.empty() {
		fmt.Fprintln(out, "Quiet mode is off.")
	}
	return problems
}

// rsQuietStatus prints the record and each piece's live state
// (quiet.status). It changes nothing.
func rsQuietStatus(ctx context.Context, env rsQuietEnv) error {
	out := env.Out
	rec, exists, live, err := rsReadQuiet(env.Path, env.Now())
	if err != nil {
		return err
	}
	switch {
	case !exists:
		fmt.Fprintf(out, "Quiet mode is off: nothing is recorded in %s.\n", env.Path)
	case !live:
		fmt.Fprintf(out, "Quiet mode ended by itself at %s (record %s).\n", rec.Until.Format(time.RFC3339), env.Path)
	default:
		fmt.Fprintf(out, "Quiet mode until %s, set at %s (record %s).\n",
			rec.Until.Format(time.RFC3339), rec.SetAt.Format(time.RFC3339), env.Path)
	}
	if !exists {
		rsPrintUplink(ctx, env)
		return nil
	}
	for _, id := range rec.Silences {
		s, err := env.Silence.Show(ctx, id)
		if err != nil {
			s = "cannot read: " + err.Error()
		}
		fmt.Fprintf(out, "  Alertmanager silence %s: %s\n", id, s)
	}
	if len(rec.Windows) > 0 {
		ws, err := env.Hetrix.Windows(ctx)
		if err != nil {
			fmt.Fprintf(out, "  HetrixTools: %d windows recorded; cannot list them: %v\n", len(rec.Windows), err)
		} else {
			byID := map[string]rsHetrixWindow{}
			for _, w := range ws {
				byID[w.ID] = w
			}
			fmt.Fprintf(out, "  HetrixTools: %d windows recorded:\n", len(rec.Windows))
			for _, r := range rec.Windows {
				w, ok := byID[r.ID]
				if !ok {
					fmt.Fprintf(out, "    %-34s %s: not scheduled any more\n", r.Monitor, r.ID)
					continue
				}
				notify := "without notifications"
				if w.WithNotifications {
					notify = "WITH notifications"
				}
				fmt.Fprintf(out, "    %-34s %s to %s %s, %s\n", r.Monitor, w.Start, w.End, w.Timezone, notify)
			}
		}
	}
	rsPrintUplink(ctx, env)
	return nil
}

func rsPrintUplink(ctx context.Context, env rsQuietEnv) {
	s, err := env.Uplink.Show(ctx)
	if err != nil {
		s = "cannot read: " + err.Error()
	}
	fmt.Fprintf(env.Out, "  rpi-sofia:\n%s", rsIndent(s, "    "))
}

func rsIndent(s, pre string) string {
	var b strings.Builder
	for _, l := range strings.Split(strings.TrimRight(s, "\n"), "\n") {
		b.WriteString(pre + l + "\n")
	}
	return b.String()
}

func rsPrintQuietProblems(out io.Writer, problems []string) {
	for _, p := range problems {
		fmt.Fprintf(out, "WARNING, not quiet: %s\n", p)
	}
}

// ---- real adapters --------------------------------------------------------------

func rsQuietRealEnv(out io.Writer) (rsQuietEnv, error) {
	path, err := rsQuietPath()
	if err != nil {
		return rsQuietEnv{}, err
	}
	return rsQuietEnv{
		Silence: rsAMSilencer{k: mtKubectl{run: mtRunKubectl, api: kubeLive}},
		Hetrix:  newRsHetrixClient(),
		Uplink:  rsPiUplink{Target: rsPiTarget},
		Now:     time.Now,
		Out:     out,
		Path:    path,
	}, nil
}

// rsAMSilencer runs amtool in the Alertmanager pod, as the runbook did.
type rsAMSilencer struct{ k mtKubectl }

func (a rsAMSilencer) exec(ctx context.Context, argv ...string) (string, error) {
	var buf bytes.Buffer
	err := a.k.Exec(ctx, rsAMNamespace, rsAMPod, rsAMContainer, argv, nil, &buf)
	return strings.TrimSpace(buf.String()), err
}

func rsAMAddArgv(until time.Time, comment string) []string {
	return []string{"amtool", "silence", "add", "--alertmanager.url=" + rsAMURL,
		"--end=" + until.UTC().Format(time.RFC3339), "--comment=" + comment, rsAMMatcher}
}

func (a rsAMSilencer) Add(ctx context.Context, until time.Time, comment string) (string, error) {
	id, err := a.exec(ctx, rsAMAddArgv(until, comment)...)
	if err != nil {
		return "", err
	}
	if id == "" || strings.ContainsAny(id, " \n") {
		return "", fmt.Errorf("amtool gave no silence ID: %q", id)
	}
	return id, nil
}

func (a rsAMSilencer) Expire(ctx context.Context, id string) error {
	_, err := a.exec(ctx, "amtool", "silence", "expire", "--alertmanager.url="+rsAMURL, id)
	return err
}

func (a rsAMSilencer) Show(ctx context.Context, id string) (string, error) {
	raw, err := a.exec(ctx, "wget", "-qO-", rsAMURL+"/api/v2/silence/"+id)
	if err != nil {
		return "", err
	}
	return rsSilenceLine([]byte(raw))
}

func rsSilenceLine(raw []byte) (string, error) {
	var s struct {
		Status struct {
			State string `json:"state"`
		} `json:"status"`
		EndsAt   time.Time `json:"endsAt"`
		Matchers []struct {
			Name    string `json:"name"`
			Value   string `json:"value"`
			IsRegex bool   `json:"isRegex"`
		} `json:"matchers"`
	}
	if err := json.Unmarshal(raw, &s); err != nil {
		return "", fmt.Errorf("read the silence: %w", err)
	}
	var m []string
	for _, x := range s.Matchers {
		op := "="
		if x.IsRegex {
			op = "=~"
		}
		m = append(m, fmt.Sprintf("%s%s%q", x.Name, op, x.Value))
	}
	return fmt.Sprintf("%s, ends at %s, matchers %s", s.Status.State, s.EndsAt.UTC().Format(time.RFC3339), strings.Join(m, ",")), nil
}

// rsPiUplink drives the watcher over ssh with sudo.
type rsPiUplink struct{ Target string }

func (p rsPiUplink) run(ctx context.Context, script string) (string, error) {
	cmd := exec.CommandContext(ctx, "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", p.Target, script)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return stdout.String(), fmt.Errorf("ssh %s: %w: %s", p.Target, err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), nil
}

// rsPiPauseScript sets the resume timer first, and stops the watcher only
// once it is set (quiet.uplink).
func rsPiPauseScript(until time.Time) string {
	at := until.UTC().Format("2006-01-02 15:04:05") + " UTC"
	return strings.Join([]string{
		"sudo -n systemctl stop " + rsPiResume + ".timer 2>/dev/null",
		"sudo -n systemctl reset-failed " + rsPiResume + ".timer " + rsPiResume + ".service 2>/dev/null",
		"if ! sudo -n systemd-run --quiet --unit=" + rsPiResume + " --on-calendar=" + shellQuote(at) +
			" --timer-property=AccuracySec=1s /usr/bin/systemctl start " + rsPiWatcher + "; then " +
			"sudo -n systemctl start " + rsPiWatcher + "; echo 'could not set the resume timer, so the watcher keeps running' >&2; exit 1; fi",
		"sudo -n systemctl stop " + rsPiWatcher,
	}, "\n")
}

func rsPiResumeScript() string {
	return strings.Join([]string{
		"sudo -n systemctl stop " + rsPiResume + ".timer 2>/dev/null",
		"sudo -n systemctl reset-failed " + rsPiResume + ".timer " + rsPiResume + ".service 2>/dev/null",
		"sudo -n systemctl start " + rsPiWatcher,
	}, "\n")
}

func rsPiShowScript() string {
	return "echo \"" + rsPiWatcher + ": $(systemctl is-active " + rsPiWatcher + ")\"\n" +
		"echo \"" + rsPiResume + ".timer: $(systemctl is-active " + rsPiResume + ".timer)\"\n" +
		"systemctl list-timers --all --no-pager " + rsPiWatcher + " " + rsPiResume + ".timer | head -n 3"
}

func (p rsPiUplink) Pause(ctx context.Context, until time.Time) error {
	_, err := p.run(ctx, rsPiPauseScript(until))
	return err
}

func (p rsPiUplink) Resume(ctx context.Context) error {
	_, err := p.run(ctx, rsPiResumeScript())
	return err
}

func (p rsPiUplink) Show(ctx context.Context) (string, error) {
	return p.run(ctx, rsPiShowScript())
}

// ---- the verb -------------------------------------------------------------------

func restartQuietMain(args []string) error {
	if len(args) == 0 {
		fmt.Print(rsUsage["quiet"])
		return nil
	}
	verb, rest := args[0], args[1:]
	switch verb {
	case "-h", "--help", "help":
		fmt.Print(rsUsage["quiet"])
		return nil
	case "on", "off", "status":
	default:
		return fmt.Errorf("restart quiet: unknown verb %q; use on, off or status", verb)
	}
	a, err := rsParseArgs("quiet "+verb, rest)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["quiet"])
		}
		return err
	}
	env, err := rsQuietRealEnv(os.Stdout)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	if verb == "status" {
		return rsQuietStatus(ctx, env)
	}
	unlock, err := rsLock()
	if err != nil {
		return fmt.Errorf("restart quiet %s: %w", verb, err)
	}
	defer unlock()
	var problems []string
	if verb == "on" {
		problems = rsQuietOn(ctx, env, env.Now().Add(a.For))
	} else {
		problems = rsQuietOff(ctx, env)
	}
	if len(problems) > 0 {
		rsPrintQuietProblems(os.Stdout, problems)
		return fmt.Errorf("restart quiet %s: %d piece(s) failed", verb, len(problems))
	}
	return nil
}
