package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"time"
)

// The outage cut (spec 005 drill.outage): after start, an nftables table on
// the Precision drops its traffic to Sofia's networks for mtCutTTL, as if
// the R730 were off. A systemd timer on the Precision removes the table, so
// the cut ends even if the CLI dies.
//
// The cut also drops the devvm's ssh session (the devvm is inside
// 10.0.0.0/8), so the CLI cannot run anything on the Precision while it
// holds. The order is: mtCutCheckArgv (nft -c, nothing changes), then
// mtCutExpireArgv (the timer that ends it), then mtCutApplyArgv (a timer
// that applies it mtCutDelay later, after ssh has returned). The cut has
// ended when ssh works again and mtCutAbsent says the table is gone.

const (
	mtCutTable  = "island-cut" // nft table name, family inet
	mtCutFamily = "inet"
	mtCutTTL    = 30 * time.Minute
	// mtCutDelay lets the ssh session that arms the apply timer return
	// before the cut drops it.
	mtCutDelay      = 5 * time.Second
	mtCutApplyUnit  = "island-cut-apply"
	mtCutExpireUnit = "island-cut-expire"
)

// mtParseCalicoBlocks returns the IPAM blocks Calico has confirmed for
// node, from `kubectl get blockaffinities.crd.projectcalico.org -o json`,
// IPv4 first. The node's pods have addresses in them, so the cut keeps
// them. Read them right before the cut: Calico claims another block when
// one fills. No block is an error, because a cut that keeps none breaks
// the node's own pods.
func mtParseCalicoBlocks(raw []byte, node string) ([]string, error) {
	var list struct {
		Items []struct {
			Spec struct {
				CIDR    string `json:"cidr"`
				Node    string `json:"node"`
				State   string `json:"state"`
				Deleted string `json:"deleted"`
			} `json:"spec"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil, fmt.Errorf("reading Calico block affinities: %w", err)
	}
	var blocks []netip.Prefix
	for _, it := range list.Items {
		s := it.Spec
		if s.Node != node || s.State != "confirmed" || s.Deleted == "true" {
			continue
		}
		p, err := netip.ParsePrefix(s.CIDR)
		if err != nil {
			return nil, fmt.Errorf("Calico block of %s: %w", node, err)
		}
		blocks = append(blocks, p.Masked())
	}
	if len(blocks) == 0 {
		return nil, fmt.Errorf("Calico has no confirmed block on %s, so the cut cannot keep its pods' addresses", node)
	}
	slices.SortFunc(blocks, func(a, b netip.Prefix) int {
		if a.Addr().Is4() != b.Addr().Is4() {
			if a.Addr().Is4() {
				return -1
			}
			return 1
		}
		return cmp.Or(a.Addr().Compare(b.Addr()), cmp.Compare(a.Bits(), b.Bits()))
	})
	out := make([]string, len(blocks))
	for i, p := range blocks {
		out[i] = p.String()
	}
	return out, nil
}

// mtCutScript is the nft ruleset of the cut: table inet island-cut with
// an output and a forward base chain (the node's own traffic and its
// pods'), which accept lo and the keep networks, then drop sofiaNets. The
// add and delete before it replace an earlier table in the same atomic
// run. The inputs come from validated config and mtParseCalicoBlocks; an
// entry that is not a prefix goes into the ruleset as is, so nft -c
// refuses it.
func mtCutScript(sofiaNets, keep []string) string {
	keep4, keep6 := mtCutFamilies(keep)
	drop4, drop6 := mtCutFamilies(sofiaNets)
	var b strings.Builder
	fmt.Fprintf(&b, "add table %[1]s %[2]s\ndelete table %[1]s %[2]s\ntable %[1]s %[2]s {\n", mtCutFamily, mtCutTable)
	for _, chain := range []string{"output", "forward"} {
		fmt.Fprintf(&b, "\tchain %s {\n\t\ttype filter hook %s priority 0; policy accept;\n", chain, chain)
		if chain == "output" {
			b.WriteString("\t\toifname \"lo\" accept\n")
		}
		for _, r := range []struct {
			match, verdict string
			nets           []string
		}{
			{"ip daddr", "accept", keep4},
			{"ip6 daddr", "accept", keep6},
			{"ip daddr", "drop", drop4},
			{"ip6 daddr", "drop", drop6},
		} {
			if len(r.nets) > 0 {
				fmt.Fprintf(&b, "\t\t%s { %s } %s\n", r.match, strings.Join(r.nets, ", "), r.verdict)
			}
		}
		b.WriteString("\t}\n")
	}
	b.WriteString("}\n")
	return b.String()
}

// mtCutFamilies splits nets into IPv4 and IPv6, in their order, without
// duplicates and without a network that another one in the list contains:
// nft refuses overlapping intervals in one anonymous set.
func mtCutFamilies(nets []string) (v4, v6 []string) {
	parsed := make([]netip.Prefix, len(nets))
	for i, n := range nets {
		if p, err := netip.ParsePrefix(n); err == nil {
			parsed[i] = p.Masked()
		}
	}
	for i, n := range nets {
		p := parsed[i]
		if p.IsValid() && slices.ContainsFunc(parsed[:i], func(q netip.Prefix) bool { return mtPrefixCovers(q, p) }) {
			continue
		}
		if p.IsValid() && slices.ContainsFunc(parsed[i+1:], func(q netip.Prefix) bool { return q != p && mtPrefixCovers(q, p) }) {
			continue
		}
		if strings.Contains(n, ":") {
			v6 = append(v6, n)
		} else {
			v4 = append(v4, n)
		}
	}
	return v4, v6
}

// mtPrefixCovers is true when q contains all of p.
func mtPrefixCovers(q, p netip.Prefix) bool {
	return q.IsValid() && q.Bits() <= p.Bits() && q.Contains(p.Addr())
}

// mtCutTimer is systemd-run argv for a transient timer unit that runs
// argv after d. AccuracySec=1s because the default lets it fire up to a
// minute late; --collect unloads the unit even if argv fails, so a rerun
// can use the name again.
func mtCutTimer(unit string, d time.Duration, argv ...string) []string {
	return append([]string{"systemd-run", "--unit=" + unit, "--collect",
		"--on-active=" + strconv.Itoa(int(d.Seconds())) + "s", "--timer-property=AccuracySec=1s"}, argv...)
}

// mtCutCheckArgv checks script with nft -c, which changes nothing.
func mtCutCheckArgv(script string) []string {
	return []string{"nft", "-c", script}
}

// mtCutApplyArgv applies script mtCutDelay from now, from a timer on the
// Precision: the cut drops the ssh session that runs this, so nft cannot
// run inside it. Arm mtCutExpireArgv first.
func mtCutApplyArgv(script string) []string {
	return mtCutTimer(mtCutApplyUnit, mtCutDelay, "nft", script)
}

// mtCutExpireArgv deletes the table mtCutTTL after the apply fires.
func mtCutExpireArgv() []string {
	return mtCutTimer(mtCutExpireUnit, mtCutTTL+mtCutDelay, "nft", "delete", "table", mtCutFamily, mtCutTable)
}

// mtCutPresentArgv succeeds while the table exists.
func mtCutPresentArgv() []string {
	return []string{"nft", "list", "table", mtCutFamily, mtCutTable}
}

// mtCutAbsent reads the error of mtCutPresentArgv run through mtNode: the
// cut is gone only when nft says the table does not exist. An unreachable
// Precision (the cut still holds) or any other failure is an error.
func mtCutAbsent(err error) (bool, error) {
	var down *mtNodeUnreachable
	switch {
	case err == nil:
		return false, nil
	case errors.As(err, &down):
		return false, err
	case strings.Contains(err.Error(), "No such file or directory"):
		return true, nil
	}
	return false, err
}
