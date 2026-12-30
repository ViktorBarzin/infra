package main

// A fake estate for the boot watchdog tests: the host wrapper, the probes, the
// iDRAC, Slack and Forgejo, and a clock. world.run() is one watchdog run.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"
)

type fakeVM struct {
	vmObs
	startedAt  time.Time
	agentDead  bool
	agentLost  bool // the ssh call for its agent ping times out
	stayDown   bool // a start does not take: the VM stays stopped
	stayPaused bool // a resume does not take
}

type fakeIssue struct {
	number   int64
	title    string
	body     string
	labels   []int64
	open     bool
	comments []string
}

type world struct {
	t     *testing.T
	now   time.Time
	power string
	pveUp bool
	// bootID is the host's boot ID; hostDown makes the wrapper silent.
	bootID   string
	hostDown bool
	bootedAt map[string]time.Time // boot ID -> when that boot started
	// guestsLive keeps OPNsense and Home Assistant answering while :8006 and
	// ssh are silent; by default a silent host runs no guests, as in a hang.
	guestsLive bool
	vms        map[int]*fakeVM
	nodes      map[string]bool // nil: the API server does not answer
	held       []string
	dnsUp      bool
	haUp       bool
	markerCode int
	markerEr   error
	gate       upsGate
	journal    string
	wls        []workload
	pods       map[string]string // namespace -> `pods` output

	acts         []string // what the watchdog did to the estate
	hostCalls    []string
	slackDown    bool
	slackCode    int // 429: refuse
	posts        []post
	slackCalls   int
	forgejoDown  bool
	forgejoCode  int
	issues       []*fakeIssue
	forgejoCalls int

	st         bootState
	cfg        bootConfig
	powerActed bool
	saveErr    error    // what saving the state file returns
	lc         []string // the fake lifecycle log, entry 1001 first
	lcErrs     int      // how many lifecycle log reads fail next
	lcBroken   bool     // every lifecycle log read fails
	kernelDown bool     // the host's kernel does not answer TCP: a network cut or a freeze
	idracJob   string   // an iDRAC job running now
	// restartRefusals: how many ForceRestarts the iDRAC refuses next.
	restartRefusals int
}

type post struct {
	threadTS string
	ts       string
	text     string
}

func newWorld(t *testing.T) *world {
	t.Helper()
	dir := t.TempDir()
	w := &world{
		t: t, now: time.Date(2026, 12, 26, 3, 0, 0, 0, time.UTC),
		power: "On", pveUp: true, bootID: "boot-1", dnsUp: true, haUp: true, markerCode: 404,
		gate:    upsGate{ok: true},
		journal: "Dec 26 03:00:01 pve kernel: an error line",
		nodes:   map[string]bool{"k8s-master": true, "k8s-node1": true, "k8s-node5": true, "dell-worker": true},
		cfg: bootConfig{pveURL: "https://pve:8006/", markerURL: "https://marker/", slackChannel: "alerts",
			disableFile: filepath.Join(dir, "powercheck.disable"), issuesFile: filepath.Join(dir, "boot-issues.json")},
	}
	w.bootedAt = map[string]time.Time{"boot-1": w.now.Add(-48 * time.Hour)}
	w.vms = map[int]*fakeVM{}
	for _, v := range []vmObs{
		{ID: 100, Name: "opnsense", Order: 1},
		{ID: 102, Name: "devvm", Order: 2, Agent: true},
		{ID: 220, Name: "docker-registry", Order: 5, Agent: true},
		{ID: 200, Name: "k8s-master", Order: 10, Agent: true},
		{ID: 201, Name: "k8s-node1", Order: 20, Agent: true},
		{ID: 205, Name: "k8s-node5", Order: 20, Agent: true},
		{ID: 103, Name: "home-assistant", Order: 30},
		{ID: 300, Name: "Windows10", Order: 30, Agent: true},
	} {
		v.Status, v.QMP = "running", "running"
		w.vms[v.ID] = &fakeVM{vmObs: v, startedAt: w.now.Add(-48 * time.Hour)}
	}
	w.run() // the first run stores the boot ID
	w.reset()
	return w
}

// reset forgets what was seen so far, so a test asserts on what follows.
func (w *world) reset() { w.acts, w.posts, w.hostCalls = nil, nil, nil }

func (w *world) advance(d time.Duration) *world { w.now = w.now.Add(d); return w }

func (w *world) run() *world {
	w.t.Helper()
	w.lc = append(w.lc, "LOG007") // the iDRAC logs something between runs
	b := &bootRunner{cfg: w.cfg, now: func() time.Time { return w.now }, host: w, probe: w, idrac: w, slack: w, forgejo: w,
		save: func() error { return w.saveErr }}
	b.run(&w.st, w.power, w.gate, w.powerActed)
	return w
}

// runFor runs every 5 min for d.
func (w *world) runFor(d time.Duration) *world {
	for end := w.now.Add(d); w.now.Before(end); {
		w.advance(5 * time.Minute).run()
	}
	return w
}

