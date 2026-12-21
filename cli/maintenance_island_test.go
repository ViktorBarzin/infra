package main

import (
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
)

func islandTestParams() mtIslandParams {
	return mtIslandParams{
		Node:           "dell-worker",
		NodeIP:         "192.168.8.20",
		CalicoBlocks:   []string{"10.10.12.0/26", "10.10.40.64/26"},
		PostgresImage:  "ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18@sha256:aa",
		GarageImage:    "docker.io/dxflrs/garage:v2.6.0@sha256:bb",
		ConnectorImage: "cloudflare/cloudflared:2026.12.0",
		StartedAt:      time.Date(2026, 12, 21, 9, 30, 0, 0, time.UTC),
		SofiaTraefik:   "10.0.20.203:443",
	}
}

func islandTestApps() []mtApp {
	return []mtApp{
		{Namespace: "vaultwarden", Deployment: "vaultwarden", Tunnel: "sof", Hosts: []string{"vaultwarden.viktorbarzin.me"}, HostPort: 18081},
		{Namespace: "tatkovagradina", Deployment: "tatkovagradina", Tunnel: "com", Hosts: []string{"tatkovagradina.com", "www.tatkovagradina.com"}, HostPort: 18082},
	}
}

// assertIslandPod checks the placement every island pod shares (island.parts).
func assertIslandPod(t *testing.T, pod corev1.Pod, name string) {
	t.Helper()
	if pod.Name != name || pod.Namespace != mtIslandNamespace {
		t.Fatalf("pod %s/%s, want %s/%s", pod.Namespace, pod.Name, mtIslandNamespace, name)
	}
	s := pod.Spec
	if !s.HostNetwork {
		t.Errorf("%s: hostNetwork false", name)
	}
	if s.NodeSelector["kubernetes.io/hostname"] != "dell-worker" {
		t.Errorf("%s: nodeSelector %v", name, s.NodeSelector)
	}
	if s.PriorityClassName != mtPriorityClass {
		t.Errorf("%s: priorityClassName %q", name, s.PriorityClassName)
	}
	if pod.Labels["app.kubernetes.io/managed-by"] != mtManagedBy {
		t.Errorf("%s: labels %v", name, pod.Labels)
	}
	if s.RestartPolicy != corev1.RestartPolicyAlways {
		t.Errorf("%s: restartPolicy %q", name, s.RestartPolicy)
	}
	want := map[string]bool{mtOpportunisticTaint: false, "node.kubernetes.io/unreachable": false, "node.kubernetes.io/not-ready": false}
	for _, tol := range s.Tolerations {
		if _, ok := want[tol.Key]; !ok {
			continue
		}
		if tol.TolerationSeconds != nil {
			t.Errorf("%s: toleration %s has a time limit", name, tol.Key)
		}
		if tol.Key != mtOpportunisticTaint && tol.Effect != corev1.TaintEffectNoExecute {
			t.Errorf("%s: toleration %s effect %q", name, tol.Key, tol.Effect)
		}
		want[tol.Key] = true
	}
	for k, seen := range want {
		if !seen {
			t.Errorf("%s: no toleration for %s", name, k)
		}
	}
	for _, c := range append(append([]corev1.Container{}, s.InitContainers...), s.Containers...) {
		req, lim := c.Resources.Requests[corev1.ResourceMemory], c.Resources.Limits[corev1.ResourceMemory]
		if lim.IsZero() || req.Cmp(lim) != 0 {
			t.Errorf("%s/%s: memory request %s != limit %s", name, c.Name, req.String(), lim.String())
		}
	}
}

