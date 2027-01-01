package main

import (
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
)

// The outage cut (spec 005 drill.outage): an nftables table on the Precision
// drops its traffic to Sofia's networks, keeps its own Calico blocks, and a
// systemd timer on the Precision removes it after 30 minutes.

// Shaped like `kubectl get blockaffinities.crd.projectcalico.org -o json`
// on 2027-01-01, plus a pending and a deleted block.
const mtCutAffinities = `{"apiVersion":"v1","kind":"List","items":[
 {"apiVersion":"crd.projectcalico.org/v1","kind":"BlockAffinity","metadata":{"name":"dell-worker-fd62-f088-7d06-1fe-1c9b-1067-f8ef-ca80-122"},
  "spec":{"cidr":"fd62:f088:7d06:1fe:1c9b:1067:f8ef:ca80/122","deleted":"false","node":"dell-worker","state":"confirmed","type":"host"}},
 {"apiVersion":"crd.projectcalico.org/v1","kind":"BlockAffinity","metadata":{"name":"dell-worker-10-10-162-192-26"},
  "spec":{"cidr":"10.10.162.192/26","deleted":"false","node":"dell-worker","state":"confirmed","type":"host"}},
 {"apiVersion":"crd.projectcalico.org/v1","kind":"BlockAffinity","metadata":{"name":"dell-worker-10-10-163-0-26"},
  "spec":{"cidr":"10.10.163.0/26","deleted":"false","node":"dell-worker","state":"pending","type":"host"}},
 {"apiVersion":"crd.projectcalico.org/v1","kind":"BlockAffinity","metadata":{"name":"dell-worker-10-10-163-64-26"},
  "spec":{"cidr":"10.10.163.64/26","deleted":"true","node":"dell-worker","state":"confirmed","type":"host"}},
 {"apiVersion":"crd.projectcalico.org/v1","kind":"BlockAffinity","metadata":{"name":"k8s-node1-10-10-36-128-26"},
  "spec":{"cidr":"10.10.36.128/26","deleted":"false","node":"k8s-node1","state":"confirmed","type":"host"}}
]}`

// drill.outage: only the node's confirmed, live blocks, IPv4 first.
func TestOutageCut_ParseCalicoBlocks(t *testing.T) {
	got, err := mtParseCalicoBlocks([]byte(mtCutAffinities), "dell-worker")
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"10.10.162.192/26", "fd62:f088:7d06:1fe:1c9b:1067:f8ef:ca80/122"}
	if !slices.Equal(got, want) {
		t.Fatalf("blocks = %v, want %v", got, want)
	}
}

// drill.outage: a cut without the node's blocks would break its own pods,
// so no block, bad JSON or a bad CIDR is an error.
func TestOutageCut_ParseCalicoBlocksRefusesWhatItCannotKeep(t *testing.T) {
	for name, raw := range map[string]string{
		"no block":  mtCutAffinities,
		"bad json":  `{"items":[`,
		"bad cidr":  `{"items":[{"spec":{"cidr":"10.10.162.300/26","deleted":"false","node":"ghost","state":"confirmed"}}]}`,
		"empty doc": `{"items":[]}`,
	} {
		t.Run(name, func(t *testing.T) {
			if got, err := mtParseCalicoBlocks([]byte(raw), "ghost"); err == nil {
				t.Fatalf("blocks = %v, want an error", got)
			}
		})
	}
}

var mtCutSofia = []string{
	"10.0.0.0/8", "192.168.1.0/24", "176.12.22.76/32",
	"2001:470:5a7f::/48", "fd62:f088:7d06::/48",
}

var mtCutKeep = []string{
	"10.10.162.192/26", "fd62:f088:7d06:1fe:1c9b:1067:f8ef:ca80/122", "2001:470:5a7f:8::/64",
}

// mtCutChain returns the body of chain name in script.
func mtCutChain(t *testing.T, script, name string) string {
	t.Helper()
	i := strings.Index(script, "chain "+name+" {")
	if i < 0 {
		t.Fatalf("script has no chain %s:\n%s", name, script)
	}
	rest := script[i:]
	return rest[:strings.Index(rest, "\n\t}")+3]
}

