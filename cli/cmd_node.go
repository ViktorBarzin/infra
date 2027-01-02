package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	schedulingv1 "k8s.io/api/scheduling/v1"
)

const (
	// ndClaimTTL keeps the node's claim while it is cordoned. A Claude
	// session's presence heartbeat shortens it to 15 min once the session
	// goes on, so a node someone forgot stays visible about that long.
	ndClaimTTL          = 4 * time.Hour
	ndSettleTimeout     = 10 * time.Minute
	ndSwitchoverTimeout = 10 * time.Minute
	ndVaultTimeout      = 2 * time.Minute
	ndDrainTimeout      = 20 * time.Minute
	ndBootTimeout       = 20 * time.Minute
	ndPendingTimeout    = 10 * time.Minute
	ndPoll              = 5 * time.Second
)

func nodeCommands() []Command {
	return []Command{
		{Path: []string{"node", "drain"}, Tier: TierWrite,
			Summary: "drain <node> safely: claims node:<name>, refuses if a critical or user-facing pod would go Pending, switches CNPG/Vault primaries off first [--dry-run] [--force] [--accept-pending]", Run: nodeDrainCmd},
		{Path: []string{"node", "test-reboot"}, Tier: TierWrite,
			Summary: "drain <node>, reboot its VM, wait Ready, uncordon, release the claim", Run: nodeTestRebootCmd},
		{Path: []string{"node", "uncordon"}, Tier: TierWrite,
			Summary: "uncordon <node>, wait for the Pending pods to schedule, release node:<name>", Run: nodeUncordonCmd},
	}
}

type ndArgs struct {
	Node   string
	DryRun bool
	Force  bool
	// AcceptPending lets critical and user-facing pods with nowhere else
	// to go wait Pending: a planned outage of the node they need.
	AcceptPending bool
}

func ndParseArgs(verb string, args []string) (ndArgs, error) {
	var a ndArgs
	for _, s := range args {
		switch {
		case s == "--dry-run":
			a.DryRun = true
		case s == "--force":
			a.Force = true
		case s == "--accept-pending":
			a.AcceptPending = true
		case strings.HasPrefix(s, "-"):
			return a, fmt.Errorf("unknown flag %s\nusage: homelab node %s <node> [--dry-run] [--force] [--accept-pending]", s, verb)
		case a.Node == "":
			a.Node = s
		default:
			return a, fmt.Errorf("one node at a time\nusage: homelab node %s <node>", verb)
		}
	}
	if a.Node == "" {
		return a, fmt.Errorf("usage: homelab node %s <node> [--dry-run] [--force] [--accept-pending]", verb)
	}
	return a, nil
}

func ndLabel(node string) string { return "node:" + node }

// ---- kubectl reads ----------------------------------------------------------

func ndKubectl(ctx context.Context, args ...string) ([]byte, error) {
	var out strings.Builder
	err := mtRunKubectl(ctx, args, nil, &out)
	return []byte(out.String()), err
}

func ndGetJSON(ctx context.Context, v any, args ...string) error {
	raw, err := ndKubectl(ctx, append(args, "-o", "json")...)
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, v)
}

// ndListJSON lists resource in ns, or everywhere when ns is "", into v.
func ndListJSON(ctx context.Context, v any, ns, resource string) error {
	raw, err := kubeList(ctx, ns, resource, "", "")
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, v)
}

func ndReadInput(ctx context.Context) (ndInput, error) {
	var in ndInput
	var nodes corev1.NodeList
	var pods corev1.PodList
	var pvs corev1.PersistentVolumeList
	var pdbs policyv1.PodDisruptionBudgetList
	var nss corev1.NamespaceList
	var pcs schedulingv1.PriorityClassList
	// A raw list's items carry no kind, so each pod-template kind is listed
	// on its own and tagged with it.
	templateKinds := []struct{ resource, kind string }{
		{"replicasets", "ReplicaSet"}, {"statefulsets", "StatefulSet"}, {"jobs", "Job"},
	}
	templates := make([][]byte, len(templateKinds))
	reads := []func(context.Context) error{
		func(ctx context.Context) error { return ndListJSON(ctx, &nss, "", "namespaces") },
		func(ctx context.Context) error { return ndListJSON(ctx, &nodes, "", "nodes") },
		func(ctx context.Context) error { return ndListJSON(ctx, &pods, "", "pods") },
		func(ctx context.Context) error { return ndListJSON(ctx, &pvs, "", "persistentvolumes") },
		func(ctx context.Context) error { return ndListJSON(ctx, &pdbs, "", "poddisruptionbudgets") },
		func(ctx context.Context) error { return ndListJSON(ctx, &pcs, "", "priorityclasses") },
	}
	for i, t := range templateKinds {
		reads = append(reads, func(ctx context.Context) (err error) {
			templates[i], err = kubeList(ctx, "", t.resource, "", "")
			return err
		})
	}
	if err := kubeParallel(ctx, reads...); err != nil {
		return in, err
	}
	in.Nodes, in.Pods, in.PDBs = nodes.Items, pods.Items, pdbs.Items
	in.Pinned = ndPinnedVolumes(pvs.Items)
	in.Groups = ndNamespaceGroups(nss.Items)
	in.Hubs = ndNamespaceHubs(nss.Items)
	in.Classes = ndClasses(pcs.Items)
	in.TemplateClass = map[string]string{}
	for i, t := range templateKinds {
		if err := ndParseTemplates(t.kind, templates[i], in.TemplateClass); err != nil {
			return in, err
		}
	}
	return in, nil
}