// boot powers the host off and on and brings it up with a new boot ID, every
// VM freshly started.
func (w *world) boot(id string) *world {
	w.power = "Off"
	w.logReset("SYS1001", "SYS1003")
	w.run()
	w.advance(5 * time.Minute)
	w.power, w.bootID = "On", id
	w.logReset("SYS1000", "SYS1003")
	for _, v := range w.vms {
		v.startedAt = w.now
	}
	return w.run()
}

// ---- hostWrapper ----

func (w *world) call(args ...string) (string, error) {
	w.hostCalls = append(w.hostCalls, strings.Join(args, " "))
	if w.hostDown || w.bootID == "" {
		return "", errors.New("ssh: connect to host: Connection refused")
	}
	vm := func() *fakeVM {
		id, _ := strconv.Atoi(args[1])
		v := w.vms[id]
		if v == nil {
			w.t.Fatalf("wrapper call on a VM that is not a boot VM: %v", args)
		}
		return v
	}
	switch args[0] {
	case "boot-id":
		at, ok := w.bootedAt[w.bootID]
		if !ok { // a boot first seen now started a few minutes ago
			at = w.now.Add(-3 * time.Minute)
			w.bootedAt[w.bootID] = at
		}
		return fmt.Sprintf("%s %.2f\n", w.bootID, w.now.Sub(at).Seconds()), nil
	case "vms":
		var ids []int
		for id := range w.vms {
			ids = append(ids, id)
		}
		sort.Ints(ids)
		var s strings.Builder
		for _, id := range ids {
			v := w.vms[id]
			agent, up := "0", int64(0)
			if v.Agent {
				agent = "1"
			}
			if v.Status == "running" {
				up = int64(w.now.Sub(v.startedAt) / time.Second)
			}
			fmt.Fprintf(&s, "%d\t%s\t%d\t%s\t%s\t%s\t%d\n", v.ID, v.Name, v.Order, agent, v.Status, v.QMP, up)
		}
		return s.String(), nil
	case "status":
		v := vm()
		return fmt.Sprintf("status: %s\nqmpstatus: %s\n", v.Status, v.QMP), nil
	case "start":
		v := vm()
		w.acts = append(w.acts, "start "+args[1])
		if !v.stayDown {
			v.Status, v.QMP, v.startedAt = "running", "running", w.now
		}
		return "", nil
	case "reset":
		vm()
		w.acts = append(w.acts, "reset "+args[1])
		return "", nil
	case "resume":
		v := vm()
		w.acts = append(w.acts, "resume "+args[1])
		if !v.stayPaused {
			v.QMP = "running"
		}
		return "", nil
	case "agent-ping":
		v := vm()
		if v.agentLost {
			return "", errors.New("agent-ping: timed out after 20s")
		}
		if v.agentDead || v.Status != "running" || v.QMP != "running" {
			return "silent\n", errors.New("agent-ping: exit status 1")
		}
		return "ok\n", nil
	case "nodes":
		if w.nodes == nil {
			return "", errors.New("nodes: exit status 1: The connection to the server was refused")
		}
		var s strings.Builder
		for n, r := range w.nodes {
			ready := "False"
			if r {
				ready = "True"
			}
			fmt.Fprintf(&s, "%s\t%s\n", n, ready)
		}
		return s.String(), nil
	case "namespaces":
		s := "default\t\nkube-system\t\n"
		for _, ns := range w.held {
			s += ns + "\tuntil 2026-12-26T12:00:00Z\n"
		}
		return s, nil
	case "workloads":
		var s strings.Builder
		for _, wl := range w.wls {
			fmt.Fprintf(&s, "%s\t%s\t%s\t%d\t%d\t{\"app\":%q}\n", wl.Kind, wl.Namespace, wl.Name, wl.Replicas, wl.Ready, wl.Name)
		}
		return s.String(), nil
	case "pods":
		return w.pods[args[1]], nil
	case "journal":
		return w.journal, nil
	}
	w.t.Fatalf("unexpected wrapper call %v", args)
	return "", nil
}

// ---- prober ----

func (w *world) httpAnswers(url string) bool {
	switch url {
	case w.cfg.pveURL:
		return w.pveUp && w.power == "On"
	case pveHomeAssistantURL:
		return w.haUp && w.guestRuns(vmHomeAssistant)
	}
	w.t.Fatalf("unexpected HTTP probe %s", url)
	return false
}

func (w *world) dnsAnswers(string) bool { return w.dnsUp && w.guestRuns(vmOPNsense) }

func (w *world) guestRuns(id int) bool {
	silent := !w.pveUp && (w.hostDown || w.bootID == "")
	return w.power == "On" && w.vms[id].Status == "running" && (!silent || w.guestsLive)
}

func (w *world) marker(string) (int, error) { return w.markerCode, w.markerEr }

// ---- idracAPI ----

