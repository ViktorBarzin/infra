package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// cli.presence: hold and release hold the presence claim
// infra:restart-waves for their run; a dry run claims nothing.
func TestRestartPresence_claimedForWritesNotForDryRun(t *testing.T) {
	f := rsWaveCluster(t)
	ran := false
	run := func(context.Context, rsEnv) error {
		ran = true
		if len(f.claims) != 1 || f.claims[0] != "claim infra:restart-waves 30m0s" {
			t.Errorf("run started with claims %v", f.claims)
		}
		return nil
	}
	if err := rsWriteMain("hold", false, f.env(&bytes.Buffer{}), run); err != nil || !ran {
		t.Fatalf("err %v ran %v", err, ran)
	}
	if strings.Join(f.claims, ",") != "claim infra:restart-waves 30m0s,release infra:restart-waves" {
		t.Fatalf("claims %v", f.claims)
	}

	// presence's default TTL is 15 min, and a release runs for hours.
	f.claims = nil
	if err := rsWriteMain("release", false, f.env(&bytes.Buffer{}), func(context.Context, rsEnv) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if strings.Join(f.claims, ",") != "claim infra:restart-waves 6h0m0s,release infra:restart-waves" {
		t.Fatalf("claims %v", f.claims)
	}

	f.claims = nil
	if err := rsWriteMain("release", true, f.env(&bytes.Buffer{}), func(context.Context, rsEnv) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if len(f.claims) != 0 {
		t.Fatalf("a dry run claimed %v", f.claims)
	}
}

// cli.presence: the claim reaches presence with its TTL. While the verb
// runs it claims again, because after a hold presence's Dolt is down when
// release starts, and a heartbeat has no row to extend. Every presence
// run of one verb names the same session: in a plain shell presence would
// give each run a new id.
func TestRestartPresence_claimsAgainUnderOneSession(t *testing.T) {
	for _, tc := range []struct {
		name, agent string
		session     *regexp.Regexp
	}{
		{"plain shell", "", regexp.MustCompile(`^[^@ ]+@[^@ ]+@shell-[0-9a-f]{8}$`)},
		{"agent", "c0ffee", regexp.MustCompile(`^$`)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			log := filepath.Join(dir, "argv")
			script := filepath.Join(dir, "presence")
			body := "#!/bin/sh\necho \"$CLAUDE_SESSION_ID|$*\" >> " + log + "\necho presence: warning: dolt unreachable >&2\n"
			if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
				t.Fatal(err)
			}
			t.Setenv("HOMELAB_PRESENCE", script)
			for _, v := range rsPresenceSessionVars {
				t.Setenv(v, "")
			}
			t.Setenv("CLAUDE_CODE_SESSION_ID", tc.agent)

			env := rsRealEnv(&bytes.Buffer{})
			if err := env.Claim(rsPresence, "homelab restart release", rsClaimTTL["release"]); err != nil {
				t.Fatal(err)
			}
			env.Reclaim(rsPresence, "homelab restart release", rsClaimTTL["release"])
			if err := env.Unclaim(rsPresence); err != nil {
				t.Fatal(err)
			}
			got, err := os.ReadFile(log)
			if err != nil {
				t.Fatal(err)
			}
			lines := strings.Split(strings.TrimSuffix(string(got), "\n"), "\n")
			claim := "claim infra:restart-waves --ttl 21600 --purpose homelab restart release"
			want := []string{claim, claim, "release infra:restart-waves"}
			if len(lines) != len(want) {
				t.Fatalf("presence runs %q, want %q", lines, want)
			}
			session, _, _ := strings.Cut(lines[0], "|")
			if !tc.session.MatchString(session) {
				t.Fatalf("session %q, want %s", session, tc.session)
			}
			for i, l := range lines {
				if l != session+"|"+want[i] {
					t.Errorf("run %d: %q, want %q", i, l, session+"|"+want[i])
				}
			}
		})
	}
}