func ndFindNode(nodes []corev1.Node, name string) (corev1.Node, bool) {
	for _, n := range nodes {
		if n.Name == name {
			return n, true
		}
	}
	return corev1.Node{}, false
}

func ndReadCNPG(ctx context.Context) ([]ndCNPGCluster, error) {
	raw, err := kubeList(ctx, "", "clusters.postgresql.cnpg.io", "", "")
	if err != nil {
		return nil, err
	}
	return ndParseCNPG(raw)
}

// ---- presence ---------------------------------------------------------------

// ndClaim claims node:<name>. presence always exits 0; a claim another
// session also holds is printed as "ALSO CLAIMED BY", and the rule is to
// back off: release ours and refuse.
func ndClaim(node, purpose string) error {
	out, err := exec.Command(presenceScript(), "claim", ndLabel(node), "--ttl",
		strconv.Itoa(int(ndClaimTTL.Seconds())), "--purpose", purpose).CombinedOutput()
	text := strings.TrimSpace(string(out))
	if err != nil {
		return fmt.Errorf("presence claim %s: %w: %s", ndLabel(node), err, text)
	}
	if strings.Contains(text, "ALSO CLAIMED BY") {
		_ = presenceRelease(ndLabel(node))
		return fmt.Errorf("refusing: another session holds %s; ask its owner first:\n%s", ndLabel(node), text)
	}
	fmt.Fprintln(os.Stderr, text)
	return nil
}

// ---- drain ------------------------------------------------------------------

func nodeDrainCmd(args []string) error {
	a, err := ndParseArgs("drain", args)
	if err != nil {
		return err
	}
	return ndDrain(context.Background(), a, "homelab node drain "+a.Node)
}