// drill.outage: one atomic ruleset that replaces any earlier table, with
// output and forward hooks that accept lo and the kept blocks before they
// drop Sofia.
func TestOutageCut_ScriptKeepsBeforeItDrops(t *testing.T) {
	script := mtCutScript(mtCutSofia, mtCutKeep)
	if !strings.HasPrefix(script, "add table inet island-cut\ndelete table inet island-cut\ntable inet island-cut {") {
		t.Fatalf("script does not replace the table atomically:\n%s", script)
	}
	for _, chain := range []string{"output", "forward"} {
		body := mtCutChain(t, script, chain)
		lines := strings.Split(body, "\n")
		var rules []string
		for _, l := range lines[1:] {
			if l = strings.TrimSpace(l); l != "" && l != "}" {
				rules = append(rules, l)
			}
		}
		want := []string{
			"type filter hook " + chain + " priority 0; policy accept;",
			`ip daddr { 10.10.162.192/26 } accept`,
			`ip6 daddr { fd62:f088:7d06:1fe:1c9b:1067:f8ef:ca80/122, 2001:470:5a7f:8::/64 } accept`,
			`ip daddr { 10.0.0.0/8, 192.168.1.0/24, 176.12.22.76/32 } drop`,
			`ip6 daddr { 2001:470:5a7f::/48, fd62:f088:7d06::/48 } drop`,
		}
		if chain == "output" {
			want = slices.Insert(want, 1, `oifname "lo" accept`)
		}
		if !slices.Equal(rules, want) {
			t.Errorf("chain %s rules:\n%s\nwant:\n%s", chain, strings.Join(rules, "\n"), strings.Join(want, "\n"))
		}
	}
}

// drill.outage: nft refuses overlapping intervals in one anonymous set, so a
// network inside another in the same list is folded into it, and a family
// with nothing to match gets no rule (nft refuses an empty set).
func TestOutageCut_ScriptFoldsOverlapsAndSkipsEmptyFamilies(t *testing.T) {
	script := mtCutScript([]string{"10.0.0.0/8", "10.0.20.0/24", "10.0.0.0/8"}, []string{"10.10.162.192/26"})
	body := mtCutChain(t, script, "output")
	if !strings.Contains(body, "ip daddr { 10.0.0.0/8 } drop") {
		t.Errorf("overlaps not folded:\n%s", body)
	}
	if strings.Contains(body, "ip6") {
		t.Errorf("empty IPv6 family got a rule:\n%s", body)
	}
}

// drill.outage: the timer removes the table after the TTL even if the CLI
// dies, the apply runs a few seconds later from a timer too (the cut drops
// the ssh session that would carry its answer), and both fire to the second.
func TestOutageCut_Argv(t *testing.T) {
	if mtCutTable != "island-cut" || mtCutTTL != 30*time.Minute {
		t.Fatalf("table %q ttl %v", mtCutTable, mtCutTTL)
	}
	script := mtCutScript(mtCutSofia, mtCutKeep)

	if got := mtCutCheckArgv(script); !slices.Equal(got, []string{"nft", "-c", script}) {
		t.Errorf("check argv = %q", got)
	}
	apply := mtCutApplyArgv(script)
	wantApply := []string{"systemd-run", "--unit=island-cut-apply", "--collect",
		"--on-active=5s", "--timer-property=AccuracySec=1s", "nft", script}
	if !slices.Equal(apply, wantApply) {
		t.Errorf("apply argv = %q, want %q", apply, wantApply)
	}
	expire := mtCutExpireArgv()
	wantExpire := []string{"systemd-run", "--unit=island-cut-expire", "--collect",
		"--on-active=1805s", "--timer-property=AccuracySec=1s", "nft", "delete", "table", "inet", "island-cut"}
	if !slices.Equal(expire, wantExpire) {
		t.Errorf("expire argv = %q, want %q", expire, wantExpire)
	}
	if got := mtCutPresentArgv(); !slices.Equal(got, []string{"nft", "list", "table", "inet", "island-cut"}) {
		t.Errorf("present argv = %q", got)
	}
}

// drill.outage: the cut is gone only when nft says the table does not
// exist; an unreachable Precision (still cut) or another error is not.
func TestOutageCut_Absent(t *testing.T) {
	gone := errors.New("ssh wizard@192.168.8.20 nft list table inet island-cut: exit status 1: " +
		"Error: No such file or directory\nlist table inet island-cut\n                 ^^^^^^^^^^")
	for _, tc := range []struct {
		name    string
		err     error
		absent  bool
		wantErr bool
	}{
		{"present", nil, false, false},
		{"gone", gone, true, false},
		{"unreachable", &mtNodeUnreachable{errors.New("exit status 255: Connection timed out")}, false, true},
		{"other", errors.New("exit status 1: sudo: a password is required"), false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			absent, err := mtCutAbsent(tc.err)
			if absent != tc.absent || (err != nil) != tc.wantErr {
				t.Fatalf("absent=%v err=%v, want absent=%v err=%v", absent, err, tc.absent, tc.wantErr)
			}
		})
	}
}
