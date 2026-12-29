package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"syscall"
	"time"

	corev1 "k8s.io/api/core/v1"
)

// Auto-release (spec 007, hold.auto, release.auto). After a hold,
// `hold --auto-release` saves the boot ID of every Sofia node and the
// hold's end time in a marker file on this machine. `homelab restart auto`,
// which a devvm timer runs every minute, starts release once each of those
// nodes has booted again and is Ready, or rsAutoGrace after the first one
// did. So a host restart needs no person or agent to run release. A release
// that ends without an error removes the marker, and so does the end time
// passing.

// rsOpportunisticTaint marks a node away from the R730, such as the
// Precision in London. It does not restart with the host, so auto-release
// does not wait for it.
const rsOpportunisticTaint = "node-role.viktorbarzin.me/opportunistic"

// rsAutoGrace is how long auto-release waits for the last nodes after the
// first one is back. A node that never returns then delays the release by
// this much, not until the hold ends; release's group 1 gate still waits
// for the core.
const rsAutoGrace = 15 * time.Minute

type rsAutoMarker struct {
	HeldAt time.Time `json:"held_at"`
	// Until is the hold's end time. Past it the marker is stale.
	Until time.Time `json:"until"`
	// RestartedAt is when `auto` first saw a node with a new boot ID.
	RestartedAt time.Time         `json:"restarted_at,omitempty"`
	BootIDs     map[string]string `json:"boot_ids"`
}

// rsLive says whether the marker still belongs to a running hold. A marker
// from v0.79.0 has no end time and counts as live until a release removes it.
func (m rsAutoMarker) rsLive(now time.Time) bool {
	return m.Until.IsZero() || now.Before(m.Until)
}

// rsNodeBoot is one node's kubelet boot ID and Ready condition.
type rsNodeBoot struct {
	Name   string
	BootID string
	Ready  bool
}

// rsAutoDue says whether to release now: every node in the marker has
// booted since the hold and is Ready, or rsAutoGrace has passed since the
// first one was back. The reason names the first node that is not back;
// it is empty when every node is.
func rsAutoDue(m rsAutoMarker, nodes []rsNodeBoot, now time.Time) (bool, string) {
	if len(m.BootIDs) == 0 {
		return false, "the marker names no node"
	}
	reason := rsAutoLate(m, nodes)
	if reason == "" {
		return true, ""
	}
	if !m.RestartedAt.IsZero() && now.Sub(m.RestartedAt) >= rsAutoGrace {
		return true, reason
	}
	return false, reason
}

// rsAutoRebooted says whether any node in the marker has a new boot ID. A
// node listed with no boot ID yet does not count.
func rsAutoRebooted(m rsAutoMarker, nodes []rsNodeBoot) bool {
	for _, n := range nodes {
		if old, ok := m.BootIDs[n.Name]; ok && n.BootID != "" && n.BootID != old {
			return true
		}
	}
	return false
}

// rsAutoAllRebooted says whether every node in the marker is listed with a
// new boot ID.
func rsAutoAllRebooted(m rsAutoMarker, nodes []rsNodeBoot) bool {
	now := make(map[string]string, len(nodes))
	for _, n := range nodes {
		now[n.Name] = n.BootID
	}
	for name, old := range m.BootIDs {
		if id, ok := now[name]; !ok || id == "" || id == old {
			return false
		}
	}
	return len(m.BootIDs) > 0
}

// rsAutoLate names the first node in the marker that is not back, or "".
func rsAutoLate(m rsAutoMarker, nodes []rsNodeBoot) string {
	now := make(map[string]rsNodeBoot, len(nodes))
	for _, n := range nodes {
		now[n.Name] = n
	}
	names := make([]string, 0, len(m.BootIDs))
	for name := range m.BootIDs {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		n, ok := now[name]
		switch {
		case !ok:
			return name + " is not in the cluster"
		case n.BootID == "" || n.BootID == m.BootIDs[name]:
			return name + " has not booted since the hold"
		case !n.Ready:
			return name + " is not Ready"
		}
	}
	return ""
}