func TestMtIsland_IslandParts_Postgres(t *testing.T) {
	p := islandTestParams()
	cm, pod := mtIslandPostgres(p)
	assertIslandPod(t, pod, "island-postgres")
	if pod.Spec.Containers[0].Image != p.PostgresImage {
		t.Errorf("image %q", pod.Spec.Containers[0].Image)
	}
	mem := pod.Spec.Containers[0].Resources.Limits[corev1.ResourceMemory]
	if mem.String() != "1Gi" {
		t.Errorf("memory %s, want 1Gi", mem.String())
	}
	if pod.Spec.Volumes[0].HostPath == nil || pod.Spec.Volumes[0].HostPath.Path != "/var/lib/state/island/postgres" {
		t.Errorf("data volume %+v", pod.Spec.Volumes[0])
	}
	if len(pod.Spec.InitContainers) != 1 || !strings.Contains(strings.Join(pod.Spec.InitContainers[0].Command, " "), "chown -R 26:26") {
		t.Errorf("init container %+v", pod.Spec.InitContainers)
	}
	cmd := strings.Join(pod.Spec.Containers[0].Command, " ")
	for _, want := range []string{"PG_VERSION", "initdb", "listen_addresses=192.168.8.20,127.0.0.1", "hba_file=/etc/island/pg_hba.conf"} {
		if !strings.Contains(cmd, want) {
			t.Errorf("command lacks %q: %s", want, cmd)
		}
	}
	hba := cm.Data["pg_hba.conf"]
	for _, want := range []string{
		"local all all trust",
		"host all all 10.10.12.0/26 scram-sha-256",
		"host all all 10.10.40.64/26 scram-sha-256",
		"host all all 127.0.0.1/32 scram-sha-256",
	} {
		if !strings.Contains(hba, want) {
			t.Errorf("pg_hba lacks %q:\n%s", want, hba)
		}
	}
	if strings.Contains(hba, "0.0.0.0/0") {
		t.Errorf("pg_hba opens every address:\n%s", hba)
	}
}

func TestMtIsland_IslandParts_Garage(t *testing.T) {
	p := islandTestParams()
	cm, pod := mtIslandGarage(p)
	assertIslandPod(t, pod, "island-garage")
	c := pod.Spec.Containers[0]
	if c.Image != p.GarageImage || strings.Join(c.Args, " ") != "/garage server --single-node" {
		t.Errorf("container %s %v", c.Image, c.Args)
	}
	toml := cm.Data["garage.toml"]
	for _, want := range []string{`api_bind_addr = "192.168.8.20:3900"`, `rpc_bind_addr = "127.0.0.1:3901"`, `api_bind_addr = "127.0.0.1:3903"`, `s3_region = "garage"`, `/var/lib/garage/meta`} {
		if !strings.Contains(toml, want) {
			t.Errorf("garage.toml lacks %q:\n%s", want, toml)
		}
	}
	if strings.Contains(toml, "rpc_secret =") || strings.Contains(toml, "admin_token =") {
		t.Error("garage.toml holds a secret; it must come from env")
	}
	envs := map[string]string{}
	for _, e := range c.Env {
		if e.ValueFrom != nil && e.ValueFrom.SecretKeyRef != nil {
			envs[e.Name] = e.ValueFrom.SecretKeyRef.Name
		}
	}
	if envs["GARAGE_RPC_SECRET"] != "island-garage" || envs["GARAGE_ADMIN_TOKEN"] != "island-garage" {
		t.Errorf("secret env %v", envs)
	}
	sec := mtIslandGarageSecret("aa", "bb")
	if sec.Name != "island-garage" || sec.Namespace != mtIslandNamespace || string(sec.Data["rpc_secret"]) != "aa" {
		t.Errorf("secret %+v", sec)
	}
}

// island.parts: the Garage image is FROM scratch and has no shell, so the
// init that makes and chowns the data directories runs in an image with one.
func TestMtIsland_IslandParts_GarageInitHasShell(t *testing.T) {
	p := islandTestParams()
	_, pod := mtIslandGarage(p)
	if len(pod.Spec.InitContainers) != 1 {
		t.Fatalf("init containers %d", len(pod.Spec.InitContainers))
	}
	init := pod.Spec.InitContainers[0]
	if init.Image == p.GarageImage || init.Image != mtiJobImage {
		t.Errorf("init image %q, want %q (the Garage image has no shell)", init.Image, mtiJobImage)
	}
	if script := strings.Join(init.Command, " "); !strings.Contains(script, "mkdir -p /var/lib/garage/meta /var/lib/garage/data") || !strings.Contains(script, "chown -R 1000:1000") {
		t.Errorf("init command %q", script)
	}
	if pod.Spec.Containers[0].Image != p.GarageImage {
		t.Errorf("garage runs %q", pod.Spec.Containers[0].Image)
	}
}

