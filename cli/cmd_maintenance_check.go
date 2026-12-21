package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
)

// `homelab maintenance check` (spec 005 check.read-only): build each Twin
// from the live cluster without creating it and list what would block a
// window. It changes nothing: it uses only reads from kubectl, Vault,
// Workers KV, Home Assistant and public DNS.

const mtCheckUsage = `usage: homelab maintenance check

Reads maintenance-apps.yaml and the live cluster, builds each Twin without
creating it, and prints the Twin Deployment, its data copies and its Secret
copies (names and keys only). Then it lists what blocks a window. It changes
nothing and exits non-zero when anything blocks a window.
`

const (
	mtWindowScope = "window"
	mtMaxBucket   = int64(1) << 30
)

type mtCheckEnv struct {
	list    mtList
	kube    mtKubeReader
	marker  mtMarker
	ha      mtHA
	resolve mtResolver
}

type mtCheckBucket struct {
	Name   string
	Size   int64
	Secret string
}

type mtCheckApp struct {
	Twin    mtTwin
	Buckets []mtCheckBucket
	Info    []string
}

type mtCheckReport struct {
	Apps     []mtCheckApp
	Info     []string
	Blockers []mtBlocker
}

// maintenanceHelp is the parent verb. Without it, `homelab maintenance` and
// `homelab maintenance --help` printed `unknown command: "maintenance"`,
// which reads as the verb not existing (the same mistake as bare `homelab tf`).
func maintenanceHelp(args []string) error { return mtHelp(os.Stdout, args) }

func mtHelp(w io.Writer, args []string) error {
	fmt.Fprintln(w, "homelab maintenance: run the Listed apps on the Precision while the Sofia R730 is off.")
	fmt.Fprintln(w)
	for _, c := range maintenanceCommands() {
		if len(c.Path) < 2 {
			continue
		}
		fmt.Fprintf(w, "  homelab %-18s %s\n", c.name(), c.Summary)
	}
	fmt.Fprintln(w)
	fmt.Fprintln(w, "The list is maintenance-apps.yaml. Steps: docs/runbooks/maintenance-window.md.")
	if len(args) == 0 {
		return nil
	}
	switch args[0] {
	case "-h", "--help", "help":
		return nil
	}
	return fmt.Errorf("maintenance: unknown verb %q", args[0])
}

func mtParseCheckArgs(args []string) (help bool, err error) {
	for _, a := range args {
		switch a {
		case "-h", "--help":
			help = true
		default:
			return false, fmt.Errorf("maintenance check: unknown argument %q (it takes no flags)", a)
		}
	}
	return help, nil
}

