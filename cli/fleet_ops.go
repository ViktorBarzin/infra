package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"text/tabwriter"
	"time"
)

// The verbs that talk to the boxes over SSH: run and status (reset is in
// fleet_reset.go). A box admits the fleet-ops key only for `sudo -n
// /usr/local/sbin/fleet-ops run|status|tunnel|history|reset` (ha-fleet/fleet,
// the fleet-ops-ssh wrapper); a Box on a Release from before history or
// reset refuses that verb.

const (
	fleetSSHUser       = "fleet"
	fleetOpsPath       = "/usr/local/sbin/fleet-ops"
	fleetStatusTimeout = 20 * time.Second
	fleetRunTimeout    = 30 * time.Second
	// fleet-ops tunnel waits up to 120 s for each of two connectors.
	fleetTunnelTimeout = 6 * time.Minute
	fleetParallel      = 8
	// The longest line fleet-ops may print: a history of fleetMaxEvents
	// events fits with room to spare.
	fleetMaxOpsLine = 1 << 20
	// What one `fleet-ops history` call may return.
	fleetMaxEvents    = 500
	fleetMaxEventText = 1000
	fleetMaxFields    = 20
)

var (
	fleetReleaseRe   = lazyRegexp(`^[0-9a-f]{40}$`)
	fleetHAVersionRe = lazyRegexp(`^[0-9A-Za-z][0-9A-Za-z.+_-]{0,39}$`)
	// A journald cursor ("s=...;i=...;b=...;m=...;t=...;x=...").
	fleetCursorRe = lazyRegexp(`^[A-Za-z0-9=;:._-]{1,512}$`)
	// An event kind and a field name: FLEET_* lowercased without the prefix.
	fleetEventNameRe = lazyRegexp(`^[a-z][a-z0-9_]{0,39}$`)
	fleetMACRe       = lazyRegexp(`^[0-9a-f]{2}(:[0-9a-f]{2}){5}$`)
)

// fleetSSHArgs is the ssh command line for one fleet-ops verb. key and
// proxy come from FLEET_SSH_KEY and FLEET_SSH_PROXY and may be empty.
func fleetSSHArgs(host, verb, key, proxy, knownHosts string) []string {
	args := []string{"-T",
		"-o", "BatchMode=yes",
		"-o", "ConnectTimeout=10",
		"-o", "StrictHostKeyChecking=accept-new",
		"-o", "UserKnownHostsFile=" + knownHosts,
		"-o", "ServerAliveInterval=15",
		"-o", "ServerAliveCountMax=4",
	}
	if key != "" {
		args = append(args, "-i", key, "-o", "IdentitiesOnly=yes")
	}
	if proxy != "" {
		args = append(args, "-o", "ProxyCommand="+proxy)
	}
	return append(args, fleetSSHUser+"@"+host, "sudo -n "+fleetOpsPath+" "+verb)
}

// realFleetSSH runs the system ssh binary. Host keys are learnt on first
// contact into $HOME/.config/homelab/fleet_known_hosts.
func realFleetSSH(ctx context.Context, host, verb, stdin string) (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(home, ".config", "homelab")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	args := fleetSSHArgs(host, verb, os.Getenv("FLEET_SSH_KEY"), os.Getenv("FLEET_SSH_PROXY"), filepath.Join(dir, "fleet_known_hosts"))
	cmd := exec.CommandContext(ctx, "ssh", args...)
	cmd.Stdin = strings.NewReader(stdin)
	cmd.WaitDelay = 2 * time.Second
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err = cmd.Run()
	if ctx.Err() != nil {
		return "", fmt.Errorf("fleet-ops %s on %s: no answer within the time limit", verb, host)
	}
	if err != nil {
		return "", fmt.Errorf("fleet-ops %s on %s: %v: %s", verb, host, err, fleetLastLine(stderr.String(), 200))
	}
	return stdout.String(), nil
}

