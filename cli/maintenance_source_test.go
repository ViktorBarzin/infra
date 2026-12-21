package main

import (
	"context"
	"encoding/json"
	"reflect"
	"sort"
	"strings"
	"testing"

	networkingv1 "k8s.io/api/networking/v1"
)

// Tests for mtLoadSource, the read-only cluster reader behind twin.generated
// and list.rules.

func TestMaintenance_twinGenerated_loadsShopSource(t *testing.T) {
	kube := mtFixtureKube(t)
	l := mtFixtureList(t)
	src, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "tatkovagradina"))
	if err != nil {
		t.Fatal(err)
	}
	if src.Deployment.Name != "tatkovagradina" || src.Service.Name != "tatkovagradina" {
		t.Fatalf("deployment %q service %q", src.Deployment.Name, src.Service.Name)
	}
	var ings []string
	for _, i := range src.Ingresses {
		ings = append(ings, i.Name)
	}
	sort.Strings(ings)
	if strings.Join(ings, ",") != "tatkovagradina,tatkovagradina-www-tatkovagradina-com" {
		t.Fatalf("ingresses = %v; listmonk's host is not an entry host", ings)
	}
	for name, fa := range src.ForwardAuth {
		if fa {
			t.Fatalf("list.rules: ingress %s has no forward auth, got true", name)
		}
	}
	if len(src.Secrets) != 12 {
		t.Fatalf("secrets = %d, want the 12 the pod names", len(src.Secrets))
	}
	if _, ok := src.Secrets["ghcr-credentials"]; !ok {
		t.Fatal("imagePullSecrets must be read")
	}
	if got := src.DBSecrets["tatkovagradina"]; got != "tatkovagradina-db-creds" {
		t.Fatalf("DBSecrets = %v", src.DBSecrets)
	}
	if len(src.PVCs) != 0 || len(src.CronJobs) != 0 {
		t.Fatalf("shop has no PVC and no CronJob, got %v %v", src.PVCs, src.CronJobs)
	}
	if !mtContains(src.Namespaces, "dbaas") || !mtContains(src.Namespaces, "garage") {
		t.Fatal("namespaces not read")
	}
	// The Precision is absent: the declared address and taint stand in.
	if src.NodeIP != "192.168.8.20" || len(src.NodeTaints) != 1 || src.NodeTaints[0].Key != mtOpportunisticTaint {
		t.Fatalf("node fallback = %s %v", src.NodeIP, src.NodeTaints)
	}
	for _, c := range kube.calls {
		if strings.HasPrefix(c, "list /secrets") {
			t.Fatal("check.read-only: Secrets are read by name, never listed cluster-wide")
		}
	}
}

func TestMaintenance_twinGenerated_loadsVaultwardenSource(t *testing.T) {
	kube := mtFixtureKube(t)
	l := mtFixtureList(t)
	src, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "vaultwarden"))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := src.PVCs["vaultwarden-data-encrypted"]; !ok || len(src.PVCs) != 1 {
		t.Fatalf("PVCs = %v", src.PVCs)
	}
	if !reflect.DeepEqual(src.CronJobs, []string{"vaultwarden-backup", "vaultwarden-integrity-check"}) {
		t.Fatalf("CronJobs = %v", src.CronJobs)
	}
	if _, ok := src.Secrets["vaultwarden-secrets"]; !ok || len(src.Secrets) != 1 {
		t.Fatalf("Secrets = %v", src.Secrets)
	}
	if len(src.DBSecrets) != 0 {
		t.Fatalf("vaultwarden has no Postgres role, got %v", src.DBSecrets)
	}
}