// The verbs are wired, tagged read or write for `homelab manifest`, and
// the parent verb prints them.
func TestRestartCommands_registeredWithTiers(t *testing.T) {
	tiers := map[string]Tier{}
	for _, c := range buildRegistry() {
		if len(c.Path) > 0 && c.Path[0] == "restart" {
			tiers[c.name()] = c.Tier
		}
	}
	want := map[string]Tier{
		"restart": TierRead, "restart check": TierRead, "restart status": TierRead,
		"restart hold": TierWrite, "restart release": TierWrite, "restart auto": TierWrite,
		"restart quiet": TierRead, "restart quiet status": TierRead,
		"restart quiet on": TierWrite, "restart quiet off": TierWrite,
	}
	for name, tier := range want {
		if tiers[name] != tier {
			t.Errorf("%s: tier %q, want %q", name, tiers[name], tier)
		}
	}
	if len(tiers) != len(want) {
		t.Errorf("restart verbs %v", tiers)
	}

	for _, args := range [][]string{nil, {"--help"}, {"help"}} {
		var out bytes.Buffer
		if err := rsHelp(&out, args); err != nil {
			t.Fatalf("%v: %v", args, err)
		}
		for _, w := range []string{"restart check", "restart hold", "restart release", "restart status", "docs/runbooks/proxmox-host-restart.md", "ADR-0058"} {
			if !strings.Contains(out.String(), w) {
				t.Errorf("%v: help has no %q:\n%s", args, w, out.String())
			}
		}
	}
	if err := rsHelp(&bytes.Buffer{}, []string{"stop"}); err == nil || !strings.Contains(err.Error(), `"stop"`) {
		t.Fatalf("unknown verb: err %v", err)
	}
}

// Each verb takes only its own flags, and an unknown one is an error,
// never dropped.
func TestRestartArgs_perVerbFlags(t *testing.T) {
	ok := []struct {
		verb string
		args []string
	}{
		{"check", nil},
		{"status", []string{"--help"}},
		{"hold", []string{"--dry-run", "--for=2h", "--namespace", "echo", "--namespace=url"}},
		{"release", []string{"--force", "--dry-run", "--namespace", "echo"}},
	}
	for _, c := range ok {
		if _, err := rsParseArgs(c.verb, c.args); err != nil {
			t.Errorf("%s %v: %v", c.verb, c.args, err)
		}
	}
	a, _ := rsParseArgs("hold", []string{"--namespace", "echo", "--namespace=url", "--dry-run"})
	if strings.Join(a.Namespaces, ",") != "echo,url" || !a.DryRun {
		t.Fatalf("parsed %+v", a)
	}
	bad := []struct {
		verb string
		args []string
	}{
		{"check", []string{"--dry-run"}},
		{"status", []string{"--namespace", "echo"}},
		{"hold", []string{"--force"}},
		{"release", []string{"--for", "2h"}},
		{"hold", []string{"--namespace"}},
		{"hold", []string{"echo"}},
		{"release", []string{"--dry-run=yes"}},
	}
	for _, c := range bad {
		if _, err := rsParseArgs(c.verb, c.args); err == nil {
			t.Errorf("%s %v: no error", c.verb, c.args)
		}
	}
}

// `homelab how` routes a host restart to these verbs; before them it
// answered "restart the proxmox host" with `homelab services`.
func TestRestartCapability_howFindsTheVerbs(t *testing.T) {
	for _, task := range []string{
		"restart the proxmox host",
		"reboot the R730",
		"shut down the hypervisor for a cleaning",
		"avoid a boot storm when the host starts",
	} {
		hits := matchCapabilities(capabilities(), task)
		if len(hits) == 0 || !strings.HasPrefix(hits[0].Use, "homelab restart") {
			t.Errorf("%q: top hit %v", task, hits)
		}
	}
	for _, task := range []string{"restart my deployment", "restart the traefik pods"} {
		for _, h := range matchCapabilities(capabilities(), task) {
			if strings.HasPrefix(h.Use, "homelab restart") {
				t.Errorf("%q routes to the restart waves row", task)
			}
		}
	}
}