// ndDrain checks, claims, switches primaries over, cordons and drains.
// After the cordon a failure leaves the node cordoned and claimed, and says
// how to return it.
func ndDrain(ctx context.Context, a ndArgs, purpose string) error {
	in, err := ndReadInput(ctx)
	if err != nil {
		return err
	}
	if _, ok := ndFindNode(in.Nodes, a.Node); !ok {
		return fmt.Errorf("no node %q", a.Node)
	}
	if !a.DryRun {
		if err := ndClaim(a.Node, purpose); err != nil {
			return err
		}
	}
	releaseOnRefusal := func(err error) error {
		if !a.DryRun {
			_ = presenceRelease(ndLabel(a.Node))
		}
		return err
	}

	plan := ndPlanDrain(a.Node, in)
	if msg := plan.refusal(a.Force, a.AcceptPending); msg != "" {
		return releaseOnRefusal(fmt.Errorf("refusing to drain %s:\n%s", a.Node, strings.TrimRight(msg, "\n")))
	}
	fmt.Println(plan.summary())

	// Every CNPG cluster settles first: a replica still starting leaves
	// CNPG no switchover candidate (k8s-version-upgrade, 2026-12-20).
	clusters, err := ndWaitCNPG(ctx, a.Node, in.Pods, a.DryRun)
	if err != nil {
		return releaseOnRefusal(err)
	}
	// Re-read the pods: the wait may have brought a replica to Ready.
	var pods corev1.PodList
	if err := ndListJSON(ctx, &pods, "", "pods"); err != nil {
		return releaseOnRefusal(err)
	}
	in.Pods = pods.Items
	moves, refuse := ndPlanSwitchovers(a.Node, clusters, in.Pods)
	active, vaultOnNode, standby := ndVaultActive(a.Node, in.Pods)
	if vaultOnNode && !standby {
		refuse = append(refuse, fmt.Sprintf("Vault active pod %s is on %s and no ready, unsealed standby runs elsewhere", active, a.Node))
	}
	if len(refuse) > 0 {
		return releaseOnRefusal(fmt.Errorf("refusing to drain %s:\n  %s", a.Node, strings.Join(refuse, "\n  ")))
	}
	for _, m := range moves {
		fmt.Printf("CNPG %s: primary %s is on %s; switching over to %s\n", m.Cluster, m.From, a.Node, m.To)
	}
	if vaultOnNode {
		fmt.Printf("Vault: active pod %s is on %s; stepping down\n", active, a.Node)
	}
	if a.DryRun {
		fmt.Printf("dry run: %s can be drained; nothing changed\n", a.Node)
		return nil
	}

	for _, m := range moves {
		if err := ndSwitchoverCNPG(ctx, m); err != nil {
			return releaseOnRefusal(err)
		}
	}
	if vaultOnNode {
		if err := ndVaultStepDown(ctx, a.Node); err != nil {
			return releaseOnRefusal(err)
		}
	}

	if err := runStreaming("kubectl", "cordon", a.Node); err != nil {
		return releaseOnRefusal(err)
	}
	drainArgs := []string{"drain", a.Node, "--ignore-daemonsets", "--delete-emptydir-data",
		"--timeout=" + ndDrainTimeout.String()}
	if a.Force {
		drainArgs = append(drainArgs, "--force")
	}
	if err := runStreaming("kubectl", drainArgs...); err != nil {
		return fmt.Errorf("drain of %s failed: %w\n%s stays cordoned and claimed; `homelab node uncordon %s` returns it", a.Node, err, a.Node, a.Node)
	}
	if err := ndListJSON(ctx, &pods, "", "pods"); err == nil {
		if p := ndUnschedulable(pods.Items); len(p) > 0 {
			fmt.Printf("warning: unschedulable pods now: %s\n", strings.Join(p, ", "))
		}
	}
	fmt.Printf("%s is drained and cordoned, claimed as %s. Return it with: homelab node uncordon %s\n", a.Node, ndLabel(a.Node), a.Node)
	return nil
}

// ndWaitCNPG waits until every CNPG cluster with its primary on node is
// settled, and returns the clusters. A dry run does not wait.
func ndWaitCNPG(ctx context.Context, node string, pods []corev1.Pod, dryRun bool) ([]ndCNPGCluster, error) {
	deadline := time.Now().Add(ndSettleTimeout)
	for {
		clusters, err := ndReadCNPG(ctx)
		if err != nil {
			return nil, err
		}
		_, refuse := ndPlanSwitchovers(node, clusters, pods)
		waiting := false
		for _, r := range refuse {
			if strings.Contains(r, "not settled") {
				waiting = true
				if dryRun || time.Now().After(deadline) {
					return clusters, nil // ndPlanSwitchovers names it
				}
				fmt.Fprintln(os.Stderr, "homelab: waiting: "+r)
			}
		}
		if !waiting {
			return clusters, nil
		}
		time.Sleep(15 * time.Second)
	}
}

func ndSwitchoverCNPG(ctx context.Context, m ndSwitchover) error {
	ns, name, _ := strings.Cut(m.Cluster, "/")
	patch := ndPromotePatch(m.To, time.Now().UTC().Format(time.RFC3339))
	if _, err := ndKubectl(ctx, "-n", ns, "patch", "clusters.postgresql.cnpg.io", name,
		"--subresource=status", "--type=merge", "-p", string(patch)); err != nil {
		return fmt.Errorf("CNPG %s: requesting the switchover to %s: %w", m.Cluster, m.To, err)
	}
	start := time.Now()
	for {
		clusters, err := ndReadCNPG(ctx)
		if err == nil {
			for _, c := range clusters {
				if c.ref() == m.Cluster && c.Status.CurrentPrimary == m.To && c.settled() &&
					c.Status.Phase == "Cluster in healthy state" {
					fmt.Printf("CNPG %s: %s is primary and the cluster is healthy (%s)\n", m.Cluster, m.To, time.Since(start).Round(time.Second))
					return nil
				}
			}
		}
		if time.Since(start) > ndSwitchoverTimeout {
			return fmt.Errorf("CNPG %s: switchover to %s not healthy after %s; the node is not cordoned. Check: kubectl -n %s get cluster %s",
				m.Cluster, m.To, ndSwitchoverTimeout, ns, name)
		}
		time.Sleep(ndPoll)
	}
}