func TestMaintenance_twinPlacement_readsLiveNode(t *testing.T) {
	kube := mtFixtureKube(t)
	kube.put("", "nodes", "dell-worker", []byte(`{"apiVersion":"v1","kind":"Node","metadata":{"name":"dell-worker"},
		"spec":{"taints":[{"key":"node-role.viktorbarzin.me/opportunistic","value":"true","effect":"NoSchedule"},{"key":"extra","effect":"NoExecute"}]},
		"status":{"addresses":[{"type":"Hostname","address":"dell-worker"},{"type":"InternalIP","address":"192.168.8.21"}]}}`))
	l := mtFixtureList(t)
	src, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "vaultwarden"))
	if err != nil {
		t.Fatal(err)
	}
	if src.NodeIP != "192.168.8.21" || len(src.NodeTaints) != 2 {
		t.Fatalf("node = %s %v", src.NodeIP, src.NodeTaints)
	}
}

func TestMaintenance_listRules_forwardAuthDirectAndChained(t *testing.T) {
	for _, mw := range []string{"traefik-authentik-forward-auth@kubernetescrd", "authentik-ak-outpost-public@kubernetescrd", "traefik-sso-chain@kubernetescrd"} {
		t.Run(mw, func(t *testing.T) {
			kube := mtFixtureKube(t)
			// A chain in traefik that ends in the Authentik outpost.
			var mws struct {
				APIVersion string            `json:"apiVersion"`
				Kind       string            `json:"kind"`
				Items      []json.RawMessage `json:"items"`
			}
			if err := json.Unmarshal(kube.lists["/middlewares.traefik.io"], &mws); err != nil {
				t.Fatal(err)
			}
			mws.Items = append(mws.Items, json.RawMessage(`{"apiVersion":"traefik.io/v1alpha1","kind":"Middleware","metadata":{"name":"sso-chain","namespace":"traefik"},"spec":{"chain":{"middlewares":[{"name":"real-ip"},{"name":"authentik-forward-auth"}]}}}`))
			b, _ := json.Marshal(mws)
			kube.lists["/middlewares.traefik.io"] = b

			var ing networkingv1.Ingress
			if err := json.Unmarshal(kube.objects["vaultwarden/ingresses/vaultwarden"], &ing); err != nil {
				t.Fatal(err)
			}
			ing.Annotations["traefik.ingress.kubernetes.io/router.middlewares"] += "," + mw
			raw, _ := json.Marshal(networkingv1.IngressList{Items: []networkingv1.Ingress{ing}})
			kube.lists["vaultwarden/ingresses"] = raw

			l := mtFixtureList(t)
			src, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "vaultwarden"))
			if err != nil {
				t.Fatal(err)
			}
			if !src.ForwardAuth["vaultwarden"] {
				t.Fatalf("list.rules: %s is forward auth, ForwardAuth = %v", mw, src.ForwardAuth)
			}
		})
	}
}

func TestMaintenance_twinSecretCopies_optionalMissingSecretIsSkipped(t *testing.T) {
	kube := mtFixtureKube(t)
	kube.del("tatkovagradina", "secrets", "tatkovagradina-telemetry")
	l := mtFixtureList(t)
	src, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "tatkovagradina"))
	if err != nil {
		t.Fatalf("an optional Secret that is absent must not fail: %v", err)
	}
	if _, ok := src.Secrets["tatkovagradina-telemetry"]; ok {
		t.Fatal("absent Secret in the map")
	}

	kube.del("tatkovagradina", "secrets", "tatkovagradina-auth")
	if _, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "tatkovagradina")); err == nil || !strings.Contains(err.Error(), "tatkovagradina-auth") {
		t.Fatalf("a required Secret that is absent must fail and name it: %v", err)
	}
}

func TestMaintenance_twinGenerated_missingDeploymentFails(t *testing.T) {
	kube := mtFixtureKube(t)
	kube.del("vaultwarden", "deployments", "vaultwarden")
	l := mtFixtureList(t)
	if _, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "vaultwarden")); err == nil {
		t.Fatal("a missing Deployment must fail")
	}
}

func mtContains(xs []string, x string) bool {
	for _, s := range xs {
		if s == x {
			return true
		}
	}
	return false
}
