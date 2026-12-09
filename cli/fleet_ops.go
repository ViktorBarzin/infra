package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"text/tabwriter"
	"time"
)

// The verbs that talk to the boxes over SSH: run and status. A box admits
// the fleet-ops key only for `sudo -n /usr/local/sbin/fleet-ops
// run|status|tunnel` (ha-fleet/fleet, the fleet-ops-ssh wrapper).

const (
	fleetSSHUser       = "fleet"
	fleetOpsPath       = "/usr/local/sbin/fleet-ops"
	fleetStatusTimeout = 20 * time.Second
	fleetRunTimeout    = 30 * time.Second
	// fleet-ops tunnel waits up to 120 s for each of two connectors.
	fleetTunnelTimeout = 6 * time.Minute
	fleetParallel      = 8
)

var (
	fleetReleaseRe   = regexp.MustCompile(`^[0-9a-f]{40}$`)
	fleetHAVersionRe = regexp.MustCompile(`^[0-9A-Za-z][0-9A-Za-z.+_-]{0,39}$`)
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
	raw, err := e.ssh(ctx, host, verb, stdin)
	if err != nil {
		return err
	}
	if err := json.Unmarshal([]byte(fleetLastLine(raw, 4096)), out); err != nil {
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
		n, ok := siteNode(nodes, s)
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
	if r.Release != nil && !fleetReleaseRe.MatchString(*r.Release) {
		return fmt.Errorf("release %q is not a commit id", *r.Release)
	}
	if r.HAVersion != nil && !fleetHAVersionRe.MatchString(*r.HAVersion) {
		return fmt.Errorf("ha_version %q is not a version", *r.HAVersion)
	}
	return nil
}

// fleetSiteStatus is one element of `fleet status --json`.
type fleetSiteStatus struct {
	Slug       string         `json:"slug"`
	Serial     string         `json:"serial"`
	Hostname   string         `json:"hostname"`
	Connection string         `json:"connection"`
	Online     bool           `json:"online"`
	LastSeen   *string        `json:"last_seen"`
	Run        *fleetRunState `json:"run"`
	Error      *string        `json:"error"`
}

// fleetSiteHost is the live public name of a site and the domain of its
// connection. Before the first connection save it falls back to the
// hostname the stack wrote.
func (e fleetEnv) fleetSiteHost(slots fleetSlots, slug string, site fleetSite) (host, domain string) {
	if s := slots[site.live().Slot]; s.exists && s.Domain != "" {
		return s.hostname(slug), s.Domain
	}
	d, _, err := e.kv.Get(fleetVaultPrefix + slug)
	if err != nil {
		return "", ""
	}
	return d["hostname"], ""
}

func fleetStatusRows(e fleetEnv) ([]fleetSiteStatus, error) {
	sites, _, err := readFleetSites(e.kv)
	if err != nil {
		return nil, err
	}
	slots, err := readFleetSlots(e.kv)
	if err != nil {
		return nil, err
	}
	creds, err := readFleetCreds(e.kv)
	if err != nil {
		return nil, err
	}
	nodes, err := e.headscaleNodes(creds)
	if err != nil {
		return nil, fmt.Errorf("listing Headscale nodes: %w", err)
	}
	slugs := sortedKeys(sites)
	rows := fleetEach(slugs, func(slug string) fleetSiteStatus {
		site := sites[slug]
		st := fleetSiteStatus{Slug: slug, Serial: site.Serial}
		st.Hostname, st.Connection = e.fleetSiteHost(slots, slug, site)
		n, ok := siteNode(nodes, slug)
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
		var run fleetRunState
		if err := e.fleetOps(n.ipv4(), "status", "", fleetStatusTimeout, &run); err != nil {
			return fail(err.Error())
		}
		if err := run.check(); err != nil {
			return fail("fleet-ops status: " + err.Error())
		}
		st.Run = &run
		return st
	})
	return rows, nil
}

func fleetStatus(e fleetEnv, asJSON bool) error {
	rows, err := fleetStatusRows(e)
	if err != nil {
		return err
	}
	if asJSON {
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
	fmt.Fprintln(tw, "SLUG\tHOSTNAME\tONLINE\tLAST SEEN\tRUN\tFINISHED\tRELEASE\tHA\tERROR")
	for _, r := range rows {
		result, finished, release, ha := "-", "-", "-", "-"
		if r.Run != nil {
			result, finished, ha = r.Run.Result, str(r.Run.FinishedAt), str(r.Run.HAVersion)
			if r.Run.Release != nil {
				release = (*r.Run.Release)[:12]
			}
		}
		fmt.Fprintf(tw, "%s\t%s\t%v\t%s\t%s\t%s\t%s\t%s\t%s\n", r.Slug, r.Hostname, r.Online, str(r.LastSeen),
			result, finished, release, ha, str(r.Error))
	}
	return tw.Flush()
}
