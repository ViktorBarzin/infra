package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

// `homelab maintenance start|end|abort|purge` (spec 005, ADR-0053). Each
// verb claims the presence label below for its run, builds a window env
// from the real adapters and calls its pure run function. These verbs make
// transient cluster objects with kubectl: the ADR-0053 exception to the
// Terraform-only rule.

// mtPresenceLabel is the presence claim of a window verb. presence accepts
// only its fixed kinds (presence.go validPresenceKinds), so the label uses
// kind "infra".
const mtPresenceLabel = "infra:maintenance-window"

const mtWindowUsage = `usage: homelab maintenance %s

%s

It reads maintenance-apps.yaml from the infra checkout (end, abort: the list
saved when the window opened). How it works: docs/architecture/maintenance-window.md.
`

var mtWindowHelp = map[string]string{
	"start": `Opens a Maintenance window: sets the marker in Vault and Workers KV, wakes
the Precision through its HA London plug, pauses the Tether, builds the
Island, moves each Moved app to its Twin, joins the tunnels, stops the
Sofia connectors and checks the local and public paths. It ends with
"R730 safe to shut down". Run it again after a failure: it skips what is
done. A window that is already open is resumed.`,
	"end": `Closes the window once the R730 is back: Sofia connectors first, then each
app's data restored, checked and swapped in, then the marker cleared, the
Tether resumed, the Precision shut down and its plug switched off. A failed
restore or check keeps that app on its Twin and stops; run end again. If it
stops after the marker is cleared, end (or abort) finishes the rest.`,
	"abort": `Undoes a started window. An app that has not reached its database copy is
put back as it was; an app past it runs end's steps. Then the window closes
as in end. With no window open it says so and exits 0.`,
	"purge": `Drops every <db>_prewindow_* database on Sofia, then
deletes the Island data on the Precision (/var/lib/state/island). If the
Precision is off, its Island data stays and the next start wipes it.
Refuses while a window is open.`,
}

// mtWindowArgs accepts only -h/--help.
func mtWindowArgs(verb string, args []string) (bool, error) {
	for _, a := range args {
		name, _, _ := flagToken(a)
		switch {
		case strings.HasPrefix(a, "-") && (name == "h" || name == "help"):
			return true, nil
		default:
			return false, fmt.Errorf("maintenance %s: unknown argument %q (it takes no flags)", verb, a)
		}
	}
	return false, nil
}

type mtVerb func(ctx context.Context, env mtWindowEnv) error

// mtWindowMain is the shared Main of the window verbs.
func mtWindowMain(verb string, args []string, run mtVerb) error {
	help, err := mtWindowArgs(verb, args)
	if err != nil {
		return err
	}
	if help {
		fmt.Printf(mtWindowUsage, verb, mtWindowHelp[verb])
		return nil
	}
	cwd, err := os.Getwd()
	if err != nil {
		return err
	}
	home, _ := os.UserHomeDir()
	list, raw, err := mtReadList(cwd, home)
	if err != nil {
		return err
	}
	mtPrepareVault()
	env := mtRealWindowEnv(list, raw, os.Stdout)

	if err := presenceClaim(mtPresenceLabel, "homelab maintenance "+verb); err != nil {
		return fmt.Errorf("presence claim failed: %w", err)
	}
	defer func() { _ = presenceRelease(mtPresenceLabel) }()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, env); err != nil {
		return fmt.Errorf("maintenance %s: %w", verb, err)
	}
	return nil
}

// mtPrepareVault sets VAULT_ADDR only. The vault children then use the
// caller's own ~/.vault-token, as check does. ensureVaultToken would swap
// in the claude-auth-sync scoped token, which cannot read secret/maintenance
// or secret/platform.
func mtPrepareVault() { ensureVaultAddr() }

// mtRealWindowEnv wires the adapters cli-twin owns.
func mtRealWindowEnv(list mtList, raw []byte, out io.Writer) mtWindowEnv {
	kube := newMtKubectl()
	marker := newMtMarker(list.Marker)
	ha := newMtHA(list.Precision)
	resolve := newMtResolver(list.Precision.Resolvers)
	return mtWindowEnv{
		List:     list,
		ListYAML: raw,
		Kube:     kube,
		Marker:   marker,
		HA:       ha,
		Node:     mtSSHNode{Target: list.Precision.SSH},
		Public:   newMtPublicGet(list.Precision.Resolvers),
		Now:      time.Now,
		Sleep:    time.Sleep,
		Out:      out,
		Closing:  mtVaultClosing{kv: vaultCLIKV{run: realRunner, runStdin: realRunnerStdin}, path: list.Marker.VaultPath},
		Plan: func(ctx context.Context) (mtCheckReport, error) {
			return mtCheck(ctx, mtCheckEnv{list: list, kube: kube, marker: marker, ha: ha, resolve: resolve, sizes: newMtDBSizes()})
		},
		Twins: func(ctx context.Context, l mtList, apps []mtApp) (map[string]mtTwin, []mtBlocker, error) {
			snap, err := mtReadSnapshot(ctx, kube, l.Precision.Node)
			if err != nil {
				return nil, nil, fmt.Errorf("read the cluster: %w", err)
			}
			return mtBuildTwins(ctx, snap, l, apps), nil, nil
		},
		Buckets: func(ctx context.Context, id string) ([]string, error) { return mtGarageBuckets(ctx, kube, id) },
	}
}

// mtBuildTwins builds the Twins of a saved moved set from one snapshot. It
// never reassigns hostPorts: they come with the apps.
func mtBuildTwins(ctx context.Context, snap mtSnapshot, l mtList, apps []mtApp) map[string]mtTwin {
	set := mtMovedSet{Moved: apps}
	out := map[string]mtTwin{}
	for _, a := range apps {
		tw, _ := mtBuildTwin(ctx, mtSourceFor(snap, l, set, a), l.Precision)
		out[a.key()] = tw
	}
	return out
}

// mtStartBlockers drops check's "not Ready" blocker for the Precision:
// the Precision is off before a window, and waking it is start's own step.
// A node missing from the cluster still blocks (spec edge case).
func mtStartBlockers(all []mtBlocker, node string) []mtBlocker {
	var out []mtBlocker
	for _, b := range all {
		if b.App == mtWindowScope && b.Reason == fmt.Sprintf("node %s is not Ready", node) {
			continue
		}
		out = append(out, b)
	}
	return out
}

func maintenanceStartMain(args []string) error { return mtWindowMain("start", args, mtStart) }
func maintenanceEndMain(args []string) error   { return mtWindowMain("end", args, mtEnd) }
func maintenanceAbortMain(args []string) error { return mtWindowMain("abort", args, mtAbort) }
func maintenancePurgeMain(args []string) error { return mtWindowMain("purge", args, mtPurge) }
