package main

import "testing"

// In a pod, `homelab fleet` (the fleet manager worker polls `fleet status`
// every 10 minutes) talks to Forgejo and Headscale through their in-cluster
// Services instead of through Traefik's public hosts; elsewhere it keeps the
// public URLs, and the Vault headscale_url stays what Boxes are given.
func TestFleetRealEnvUsesServicesInAPod(t *testing.T) {
	t.Setenv("VAULT_ADDR", "https://vault.example.test")
	kv := newFleetFakeKV()
	kv.set(fleetVaultPrefix+"_boot", map[string]string{"FLEET_ADMIN_TOKEN": "boot"})
	kv.set(fleetVaultPrefix+"_provisioner", map[string]string{"headscale_url": "https://headscale.example.test/", "headscale_api_key": "hk"})

	cases := []struct {
		name, k8sHost, forgejo, profiles, headscale string
	}{
		{"outside a pod", "", "https://forgejo.viktorbarzin.me", "https://forgejo.viktorbarzin.me/ha-fleet/fleet/raw/branch/main/profiles/", "https://headscale.example.test/api/v1"},
		{"in a pod", "10.96.0.1", "http://forgejo.forgejo.svc.cluster.local", "http://forgejo.forgejo.svc.cluster.local/ha-fleet/fleet/raw/branch/main/profiles/", "http://headscale.headscale.svc.cluster.local:8080/api/v1"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			t.Setenv("KUBERNETES_SERVICE_HOST", c.k8sHost)
			e := fleetRealEnv("")
			e.kv = kv
			if e.forgejoURL != c.forgejo {
				t.Errorf("forgejoURL = %q, want %q", e.forgejoURL, c.forgejo)
			}
			if e.profileURL != c.profiles {
				t.Errorf("profileURL = %q, want %q", e.profileURL, c.profiles)
			}
			creds, err := e.creds()
			if err != nil {
				t.Fatal(err)
			}
			if creds.headscaleAPI != c.headscale {
				t.Errorf("headscaleAPI = %q, want %q", creds.headscaleAPI, c.headscale)
			}
		})
	}
}