// rsParseNodeBoots reads `kubectl get nodes -o json`, leaving out nodes
// with the opportunistic taint.
func rsParseNodeBoots(raw []byte) ([]rsNodeBoot, error) {
	var list corev1.NodeList
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil, fmt.Errorf("read nodes: %w", err)
	}
	var out []rsNodeBoot
	for _, n := range list.Items {
		away := false
		for _, t := range n.Spec.Taints {
			if t.Key == rsOpportunisticTaint {
				away = true
			}
		}
		if away {
			continue
		}
		ready := false
		for _, c := range n.Status.Conditions {
			if c.Type == corev1.NodeReady && c.Status == corev1.ConditionTrue {
				ready = true
			}
		}
		out = append(out, rsNodeBoot{Name: n.Name, BootID: n.Status.NodeInfo.BootID, Ready: ready})
	}
	return out, nil
}

func rsReadNodeBoots(ctx context.Context) ([]rsNodeBoot, error) {
	raw, err := newRsKubectl().List(ctx, "", "nodes", "")
	if err != nil {
		return nil, err
	}
	return rsParseNodeBoots(raw)
}

// rsAutoMarkerPath is the marker on this machine. HOMELAB_RESTART_MARKER
// overrides it.
func rsAutoMarkerPath() (string, error) {
	if p := os.Getenv("HOMELAB_RESTART_MARKER"); p != "" {
		return p, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".local", "state", "homelab", "restart-auto-release.json"), nil
}

func rsReadAutoMarker(path string) (rsAutoMarker, bool, error) {
	var m rsAutoMarker
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return m, false, nil
	}
	if err != nil {
		return m, false, err
	}
	if err := json.Unmarshal(raw, &m); err != nil {
		return m, false, fmt.Errorf("read %s: %w", path, err)
	}
	return m, true, nil
}