func (w *world) forceRestart() error {
	if w.restartRefusals > 0 {
		w.restartRefusals--
		return fmt.Errorf("reset \"ForceRestart\" unexpected status 503: busy: %w", errResetRefused)
	}
	w.acts = append(w.acts, "ForceRestart")
	w.logReset()
	return nil
}

func (w *world) runningJob() (string, error) { return w.idracJob, nil }

// logReset adds a host reset to the fake lifecycle log, as the iDRAC does at
// every power change and reset.
func (w *world) logReset(ids ...string) {
	if len(ids) == 0 {
		ids = []string{"SYS1003"}
	}
	w.lc = append(w.lc, ids...)
}

// resetsAfter reads the fake log as the iDRAC's: entry 1001 is w.lc[0], newest
// last; a read fails while lcErrs > 0 or lcBroken.
func (w *world) resetsAfter(mark int64) (int64, string, error) {
	if w.lcBroken || w.lcErrs > 0 {
		if w.lcErrs > 0 {
			w.lcErrs--
		}
		return 0, "", errors.New("lifecycle log: HTTP 503")
	}
	newest := int64(1000 + len(w.lc))
	if mark == 0 {
		return newest, "", nil
	}
	if newest < mark {
		return newest, "", errLCRenumbered
	}
	for id := newest; id > mark; id-- {
		if e := w.lc[id-1001]; strings.HasPrefix(e, "SYS100") {
			return newest, e, nil
		}
	}
	return newest, "", nil
}

// tcpRefused models the host's kernel refusing :22: it is up, with no sshd
// (a boot that hung, as in emergency mode), and its network is not cut.
func (w *world) tcpRefused(string) bool {
	return w.power == "On" && !w.kernelDown && w.bootID == ""
}

func (w *world) lifecycleSince(time.Time) (string, error) {
	return "2026-12-26T03:20:00+02:00 RAC0702 Requested system hardreset.\n", nil
}

// ---- slackAPI ----

func (w *world) post(channel, threadTS, text string) (string, string, error) {
	w.slackCalls++
	if w.slackDown {
		return "", "", errors.New("dial tcp: i/o timeout")
	}
	if w.slackCode != 0 {
		return "", "", fmt.Errorf("Slack HTTP %d: %w", w.slackCode, errRefused)
	}
	ts := fmt.Sprintf("1766718000.%06d", w.slackCalls)
	w.posts = append(w.posts, post{threadTS: threadTS, ts: ts, text: text})
	return "C0ALERTS", ts, nil
}

// ---- forgejoAPI ----

func (w *world) forgejoErr() error {
	w.forgejoCalls++
	if w.forgejoDown {
		return errors.New("dial tcp: connection refused")
	}
	if w.forgejoCode != 0 {
		return fmt.Errorf("Forgejo HTTP %d: %w", w.forgejoCode, errRefused)
	}
	return nil
}

func (w *world) brokenLabel() (int64, error) { return 7, w.forgejoErr() }

func (w *world) issueOpen(n int64) (bool, error) {
	if err := w.forgejoErr(); err != nil {
		return false, err
	}
	return w.issue(n).open, nil
}

func (w *world) create(title, body string, labels []int64) (int64, error) {
	if err := w.forgejoErr(); err != nil {
		return 0, err
	}
	is := &fakeIssue{number: int64(len(w.issues) + 1), title: title, body: body, labels: labels, open: true}
	w.issues = append(w.issues, is)
	return is.number, nil
}

func (w *world) comment(n int64, body string) error {
	if err := w.forgejoErr(); err != nil {
		return err
	}
	w.issue(n).comments = append(w.issue(n).comments, body)
	return nil
}

func (w *world) close(n int64) error {
	if err := w.forgejoErr(); err != nil {
		return err
	}
	w.issue(n).open = false
	return nil
}

func (w *world) issue(n int64) *fakeIssue { return w.issues[n-1] }

// ---- assertions ----

func (w *world) wantActs(want ...string) {
	w.t.Helper()
	if strings.Join(w.acts, ", ") != strings.Join(want, ", ") {
		w.t.Fatalf("acts = %q, want %q", w.acts, want)
	}
}

// posted is true when a post contains every part.
func (w *world) posted(parts ...string) bool {
	for _, p := range w.posts {
		all := true
		for _, part := range parts {
			all = all && strings.Contains(p.text, part)
		}
		if all {
			return true
		}
	}
	return false
}

func (w *world) wantPosted(parts ...string) {
	w.t.Helper()
	if !w.posted(parts...) {
		w.t.Fatalf("no Slack post contains %q; posts:\n%s", parts, w.postLog())
	}
}

func (w *world) postLog() string {
	var s []string
	for _, p := range w.posts {
		s = append(s, "  "+p.text)
	}
	return strings.Join(s, "\n")
}

func (w *world) queue() *issueQueue {
	return loadIssueQueue(newQuietStore(w.cfg.issuesFile, w.cfg.cacheDir))
}

func (w *world) pause() {
	if err := os.WriteFile(w.cfg.disableFile, nil, 0o600); err != nil {
		w.t.Fatal(err)
	}
}
