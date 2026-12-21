package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
)

// Tests for `homelab maintenance check` (check.read-only, outcome.check-live
// and acceptance scenarios 1 to 4 of user story 1).

// mtCheckFixture is today's cluster: both apps, both tunnels, no Precision,
// no island namespace or PriorityClass, no plug chosen.
func mtCheckFixture(t *testing.T) (mtCheckEnv, *fakeMtKube, *fakeMtHA, *fakeMtMarker) {
	t.Helper()
	kube := mtFixtureKube(t)
	kube.put("cloudflared", "deployments", "cloudflared", []byte(`{"metadata":{"name":"cloudflared"}}`))
	kube.put("cloudflared", "secrets", "cloudflared-tunnel", []byte(`{"metadata":{"name":"cloudflared-tunnel"},"data":{"TUNNEL_TOKEN":"ZmFrZQ=="}}`))
	kube.put("tatkovagradina", "deployments", "cloudflared", []byte(`{"metadata":{"name":"cloudflared"}}`))
	kube.put("tatkovagradina", "secrets", "tatkovagradina-tunnel", []byte(`{"metadata":{"name":"tatkovagradina-tunnel"},"data":{"TUNNEL_TOKEN":"ZmFrZQ=="}}`))
	kube.execs["garage/deploy/garage//garage key info GKa39b32492df35396c54ba940"] = string(mtFixture(t, "garage-key-info.txt"))
	kube.execs["garage/deploy/garage//garage bucket info tatkovagradina"] = string(mtFixture(t, "garage-bucket-info.txt"))
	ha := &fakeMtHA{states: map[string]string{}}
	marker := &fakeMtMarker{}
	env := mtCheckEnv{list: mtFixtureList(t), kube: kube, marker: marker, ha: ha, resolve: publicResolver().resolve}
	return env, kube, ha, marker
}

// mtReady adds the parts the other tracks build, so only the named gap is left.
func mtReady(t *testing.T, env *mtCheckEnv, kube *fakeMtKube, ha *fakeMtHA) {
	t.Helper()
	env.list.Precision.PlugEntity = "switch.precision"
	ha.states["switch.precision"] = "off"
	kube.put("", "nodes", "dell-worker", []byte(`{"metadata":{"name":"dell-worker"},"spec":{"taints":[{"key":"node-role.viktorbarzin.me/opportunistic","value":"true","effect":"NoSchedule"}]},
		"status":{"addresses":[{"type":"InternalIP","address":"192.168.8.20"}],"conditions":[{"type":"Ready","status":"True"}]}}`))
	kube.put("", "namespaces", "island", []byte(`{"metadata":{"name":"island"}}`))
	kube.put("", "priorityclasses", "maintenance-island", []byte(`{"metadata":{"name":"maintenance-island"},"value":1500000}`))
}

func mtRunCheck(t *testing.T, env mtCheckEnv) (mtCheckReport, string) {
	t.Helper()
	rep, err := mtCheck(context.Background(), env)
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	if err := mtRenderCheck(&buf, rep); err != nil {
		t.Fatal(err)
	}
	return rep, buf.String()
}

func TestMaintenance_outcomeCheckLive_onlyThePrecisionBlocksToday(t *testing.T) {
	env, _, _, _ := mtCheckFixture(t)
	rep, out := mtRunCheck(t, env)
	if len(rep.Apps) != 2 {
		t.Fatalf("apps %d", len(rep.Apps))
	}
	for _, b := range rep.Blockers {
		if b.App != "window" {
			t.Fatalf("outcome.check-live: app blocker %+v\n%s", b, out)
		}
	}
	for _, want := range []string{"plug", "dell-worker", "namespace island", "PriorityClass maintenance-island"} {
		mtWantBlocker(t, rep.Blockers, want)
	}
	if len(rep.Blockers) != 4 {
		t.Fatalf("blockers %+v", rep.Blockers)
	}
}