func maintenanceCheckMain(args []string) error {
	help, err := mtParseCheckArgs(args)
	if err != nil {
		return err
	}
	if help {
		fmt.Print(mtCheckUsage)
		return nil
	}
	cwd, err := os.Getwd()
	if err != nil {
		return err
	}
	home, _ := os.UserHomeDir()
	list, _, err := mtReadList(cwd, home)
	if err != nil {
		return err
	}
	ensureVaultAddr() // the caller's own token, like `homelab vault kv`; the scoped token cannot read secret/maintenance
	env := mtCheckEnv{
		list:    list,
		kube:    newMtKubectl(),
		marker:  newMtMarker(list.Marker),
		ha:      newMtHA(list.Precision),
		resolve: newMtResolver(list.Precision.Resolvers),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	rep, err := mtCheck(ctx, env)
	if err != nil {
		return err
	}
	if err := mtRenderCheck(os.Stdout, rep); err != nil {
		return err
	}
	if n := len(rep.Blockers); n > 0 {
		return fmt.Errorf("maintenance check: %d blocker(s); start would refuse", n)
	}
	return nil
}

// mtCheck builds every Twin and collects the blockers. It reads only.
func mtCheck(ctx context.Context, env mtCheckEnv) (mtCheckReport, error) {
	var rep mtCheckReport
	block := func(app, reason string) { rep.Blockers = append(rep.Blockers, mtBlocker{App: app, Reason: reason}) }
	p := env.list.Precision

	// The marker stores.
	st, err := env.marker.Read(ctx)
	switch {
	case err != nil:
		block(mtWindowScope, err.Error())
	case st.VaultActive || st.KVActive:
		rep.Info = append(rep.Info, fmt.Sprintf("a window is open (Vault marker %t, Workers KV marker %t); run end or abort to close it", st.VaultActive, st.KVActive))
	}

	// The plug.
	if p.PlugEntity == "" {
		block(mtWindowScope, "precision.plug_entity is empty: no HA London plug is chosen, so start cannot wake the Precision")
	} else if _, err := env.ha.State(ctx, p.PlugEntity); errors.Is(err, errMtNotFound) {
		block(mtWindowScope, fmt.Sprintf("plug %s does not exist in HA %s", p.PlugEntity, p.HAInstance))
	} else if err != nil {
		block(mtWindowScope, fmt.Sprintf("plug %s: HA unreadable: %v", p.PlugEntity, err))
	}

	// The Precision node.
	if node, err := mtGetInto[corev1.Node](ctx, env.kube, "", "nodes", p.Node); errors.Is(err, errMtNotFound) {
		block(mtWindowScope, fmt.Sprintf("node %s is not in the cluster", p.Node))
	} else if err != nil {
		block(mtWindowScope, fmt.Sprintf("node %s: %v", p.Node, err))
	} else if !mtNodeReady(node) {
		// The Precision is off between windows; start wakes it.
		rep.Info = append(rep.Info, fmt.Sprintf("node %s is not Ready; start wakes it", p.Node))
	}

	// What the infra stacks add.
	for _, obj := range []struct{ resource, name, label string }{
		{"namespaces", mtIslandNamespace, "namespace " + mtIslandNamespace},
		{"priorityclasses", mtPriorityClass, "PriorityClass " + mtPriorityClass},
	} {
		if _, err := env.kube.Get(ctx, "", obj.resource, obj.name); errors.Is(err, errMtNotFound) {
			block(mtWindowScope, obj.label+" does not exist (stacks/opportunistic-nodes creates it)")
		} else if err != nil {
			block(mtWindowScope, fmt.Sprintf("%s: %v", obj.label, err))
		}
	}

	// The tunnels.
	for _, name := range sortedKeys(env.list.Tunnels) {
		tn := env.list.Tunnels[name]
		if _, err := env.kube.Get(ctx, tn.Namespace, "deployments", tn.Deployment); err != nil {
			block(mtWindowScope, fmt.Sprintf("tunnel %s: Deployment %s/%s: %v", name, tn.Namespace, tn.Deployment, err))
		}
		s, err := mtGetInto[corev1.Secret](ctx, env.kube, tn.Namespace, "secrets", tn.Secret)
		if err != nil {
			block(mtWindowScope, fmt.Sprintf("tunnel %s: Secret %s/%s: %v", name, tn.Namespace, tn.Secret, err))
		} else if len(s.Data[tn.Key]) == 0 {
			block(mtWindowScope, fmt.Sprintf("tunnel %s: Secret %s/%s has no key %s", name, tn.Namespace, tn.Secret, tn.Key))
		}
	}

	// Each Listed app.
	for _, app := range env.list.Apps {
		src, err := mtLoadSource(ctx, env.kube, env.list, app)
		if err != nil {
			block(app.key(), err.Error())
			continue
		}
		tw, blockers := mtBuildTwin(ctx, src, p, env.resolve)
		rep.Blockers = append(rep.Blockers, blockers...)
		ca := mtCheckApp{Twin: tw}
		for _, ref := range mtPodSecretRefs(src.Deployment.Spec.Template.Spec) {
			if _, ok := src.Secrets[ref.Name]; !ok {
				ca.Info = append(ca.Info, fmt.Sprintf("optional Secret %s is absent; the Twin's reference to %s%s stays optional", ref.Name, ref.Name, mtTwinSuffix))
			}
		}
		for _, k := range tw.BucketKeys {
			buckets, err := mtGarageBuckets(ctx, env.kube, k.AccessKeyID)
			if err != nil {
				block(app.key(), fmt.Sprintf("Garage key in Secret %s: %v", k.Secret, err))
				continue
			}
			for _, b := range buckets {
				size, err := mtGarageBucketSize(ctx, env.kube, b)
				if err != nil {
					block(app.key(), fmt.Sprintf("bucket %s: %v", b, err))
					continue
				}
				if size > mtMaxBucket {
					block(app.key(), fmt.Sprintf("bucket %s uses %s, over 1 GiB", b, mtHumanBytes(size)))
				}
				ca.Buckets = append(ca.Buckets, mtCheckBucket{Name: b, Size: size, Secret: k.Secret})
			}
		}
		rep.Apps = append(rep.Apps, ca)
	}
	return rep, ctx.Err()
}

func mtNodeReady(n corev1.Node) bool {
	for _, c := range n.Status.Conditions {
		if c.Type == corev1.NodeReady {
			return c.Status == corev1.ConditionTrue
		}
	}
	return false
}

func mtHumanBytes(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GiB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MiB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.1f KiB", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d B", n)
}

