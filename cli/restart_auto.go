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
	"time"

	corev1 "k8s.io/api/core/v1"
)

// Auto-release (spec 007, release.auto). `hold --auto-release` saves the
// boot ID of every Sofia node in a marker file on this machine before it
// holds. `homelab restart auto`, which a devvm timer runs every minute,
// starts release once each of those nodes has booted again and is Ready.
// So a host restart needs no person or agent to run release. A release
// that ends without an error removes the marker.

// rsOpportunisticTaint marks a node away from the R730, such as the
// Precision in London. It does not restart with the host, so auto-release
// does not wait for it.
const rsOpportunisticTaint = "node-role.viktorbarzin.me/opportunistic"

type rsAutoMarker struct {
	HeldAt  time.Time         `json:"held_at"`
	BootIDs map[string]string `json:"boot_ids"`
}

// rsNodeBoot is one node's kubelet boot ID and Ready condition.
type rsNodeBoot struct {
	Name   string
	BootID string
	Ready  bool
}

// rsAutoDue says whether every node in the marker has booted since the
// hold and is Ready. When it is not, the reason names the first node that
// is not.
func rsAutoDue(m rsAutoMarker, nodes []rsNodeBoot) (bool, string) {
	if len(m.BootIDs) == 0 {
		return false, "the marker names no node"
	}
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
			return false, name + " is not in the cluster"
		case n.BootID == m.BootIDs[name]:
			return false, name + " has not booted since the hold"
		case !n.Ready:
			return false, name + " is not Ready"
		}
	}
	return true, ""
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
	return os.WriteFile(path, append(raw, '\n'), 0o600)
}

func rsRemoveAutoMarker(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// rsArmAutoRelease saves the marker before a hold (hold.auto).
func rsArmAutoRelease(ctx context.Context, out io.Writer, now time.Time) error {
	path, err := rsAutoMarkerPath()
	if err != nil {
		return err
	}
	nodes, err := rsReadNodeBoots(ctx)
	if err != nil {
		return err
	}
	m := rsAutoMarker{HeldAt: now.UTC(), BootIDs: map[string]string{}}
	for _, n := range nodes {
		m.BootIDs[n.Name] = n.BootID
	}
	if len(m.BootIDs) == 0 {
		return errors.New("auto-release: the cluster lists no node")
	}
	if err := rsWriteAutoMarker(path, m); err != nil {
		return err
	}
	fmt.Fprintf(out, "Auto-release armed for %d nodes (%s): `homelab restart auto` releases once each has booted again.\n", len(m.BootIDs), path)
	return nil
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
	m, ok, err := rsReadAutoMarker(path)
	if err != nil || !ok {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	nodes, err := rsReadNodeBoots(ctx)
	cancel()
	if err != nil {
		fmt.Printf("auto-release waits: the API server does not answer (%v)\n", err)
		return nil
	}
	if due, reason := rsAutoDue(m, nodes); !due {
		fmt.Printf("auto-release waits: %s (held at %s)\n", reason, m.HeldAt.Format(time.RFC3339))
		return nil
	}
	fmt.Printf("Every node has booted since the hold at %s. Releasing.\n", m.HeldAt.Format(time.RFC3339))
	if err := rsWriteMain("release", false, rsRealEnv(os.Stdout), func(ctx context.Context, env rsEnv) error {
		return rsRelease(ctx, env, rsReleaseOpts{})
	}); err != nil {
		return err
	}
	return rsRemoveAutoMarker(path)
}