func TestMaintenance_checkReadOnly_noWrites(t *testing.T) {
	env, _, _, marker := mtCheckFixture(t)
	rec := newFakeMtKube()
	kube := env.kube.(*fakeMtKube)
	rec.objects, rec.lists, rec.execs = kube.objects, kube.lists, kube.execs
	env.kube = rec
	ha := &fakeMtHA{states: map[string]string{"switch.precision": "off"}}
	env.ha = ha
	env.list.Precision.PlugEntity = "switch.precision"
	mtRunCheck(t, env)
	if len(rec.writes) != 0 {
		t.Fatalf("check.read-only: kube writes %v", rec.writes)
	}
	if len(ha.calls) != 0 {
		t.Fatalf("check.read-only: HA calls %v", ha.calls)
	}
	if len(marker.writes) != 0 {
		t.Fatalf("check.read-only: marker writes %v", marker.writes)
	}
	if len(rec.calls) == 0 {
		t.Fatal("the recording fake saw nothing; the check did not use it")
	}
}

func TestMaintenance_checkReadOnly_readyClusterHasNoBlockers(t *testing.T) {
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("blockers %+v", rep.Blockers)
	}
	if !strings.Contains(out, "No blockers") {
		t.Fatalf("output:\n%s", out)
	}
}

func TestMaintenance_checkReadOnly_printsTwinsDataAndSecretNamesOnly(t *testing.T) {
	env, _, _, _ := mtCheckFixture(t)
	_, out := mtRunCheck(t, env)
	for _, want := range []string{
		"kind: Deployment", "name: vaultwarden-twin", "name: tatkovagradina-twin",
		"database tatkovagradina (owner tatkovagradina",
		"PVC vaultwarden-data-encrypted -> vaultwarden-data-encrypted-twin (1Gi, local-path)",
		"bucket tatkovagradina (100.4 MiB)",
		"tatkovagradina-bucket-twin: S3_ACCESS_KEY_ID, S3_BUCKET, S3_ENDPOINT, S3_REGION, S3_SECRET_ACCESS_KEY",
		"vaultwarden-secrets-twin: smtp_password",
		"vaultwarden-backup", "Blockers (4)",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output lacks %q", want)
		}
	}
	// No Secret value, raw or base64, may appear.
	kube := env.kube.(*fakeMtKube)
	for key, raw := range kube.objects {
		if !strings.Contains(key, "/secrets/") {
			continue
		}
		var s corev1.Secret
		if err := json.Unmarshal(raw, &s); err != nil {
			t.Fatal(err)
		}
		for k, v := range s.Data {
			switch k {
			case "S3_BUCKET", "S3_REGION", "S3_ENDPOINT":
				continue // plain config that also names the bucket and the garage namespace
			}
			if strings.Contains(out, string(v)) || strings.Contains(out, base64.StdEncoding.EncodeToString(v)) {
				t.Fatalf("check.read-only: output shows the value of %s key %s", s.Name, k)
			}
		}
	}
	if t.Failed() {
		t.Log(out)
	}
}

func TestMaintenance_checkReadOnly_windowWideBlockers(t *testing.T) {
	cases := []struct {
		name string
		edit func(*mtCheckEnv, *fakeMtKube, *fakeMtHA, *fakeMtMarker)
		want string
	}{
		{"plug not in HA", func(e *mtCheckEnv, _ *fakeMtKube, h *fakeMtHA, _ *fakeMtMarker) {
			delete(h.states, "switch.precision")
		}, "switch.precision"},
		{"marker store missing", func(_ *mtCheckEnv, _ *fakeMtKube, _ *fakeMtHA, m *fakeMtMarker) {
			m.err = errors.New(`marker store missing: no Workers KV namespace titled "maintenance-marker"`)
		}, "marker store missing"},
		{"tunnel secret key missing", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			k.put("tatkovagradina", "secrets", "tatkovagradina-tunnel", []byte(`{"metadata":{"name":"tatkovagradina-tunnel"},"data":{}}`))
		}, "TUNNEL_TOKEN"},
		{"tunnel deployment missing", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			k.del("cloudflared", "deployments", "cloudflared")
		}, "cloudflared/cloudflared"},
		{"bucket over 1 GiB", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			k.execs["garage/deploy/garage//garage bucket info tatkovagradina"] = "Size:            2.1 GB (2.0 GiB)\n"
		}, "over 1 GiB"},
		{"app unreadable", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			k.del("vaultwarden", "deployments", "vaultwarden")
		}, "deployment vaultwarden/vaultwarden"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			env, kube, ha, marker := mtCheckFixture(t)
			mtReady(t, &env, kube, ha)
			c.edit(&env, kube, ha, marker)
			rep, _ := mtRunCheck(t, env)
			mtWantBlocker(t, rep.Blockers, c.want)
		})
	}
}