// fleetLastLine is the last non-empty line of s, cut to max bytes.
func fleetLastLine(s string, max int) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	l := strings.TrimSpace(lines[len(lines)-1])
	if len(l) > max {
		l = l[:max] + "..."
	}
	return l
}

// fleetOps runs one verb on a box and decodes the JSON line it prints last.
func (e fleetEnv) fleetOps(host, verb, stdin string, timeout time.Duration, out any) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return e.fleetOpsCtx(ctx, host, verb, stdin, out)
}

func (e fleetEnv) fleetOpsCtx(ctx context.Context, host, verb, stdin string, out any) error {
	raw, err := e.ssh(ctx, host, verb, stdin)
	if err != nil {
		return err
	}
	if err := json.Unmarshal([]byte(fleetLastLine(raw, fleetMaxOpsLine)), out); err != nil {
		return fmt.Errorf("fleet-ops %s on %s printed no JSON line", verb, host)
	}
	return nil
}

// fleetEach calls fn for every item, at most fleetParallel at a time, and
// returns the results in the items' order.
func fleetEach[T any](items []string, fn func(string) T) []T {
	out := make([]T, len(items))
	sem := make(chan struct{}, fleetParallel)
	var wg sync.WaitGroup
	for i, it := range items {
		wg.Add(1)
		sem <- struct{}{}
		go func() {
			defer wg.Done()
			defer func() { <-sem }()
			out[i] = fn(it)
		}()
	}
	wg.Wait()
	return out
}

// fleetTargets is the sorted slug list of a verb that takes <slug> or --all.
func fleetTargets(sites map[string]fleetSite, slug string, all bool) ([]string, error) {
	if all {
		return sortedKeys(sites), nil
	}
	if _, ok := sites[slug]; !ok {
		return nil, fmt.Errorf("site %s is not in the site list", slug)
	}
	return []string{slug}, nil
}

// parseFleetTargetArgs reads `<slug>` or `--all`, plus up to wantPos more
// positional arguments, which it returns.
func parseFleetTargetArgs(verb string, args []string, wantPos int) (slug string, all bool, rest []string, err error) {
	var pos []string
	for _, a := range args {
		if !strings.HasPrefix(a, "-") {
			pos = append(pos, a)
			continue
		}
		switch name, _, _ := flagToken(a); name {
		case "all":
			all = true
		default:
			return "", false, nil, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
	}
	need := wantPos + 1
	if all {
		need = wantPos
	}
	if len(pos) != need {
		return "", false, nil, fmt.Errorf("usage: homelab fleet %s", verb)
	}
	if !all {
		slug, pos = pos[0], pos[1:]
		if err := validateFleetSlug(slug); err != nil {
			return "", false, nil, err
		}
	}
	return slug, all, pos, nil
}

// ---- fleet run ------------------------------------------------------------------

// fleetRun starts fleet-pull on one box or on every online box. With --all an
// offline box is skipped; a box that is online and does not start fails the
// verb.
func fleetRun(e fleetEnv, slug string, all bool) error {
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return err
	}
	targets, err := fleetTargets(sites, slug, all)
	if err != nil {
		return err
	}
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return err
	}
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return fmt.Errorf("listing Headscale nodes: %w", err)
	}
	type result struct {
		line    string
		failed  bool
		offline bool
	}
	results := fleetEach(targets, func(s string) result {
		n, ok := siteNode(nodes, s, sites[s].RenamingTo)
		if !ok || !n.Online || n.ipv4() == "" {
			return result{line: "offline, not started", offline: true}
		}
		var out struct {
			Started bool `json:"started"`
		}
		if err := e.fleetOps(n.ipv4(), "run", "", fleetRunTimeout, &out); err != nil {
			return result{line: "failed: " + err.Error(), failed: true}
		}
		if !out.Started {
			return result{line: "failed: fleet-ops run did not start fleet-pull", failed: true}
		}
		return result{line: "fleet-pull started"}
	})
	failed := 0
	for i, r := range results {
		fmt.Fprintf(e.stdout, "%s: %s\n", targets[i], r.line)
		if r.failed || (r.offline && !all) {
			failed++
		}
	}
	if failed > 0 {
		return fmt.Errorf("%d of %d site(s) did not start a run", failed, len(targets))
	}
	return nil
}