func TestMtIsland_IslandParts_ProxyCaddyfile(t *testing.T) {
	p := islandTestParams()
	cm, pod, err := mtIslandProxy(p, islandTestApps())
	if err != nil {
		t.Fatal(err)
	}
	assertIslandPod(t, pod, "island-proxy")
	if !strings.HasPrefix(pod.Spec.Containers[0].Image, "docker.io/library/caddy:2@sha256:") {
		t.Errorf("caddy image not digest-pinned: %s", pod.Spec.Containers[0].Image)
	}
	cf := cm.Data["Caddyfile"]
	for _, want := range []string{
		"auto_https disable_redirects",
		"https://traefik.traefik.svc.cluster.local",
		"bind 127.0.0.1",
		"tls internal",
		"@app0 host vaultwarden.viktorbarzin.me",
		"reverse_proxy 192.168.8.20:18081",
		"@app1 host tatkovagradina.com www.tatkovagradina.com",
		"reverse_proxy 192.168.8.20:18082",
		"path /.well-known/maintenance-window",
		`respond "maintenance window open since 2026-12-21T09:30:00Z" 200`,
		"reverse_proxy https://10.0.20.203:443",
		"header_up Host {http.request.host}",
		"tls_insecure_skip_verify",
		"tls_server_name {http.request.host}",
		"dial_timeout 3s",
	} {
		if !strings.Contains(cf, want) {
			t.Errorf("Caddyfile lacks %q:\n%s", want, cf)
		}
	}
	// The window path is answered before the app route, and the Sofia
	// fallback comes last.
	if strings.Index(cf, "maintenance-window") > strings.Index(cf, "reverse_proxy 192.168.8.20:18081") {
		t.Error("window path comes after the app route")
	}
	if strings.LastIndex(cf, "reverse_proxy https://10.0.20.203:443") < strings.LastIndex(cf, "reverse_proxy 192.168.8.20") {
		t.Error("Sofia fallback is not last")
	}
}

func TestMtIsland_IslandParts_ProxyRejectsBadHost(t *testing.T) {
	apps := []mtApp{{Namespace: "a", Deployment: "a", Hosts: []string{"bad host {"}, HostPort: 1}}
	if _, _, err := mtIslandProxy(islandTestParams(), apps); err == nil {
		t.Fatal("a host with spaces or braces must be refused")
	}
}

func TestMtIsland_IslandParts_Connector(t *testing.T) {
	p := islandTestParams()
	tun := mtTunnel{Namespace: "cloudflared", Deployment: "cloudflared", Secret: "cloudflared-tunnel", Key: "TUNNEL_TOKEN", MetricsPort: 14401}
	pod := mtIslandConnector(p, "sof", tun)
	assertIslandPod(t, pod, "island-connector-sof")
	c := pod.Spec.Containers[0]
	if got := strings.Join(c.Command, " "); got != "cloudflared tunnel --no-autoupdate --metrics 127.0.0.1:14401 run" {
		t.Errorf("command %q", got)
	}
	ref := c.Env[0].ValueFrom.SecretKeyRef
	if c.Env[0].Name != "TUNNEL_TOKEN" || ref.Name != "island-connector-sof" || ref.Key != "TUNNEL_TOKEN" {
		t.Errorf("token env %+v", c.Env[0])
	}
	if len(pod.Spec.HostAliases) != 1 || pod.Spec.HostAliases[0].IP != "127.0.0.1" || pod.Spec.HostAliases[0].Hostnames[0] != "traefik.traefik.svc.cluster.local" {
		t.Errorf("hostAliases %+v", pod.Spec.HostAliases)
	}
	if pod.Spec.DNSPolicy != corev1.DNSDefault {
		t.Errorf("dnsPolicy %q: a connector must resolve without Sofia's DNS", pod.Spec.DNSPolicy)
	}
}

func TestMtIsland_ParseCalicoBlocks(t *testing.T) {
	raw := `{"items":[
	 {"spec":{"node":"dell-worker","cidr":"10.10.12.0/26","state":"confirmed"}},
	 {"spec":{"node":"dell-worker","cidr":"fd62::/122","state":"confirmed"}},
	 {"spec":{"node":"k8s-node1","cidr":"10.10.36.128/26","state":"confirmed"}},
	 {"spec":{"node":"dell-worker","cidr":"10.10.40.64/26","state":"confirmed"}}]}`
	got, err := mtParseCalicoBlocks([]byte(raw), "dell-worker")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(got, ",") != "10.10.12.0/26,10.10.40.64/26" {
		t.Fatalf("blocks %v", got)
	}
	if _, err := mtParseCalicoBlocks([]byte(`{"items":[]}`), "dell-worker"); err == nil {
		t.Fatal("no block must be an error: pg_hba would admit nobody")
	}
}