// mtRenderCheck prints the report. Secret copies appear by name and key
// names only; no Secret value is ever printed.
func mtRenderCheck(w io.Writer, rep mtCheckReport) error {
	var b strings.Builder
	for _, a := range rep.Apps {
		tw := a.Twin
		fmt.Fprintf(&b, "== %s ==\n\nTwin Deployment:\n", tw.App.key())
		y, err := mtYAML(tw.Deployment)
		if err != nil {
			return err
		}
		b.Write(y)
		b.WriteString("\nData copies:\n")
		n := 0
		for _, d := range tw.Databases {
			fmt.Fprintf(&b, "  database %s (owner %s, password from Secret %s%s)\n", d.Name, d.Owner, d.Secret, mtTwinSuffix)
			n++
		}
		for _, p := range tw.PVCCopies {
			size := p.Spec.Resources.Requests[corev1.ResourceStorage]
			fmt.Fprintf(&b, "  PVC %s -> %s (%s, %s)\n", strings.TrimSuffix(p.Name, mtTwinSuffix), p.Name, size.String(), mtStorageClass)
			n++
		}
		for _, bk := range a.Buckets {
			fmt.Fprintf(&b, "  bucket %s (%s) with the key in Secret %s%s\n", bk.Name, mtHumanBytes(bk.Size), bk.Secret, mtTwinSuffix)
			n++
		}
		if n == 0 {
			b.WriteString("  none\n")
		}
		b.WriteString("\nSecret copies (names and keys only):\n")
		if len(tw.SecretCopies) == 0 {
			b.WriteString("  none\n")
		}
		for _, s := range tw.SecretCopies {
			fmt.Fprintf(&b, "  %s: %s\n", s.Name, strings.Join(sortedKeys(s.Data), ", "))
		}
		fmt.Fprintf(&b, "\nNetworkPolicy %s admits %s and namespace traefik on TCP %d\n", tw.NetworkPolicy.Name, mtNetpolSource(tw), tw.AppPort)
		if len(tw.CronJobs) > 0 {
			fmt.Fprintf(&b, "CronJobs suspended for the window: %s\n", strings.Join(tw.CronJobs, ", "))
		}
		for _, i := range a.Info {
			fmt.Fprintf(&b, "Note: %s\n", i)
		}
		b.WriteString("\n")
	}
	for _, i := range rep.Info {
		fmt.Fprintf(&b, "Note: %s\n", i)
	}
	if len(rep.Blockers) == 0 {
		b.WriteString("No blockers: start may run.\n")
	} else {
		fmt.Fprintf(&b, "Blockers (%d):\n", len(rep.Blockers))
		for _, bl := range rep.Blockers {
			fmt.Fprintf(&b, "  %s: %s\n", bl.App, bl.Reason)
		}
	}
	_, err := io.WriteString(w, b.String())
	return err
}

func mtNetpolSource(tw mtTwin) string {
	for _, r := range tw.NetworkPolicy.Spec.Ingress {
		for _, f := range r.From {
			if f.IPBlock != nil {
				return f.IPBlock.CIDR
			}
		}
	}
	return "no address"
}