// ---- fleet status ---------------------------------------------------------------

// fleetRunState is what `fleet-ops status` prints, checked field by field.
type fleetRunState struct {
	Result     string  `json:"result"`
	RC         *int    `json:"rc"`
	FinishedAt *string `json:"finished_at"`
	Release    *string `json:"release"`
	HAVersion  *string `json:"ha_version"`
	// The box's disk protection; null on a box from before these fields, or
	// when the box cannot tell.
	SecureBoot *bool `json:"secure_boot"`
	Encrypted  *bool `json:"encrypted"`
	Sealed     *bool `json:"sealed"`
}

func (r fleetRunState) check() error {
	switch r.Result {
	case "ok", "failed", "unknown":
	default:
		return fmt.Errorf("result %q is not ok, failed or unknown", r.Result)
	}
	if r.FinishedAt != nil {
		if _, err := time.Parse(time.RFC3339, *r.FinishedAt); err != nil {
			return fmt.Errorf("finished_at %q is not RFC 3339", *r.FinishedAt)
		}
	}
	if r.Release != nil && !fleetReleaseRe().MatchString(*r.Release) {
		return fmt.Errorf("release %q is not a commit id", *r.Release)
	}
	if r.HAVersion != nil && !fleetHAVersionRe().MatchString(*r.HAVersion) {
		return fmt.Errorf("ha_version %q is not a version", *r.HAVersion)
	}
	return nil
}

// fleetBlocked is one source the Box's guard blocks now, read from its nft
// sets. IP is an IPv4 address or an IPv6 /64; MAC may be empty. Port is set
// for the strict tier only.
type fleetBlocked struct {
	IP    string `json:"ip"`
	MAC   string `json:"mac"`
	Tier  string `json:"tier"`
	Port  *int   `json:"port,omitempty"`
	Until string `json:"until"`
}

func (b fleetBlocked) check() error {
	if _, err := netip.ParseAddr(b.IP); err != nil {
		if _, err := netip.ParsePrefix(b.IP); err != nil {
			return fmt.Errorf("ip %q is not an address or a prefix", b.IP)
		}
	}
	if b.MAC != "" && !fleetMACRe().MatchString(b.MAC) {
		return fmt.Errorf("mac %q is not a MAC address", b.MAC)
	}
	switch {
	case b.Tier != "strict" && b.Tier != "general" && b.Tier != "scan":
		return fmt.Errorf("tier %q is not strict, general or scan", b.Tier)
	case b.Tier == "strict" && (b.Port == nil || *b.Port < 1 || *b.Port > 65535):
		return fmt.Errorf("a strict block of %s has no port", b.IP)
	case b.Tier != "strict" && b.Port != nil:
		return fmt.Errorf("a %s block of %s has a port", b.Tier, b.IP)
	}
	if _, err := time.Parse(time.RFC3339, b.Until); err != nil {
		return fmt.Errorf("until %q is not RFC 3339", b.Until)
	}
	return nil
}

// fleetOpsStatus is the whole line `fleet-ops status` prints. A Box from
// before the guard prints no blocked list.
type fleetOpsStatus struct {
	fleetRunState
	Blocked []fleetBlocked `json:"blocked"`
}

func (s fleetOpsStatus) check() error {
	if err := s.fleetRunState.check(); err != nil {
		return err
	}
	for _, b := range s.Blocked {
		if err := b.check(); err != nil {
			return fmt.Errorf("blocked: %w", err)
		}
	}
	return nil
}