func ndVaultStepDown(ctx context.Context, node string) error {
	ensureVaultAddr()
	if out, err := exec.CommandContext(ctx, "vault", "operator", "step-down").CombinedOutput(); err != nil {
		return fmt.Errorf("vault operator step-down: %w: %s", err, strings.TrimSpace(string(out)))
	}
	start := time.Now()
	for time.Since(start) < ndVaultTimeout {
		var pods corev1.PodList
		if err := ndListJSON(ctx, &pods, "vault", "pods"); err == nil {
			if active, onNode, _ := ndVaultActive(node, pods.Items); active != "" && !onNode {
				fmt.Printf("Vault: %s is active now\n", active)
				return nil
			}
		}
		time.Sleep(ndPoll)
	}
	return fmt.Errorf("Vault: no active pod off %s %s after the step-down; the node is not cordoned", node, ndVaultTimeout)
}

// ---- uncordon ---------------------------------------------------------------

func nodeUncordonCmd(args []string) error {
	a, err := ndParseArgs("uncordon", args)
	if err != nil {
		return err
	}
	return ndUncordon(context.Background(), a.Node)
}

// ndUncordon uncordons, waits for the pods that were Pending to schedule,
// and releases the claim. Pods still Pending at the end are named; the
// node is schedulable either way.
func ndUncordon(ctx context.Context, node string) error {
	var pods corev1.PodList
	if err := ndListJSON(ctx, &pods, "", "pods"); err != nil {
		return err
	}
	waiting := ndUnschedulable(pods.Items)
	if err := runStreaming("kubectl", "uncordon", node); err != nil {
		return err
	}
	defer func() { _ = presenceRelease(ndLabel(node)) }()
	if len(waiting) == 0 {
		fmt.Printf("%s is schedulable; no pod was Pending\n", node)
		return nil
	}
	fmt.Printf("%s is schedulable; waiting for %d Pending pod(s): %s\n", node, len(waiting), strings.Join(waiting, ", "))
	start := time.Now()
	for {
		if err := ndListJSON(ctx, &pods, "", "pods"); err != nil {
			return err
		}
		still := ndStillPending(waiting, ndUnschedulable(pods.Items))
		if len(still) == 0 {
			fmt.Printf("all %d scheduled (%s)\n", len(waiting), time.Since(start).Round(time.Second))
			return nil
		}
		if time.Since(start) > ndPendingTimeout {
			return fmt.Errorf("still Pending after %s: %s (kubectl describe pod shows why)", ndPendingTimeout, strings.Join(still, ", "))
		}
		time.Sleep(ndPoll)
	}
}

// ndStillPending is the part of before still in now.
func ndStillPending(before, now []string) []string {
	var out []string
	for _, p := range before {
		if ndContains(now, p) {
			out = append(out, p)
		}
	}
	return out
}

// ---- test-reboot ------------------------------------------------------------

func nodeTestRebootCmd(args []string) error {
	a, err := ndParseArgs("test-reboot", args)
	if err != nil {
		return err
	}
	ctx := context.Background()
	if err := ndDrain(ctx, a, "homelab node test-reboot "+a.Node); err != nil || a.DryRun {
		return err
	}
	var n corev1.Node
	if err := ndGetJSON(ctx, &n, "get", "node", a.Node); err != nil {
		return err
	}
	ip := ndInternalIP(n)
	if ip == "" {
		return fmt.Errorf("%s has no InternalIP; it stays drained. `homelab node uncordon %s` returns it", a.Node, a.Node)
	}
	boot := n.Status.NodeInfo.BootID
	fmt.Printf("rebooting %s (%s)\n", a.Node, ip)
	start := time.Now()
	if _, err := (mtSSHNode{Target: ip}).Run(ctx, "systemctl", "reboot"); err != nil {
		var gone *mtNodeUnreachable
		if !errors.As(err, &gone) {
			return fmt.Errorf("reboot of %s: %w; it stays drained. `homelab node uncordon %s` returns it", a.Node, err, a.Node)
		}
	}
	for {
		if err := ndGetJSON(ctx, &n, "get", "node", a.Node); err == nil &&
			n.Status.NodeInfo.BootID != boot && ndNodeReady(n) {
			break
		}
		if time.Since(start) > ndBootTimeout {
			return fmt.Errorf("%s not Ready on a new boot after %s; it stays cordoned and claimed", a.Node, ndBootTimeout)
		}
		time.Sleep(ndPoll)
	}
	fmt.Printf("%s is Ready on a new boot after %s\n", a.Node, time.Since(start).Round(time.Second))
	return ndUncordon(ctx, a.Node)
}

func ndInternalIP(n corev1.Node) string {
	for _, a := range n.Status.Addresses {
		if a.Type == corev1.NodeInternalIP {
			return a.Address
		}
	}
	return ""
}