func rsWriteAutoMarker(path string, m rsAutoMarker) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(raw, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// errRsBusy is another hold or release of this user that is running.
var errRsBusy = errors.New("another homelab restart hold or release is running")

// rsLock takes the lock that keeps a hand-run release and the timer's
// release from clearing batches at the same time. presence cannot do it:
// its claims live in beads-server, which the hold stops.
func rsLock() (func(), error) {
	path, err := rsAutoMarkerPath()
	if err != nil {
		return nil, err
	}
	path = filepath.Join(filepath.Dir(path), "restart.lock")
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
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

func rsRemoveAutoMarker(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// rsNextMarker is the marker a hold --auto-release leaves. A hold run
// again while the marker is live and its restart is still under way only
// moves the end time: once some nodes have new boot IDs, saving those
// would stop `auto` from seeing the restart. A marker with no end time
// (v0.79.0), one whose nodes have all booted again, or one past its 15 min
// cutoff belongs to a restart that is over, and keeping it would release
// the new hold at once. A hold that only moved the end time while the
// operator was not Ready (extended, hold.operator-down) keeps the marker
// too: release waits for the operator, so that restart is not released.
func rsNextMarker(old rsAutoMarker, ok bool, nodes []rsNodeBoot, now, until time.Time, extended bool) rsAutoMarker {
	underWay := !old.Until.IsZero() && old.rsLive(now) && !rsAutoAllRebooted(old, nodes) &&
		(old.RestartedAt.IsZero() || now.Sub(old.RestartedAt) < rsAutoGrace)
	if ok && (extended || underWay) {
		old.Until = until.UTC()
		return old
	}
	m := rsAutoMarker{HeldAt: now.UTC(), Until: until.UTC(), BootIDs: map[string]string{}}
	for _, n := range nodes {
		m.BootIDs[n.Name] = n.BootID
	}
	return m
}

// rsArmAutoRelease saves the marker after a hold (hold.auto). extended is
// a hold that only moved the end time (hold.operator-down).
func rsArmAutoRelease(ctx context.Context, out io.Writer, now, until time.Time, extended bool) error {
	path, err := rsAutoMarkerPath()
	if err != nil {
		return err
	}
	old, ok, err := rsReadAutoMarker(path)
	if err != nil {
		return err
	}
	nodes, err := rsReadNodeBoots(ctx)
	if err != nil {
		return err
	}
	m := rsNextMarker(old, ok, nodes, now, until, extended)
	if len(m.BootIDs) == 0 {
		return errors.New("auto-release: the cluster lists no node")
	}
	if err := rsWriteAutoMarker(path, m); err != nil {
		return err
	}
	fmt.Fprintf(out, "Auto-release armed for %d nodes until %s (%s): `homelab restart auto` releases once each has booted again.\n",
		len(m.BootIDs), m.Until.Format(time.RFC3339), path)
	return nil
}

// rsDisarmQuietly removes the marker.
func rsDisarmQuietly() error {
	path, err := rsAutoMarkerPath()
	if err != nil {
		return err
	}
	return rsRemoveAutoMarker(path)
}

// rsDisarmAutoRelease removes the marker, and says so when there was one.
func rsDisarmAutoRelease(out io.Writer) error {
	path, err := rsAutoMarkerPath()
	if err != nil {
		return err
	}
	if _, ok, _ := rsReadAutoMarker(path); ok {
		fmt.Fprintf(out, "Auto-release is off: this hold has no --auto-release, so %s is removed.\n", path)
	}
	return rsRemoveAutoMarker(path)
}

func restartAutoMain(args []string) error {
	a, err := rsParseArgs("auto", args)
	if err != nil || a.Help {
		if a.Help {
			fmt.Print(rsUsage["auto"])
		}
		return err
	}
	path, err := rsAutoMarkerPath()
	if err != nil {
		return err
	}
	if _, ok, err := rsReadAutoMarker(path); err != nil || !ok {
		return err
	}
	// The lock before the marker read, so a hold cannot write a new marker
	// that this run then overwrites with the old one.
	unlock, err := rsLock()
	if errors.Is(err, errRsBusy) {
		fmt.Println("auto-release waits: " + errRsBusy.Error())
		return nil
	}
	if err != nil {
		return err
	}
	defer unlock()
	m, ok, err := rsReadAutoMarker(path)
	if err != nil || !ok {
		return err
	}
	now := time.Now()
	if !m.rsLive(now) {
		fmt.Printf("auto-release: the hold ended at %s, so the marker is removed\n", m.Until.Format(time.RFC3339))
		return rsRemoveAutoMarker(path)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	nodes, err := rsReadNodeBoots(ctx)
	cancel()
	if err != nil {
		fmt.Printf("auto-release waits: the API server does not answer (%v)\n", err)
		return nil
	}
	if m.RestartedAt.IsZero() && rsAutoRebooted(m, nodes) {
		m.RestartedAt = now.UTC()
		if err := rsWriteAutoMarker(path, m); err != nil {
			return err
		}
	}
	due, reason := rsAutoDue(m, nodes, now)
	if !due {
		fmt.Printf("auto-release waits: %s (held at %s)\n", reason, m.HeldAt.Format(time.RFC3339))
		return nil
	}
	if reason != "" {
		fmt.Printf("Releasing without the last nodes, %s after the first new boot ID: %s.\n", rsAutoGrace, reason)
	} else {
		fmt.Printf("Every node has booted since the hold at %s. Releasing.\n", m.HeldAt.Format(time.RFC3339))
	}
	if err := rsRunWrite("release", false, rsRealEnv(os.Stdout), func(ctx context.Context, env rsEnv) error {
		return errors.Join(rsRelease(ctx, env, rsReleaseOpts{}), rsLiftQuiet(env))
	}); err != nil {
		return err
	}
	return rsRemoveAutoMarker(path)
}