// fleetEvent is one entry of the Box history (contract: the fleet's journal
// events). Fields are the FLEET_* fields lowercased without the prefix.
type fleetEvent struct {
	At       string            `json:"at"`
	Kind     string            `json:"kind"`
	Message  string            `json:"message"`
	ClockSet bool              `json:"clock_set"`
	Fields   map[string]string `json:"fields"`
}

func (ev fleetEvent) check() error {
	if _, err := time.Parse(time.RFC3339, ev.At); err != nil {
		return fmt.Errorf("at %q is not RFC 3339", ev.At)
	}
	if !fleetEventNameRe().MatchString(ev.Kind) {
		return fmt.Errorf("kind %q is not a plain name", ev.Kind)
	}
	if len(ev.Message) > fleetMaxEventText {
		return fmt.Errorf("a %s message is longer than %d bytes", ev.Kind, fleetMaxEventText)
	}
	if len(ev.Fields) > fleetMaxFields {
		return fmt.Errorf("a %s event has more than %d fields", ev.Kind, fleetMaxFields)
	}
	for k, v := range ev.Fields {
		if !fleetEventNameRe().MatchString(k) {
			return fmt.Errorf("field %q of a %s event is not a plain name", k, ev.Kind)
		}
		if len(v) > fleetMaxEventText {
			return fmt.Errorf("field %s of a %s event is longer than %d bytes", k, ev.Kind, fleetMaxEventText)
		}
	}
	return nil
}

// fleetHistory is what `fleet-ops history` prints: the events after
// the cursor, oldest first, and the cursor of the last one. Gap is true when
// journald no longer had the cursor, so events between were lost.
type fleetHistory struct {
	Cursor string       `json:"cursor"`
	Events []fleetEvent `json:"events"`
	Gap    bool         `json:"gap"`
}

func (h fleetHistory) check() error {
	if !fleetCursorRe().MatchString(h.Cursor) {
		return fmt.Errorf("cursor %q is not a journald cursor", h.Cursor)
	}
	if len(h.Events) > fleetMaxEvents {
		return fmt.Errorf("%d events, more than the %d a call returns", len(h.Events), fleetMaxEvents)
	}
	for _, ev := range h.Events {
		if err := ev.check(); err != nil {
			return err
		}
	}
	return nil
}

// fleetSiteStatus is one element of `fleet status --json`. Hostname, domain
// and host prefix are those of the live tunnel. Blocked is null when the Box
// was not asked. Events are those after the caller's cursor, and
// HistoryCursor is the cursor to pass next time: the Box's, or the caller's
// when the Box gave no history.
type fleetSiteStatus struct {
	Slug           string         `json:"slug"`
	Serial         string         `json:"serial"`
	Hostname       string         `json:"hostname"`
	Domain         string         `json:"domain"`
	HostPrefix     string         `json:"host_prefix"`
	FollowsDefault bool           `json:"follows_default"`
	StoreID        string         `json:"store_id"`
	Online         bool           `json:"online"`
	LastSeen       *string        `json:"last_seen"`
	Run            *fleetRunState `json:"run"`
	Blocked        []fleetBlocked `json:"blocked"`
	Events         []fleetEvent   `json:"events"`
	HistoryCursor  *string        `json:"history_cursor"`
	HistoryGap     bool           `json:"history_gap"`
	Error          *string        `json:"error"`
	// RenamingTo and RenamedFrom are the site list's rename fields
	// (fleet_rename.go) while they are set: they show a rename that stopped.
	// Step 11 drops renamed_from in the same run, so a finished rename shows
	// neither; the fleet manager moves a Site's history for a rename Request
	// it queued, or for a rename a poll sees with renamed_from.
	RenamingTo  string `json:"renaming_to,omitempty"`
	RenamedFrom string `json:"renamed_from,omitempty"`
	// note goes to stderr: why an answering Box gave no history.
	note string
}