func TestMaintenance_checkReadOnly_openWindowIsInformation(t *testing.T) {
	env, kube, ha, marker := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	marker.state = mtMarkerState{VaultActive: true, KVActive: true}
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("an open window is not a blocker: %+v", rep.Blockers)
	}
	if !strings.Contains(out, "window is open") {
		t.Fatalf("output:\n%s", out)
	}
}

// check.read-only: the Precision is off before a window and start wakes it,
// so a joined but not Ready node is a note. check and start share one list.
func TestMaintenance_checkReadOnly_precisionNotReadyIsANote(t *testing.T) {
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	kube.put("", "nodes", "dell-worker", []byte(`{"metadata":{"name":"dell-worker"},"status":{"conditions":[{"type":"Ready","status":"Unknown"}]}}`))
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("a not Ready Precision is not a blocker: %+v", rep.Blockers)
	}
	if !strings.Contains(out, "Note: node dell-worker is not Ready; start wakes it") {
		t.Fatalf("output:\n%s", out)
	}
}

func TestMaintenance_checkReadOnly_flags(t *testing.T) {
	if help, err := mtParseCheckArgs(nil); help || err != nil {
		t.Fatalf("no args: %v %v", help, err)
	}
	for _, h := range []string{"-h", "--help"} {
		if help, err := mtParseCheckArgs([]string{h}); !help || err != nil {
			t.Fatalf("%s: %v %v", h, help, err)
		}
	}
	for _, bad := range []string{"--force", "x"} {
		if _, err := mtParseCheckArgs([]string{bad}); err == nil {
			t.Fatalf("%s must be an error", bad)
		}
	}
}

// Bare `homelab maintenance` and `homelab maintenance --help` print the five
// verbs and exit 0, so nobody reads `unknown command` as a missing feature.
func TestMaintenance_parentVerb_bareAndHelpListVerbs(t *testing.T) {
	for _, args := range [][]string{nil, {"--help"}, {"-h"}, {"help"}} {
		var out bytes.Buffer
		if err := mtHelp(&out, args); err != nil {
			t.Fatalf("%v: err = %v", args, err)
		}
		for _, verb := range []string{"check", "start", "end", "abort", "purge", "docs/runbooks/maintenance-window.md"} {
			if !strings.Contains(out.String(), verb) {
				t.Fatalf("%v: help has no %q:\n%s", args, verb, out.String())
			}
		}
	}
}

func TestMaintenance_parentVerb_unknownVerbErrs(t *testing.T) {
	var out bytes.Buffer
	err := mtHelp(&out, []string{"list"})
	if err == nil || !strings.Contains(err.Error(), `"list"`) {
		t.Fatalf("err = %v", err)
	}
	if !strings.Contains(out.String(), "check") {
		t.Fatalf("an unknown verb still prints the verbs:\n%s", out.String())
	}
}

func TestMaintenance_parentVerb_dispatchRoutesBareMaintenance(t *testing.T) {
	reg := buildRegistry()
	found := false
	for _, c := range reg {
		if len(c.Path) == 1 && c.Path[0] == "maintenance" {
			found = c.Tier == TierRead
		}
	}
	if !found {
		t.Fatal("no read-tier parent command for `maintenance`")
	}
}