// fleetStatusOpts are the flags of `fleet status`: --json, and the history
// cursor of each site the caller has one for.
type fleetStatusOpts struct {
	JSON    bool
	Cursors map[string]string
}

func parseFleetStatusArgs(args []string) (fleetStatusOpts, error) {
	o := fleetStatusOpts{Cursors: map[string]string{}}
	for i := 0; i < len(args); i++ {
		a := args[i]
		name, value, hasValue := flagToken(a)
		switch {
		case !strings.HasPrefix(a, "-"):
			return o, fmt.Errorf("unexpected argument %q; fleet status takes --json and --history-cursor <slug>=<cursor>", a)
		case name == "json":
			o.JSON = true
		case name == "history-cursor":
			if !hasValue {
				if i+1 >= len(args) || strings.HasPrefix(args[i+1], "-") {
					return o, fmt.Errorf("--history-cursor needs <slug>=<cursor>")
				}
				i++
				value = args[i]
			}
			slug, cursor, ok := strings.Cut(value, "=")
			if !ok {
				return o, fmt.Errorf("--history-cursor %q is not <slug>=<cursor>", value)
			}
			if err := validateFleetSlug(slug); err != nil {
				return o, err
			}
			if !fleetCursorRe().MatchString(cursor) {
				return o, fmt.Errorf("--history-cursor of %s is not a journald cursor (%s)", slug, fleetCursorRe())
			}
			if _, dup := o.Cursors[slug]; dup {
				return o, fmt.Errorf("--history-cursor names %s twice", slug)
			}
			o.Cursors[slug] = cursor
		default:
			return o, fmt.Errorf("unknown flag %q (see homelab fleet --help)", a)
		}
	}
	return o, nil
}

// fleetHistory asks a Box for its events after cursor ("" for the newest).
// The cursor goes on stdin, as the tunnel token does: it holds ";", which an
// Admin key's login shell would split on the command line.
func (e fleetEnv) fleetHistory(ctx context.Context, host, cursor string) (fleetHistory, error) {
	var h fleetHistory
	if err := e.fleetOpsCtx(ctx, host, "history", cursor+"\n", &h); err != nil {
		return fleetHistory{}, err
	}
	if err := h.check(); err != nil {
		return fleetHistory{}, fmt.Errorf("fleet-ops history: %w", err)
	}
	return h, nil
}

func fleetStatusRows(e fleetEnv, cursors map[string]string) ([]fleetSiteStatus, error) {
	// The site list is read while the credentials are read and Headscale
	// is asked; all of them are reads.
	var sites map[string]fleetSite
	var sitesErr error
	var wg sync.WaitGroup
	wg.Go(func() { sites, _, sitesErr = readFleetSites(e.kv) })
	creds, credsErr := readFleetCreds(e.kv)
	var nodes []headscaleNode
	var nodesErr error
	if credsErr == nil {
		nodes, nodesErr = e.headscaleNodes(creds)
	}
	wg.Wait()
	switch {
	case sitesErr != nil:
		return nil, sitesErr
	case credsErr != nil:
		return nil, credsErr
	case nodesErr != nil:
		return nil, fmt.Errorf("listing Headscale nodes: %w", nodesErr)
	}
	slugs := sortedKeys(sites)
	nodes = e.pruneStaleNodes(creds, nodes, sites)
	rows := fleetEach(slugs, func(slug string) fleetSiteStatus {
		site := sites[slug]
		live := site.live()
		st := fleetSiteStatus{Slug: slug, Serial: site.Serial, Hostname: live.hostname(slug),
			Domain: live.Domain, HostPrefix: live.HostPrefix, FollowsDefault: site.Own == nil,
			StoreID: site.storeID(slug), Events: []fleetEvent{}, RenamingTo: site.RenamingTo, RenamedFrom: site.RenamedFrom}
		if c, ok := cursors[slug]; ok {
			st.HistoryCursor = &c
		}
		n, ok := siteNode(nodes, slug, site.RenamingTo)
		if ok {
			st.Online = n.Online
			if t, ok := n.lastSeen(); ok {
				s := t.UTC().Format(time.RFC3339)
				st.LastSeen = &s
			}
		}
		fail := func(msg string) fleetSiteStatus {
			st.Error = &msg
			return st
		}
		switch {
		case !ok:
			return fail("no Headscale node: the box has not joined the VPN")
		case !n.Online:
			return fail("offline on the VPN")
		case n.ipv4() == "":
			return fail("the Headscale node has no IPv4 address")
		}
		// Status and history share one time limit per Box, and run at once:
		// each is its own SSH connection, most of whose time is the
		// handshake. A failed status fails the row whatever history said,
		// and stops the history call.
		ctx, cancel := context.WithTimeout(context.Background(), fleetStatusTimeout)
		var h fleetHistory
		var hErr error
		var hist sync.WaitGroup
		hist.Go(func() { h, hErr = e.fleetHistory(ctx, n.ipv4(), cursors[slug]) })
		defer func() { cancel(); hist.Wait() }()
		var status fleetOpsStatus
		if err := e.fleetOpsCtx(ctx, n.ipv4(), "status", "", &status); err != nil {
			return fail(err.Error())
		}
		if err := status.check(); err != nil {
			return fail("fleet-ops status: " + err.Error())
		}
		st.Run = &status.fleetRunState
		st.Blocked = status.Blocked
		if st.Blocked == nil {
			st.Blocked = []fleetBlocked{}
		}
		// A Box that gives no history keeps its row and the caller's cursor,
		// so the next poll asks again from the same place.
		hist.Wait()
		if hErr != nil {
			st.note = "no history: " + hErr.Error()
			return st
		}
		for _, ev := range h.Events {
			if ev.Fields == nil {
				ev.Fields = map[string]string{}
			}
			st.Events = append(st.Events, ev)
		}
		st.HistoryCursor = &h.Cursor
		st.HistoryGap = h.Gap
		return st
	})
	for _, r := range rows {
		if r.note != "" {
			e.logf("%s: %s", r.Slug, r.note)
		}
	}
	return rows, nil
}

func fleetStatus(e fleetEnv, o fleetStatusOpts) error {
	rows, err := fleetStatusRows(e, o.Cursors)
	if err != nil {
		return err
	}
	if o.JSON {
		if rows == nil {
			rows = []fleetSiteStatus{}
		}
		raw, err := json.MarshalIndent(rows, "", "  ")
		if err != nil {
			return err
		}
		fmt.Fprintln(e.stdout, string(raw))
		return nil
	}
	if len(rows) == 0 {
		fmt.Fprintln(e.stdout, "no sites")
		return nil
	}
	str := func(p *string) string {
		if p == nil {
			return "-"
		}
		return *p
	}
	tw := tabwriter.NewWriter(e.stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "SLUG\tHOSTNAME\tONLINE\tLAST SEEN\tRUN\tFINISHED\tRELEASE\tHA\tBLOCKED\tEVENTS\tERROR")
	for _, r := range rows {
		result, finished, release, ha, blocked := "-", "-", "-", "-", "-"
		if r.Run != nil {
			result, finished, ha = r.Run.Result, str(r.Run.FinishedAt), str(r.Run.HAVersion)
			if r.Run.Release != nil {
				release = (*r.Run.Release)[:12]
			}
		}
		if r.Blocked != nil {
			blocked = strconv.Itoa(len(r.Blocked))
		}
		fmt.Fprintf(tw, "%s\t%s\t%v\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%s\n", r.Slug, r.Hostname, r.Online, str(r.LastSeen),
			result, finished, release, ha, blocked, len(r.Events), str(r.Error))
	}
	return tw.Flush()
}
