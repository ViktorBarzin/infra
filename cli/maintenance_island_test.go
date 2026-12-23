package main

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
)

func islandTestParams() mtIslandParams {
	return mtIslandParams{
		Node:           "dell-worker",
		NodeIP:         "192.168.8.20",
		PodCIDRs:       []string{"10.10.0.0/16"},
		PostgresImage:  "ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18@sha256:aa",
		GarageImage:    "docker.io/dxflrs/garage:v2.6.0@sha256:bb",
		ConnectorImage: "cloudflare/cloudflared:2026.12.0",
		StartedAt:      time.Date(2026, 12, 21, 9, 30, 0, 0, time.UTC),
		SofiaTraefik:   "10.0.20.203:443",
	}
}

// islandTestApps is a moved set as the walk leaves it: Authentik, a
// forward-auth host with anonymous paths and a second Deployment under a
// path, a host split by path, and a user-facing app on the second tunnel.
func islandTestApps() []mtApp {
	route := func(host, path, svc string, port, target int32, auth mtAuth) mtRoute {
		tun := "sof"
		if strings.HasSuffix(host, "tatkovagradina.com") {
			tun = "com"
		}
		return mtRoute{Host: host, Path: path, Tunnel: tun, Auth: auth, Service: svc, ServicePort: port, TargetPort: target}
	}
	return []mtApp{
		{Namespace: "authentik", Deployment: "goauthentik-server", Tier: mtTierIsland,
			Routes: []mtRoute{
				route("authentik.viktorbarzin.me", "/", "goauthentik-server", 80, 9000, mtAuthAnonymous),
				route("authentik.viktorbarzin.me", "/outpost.goauthentik.io", "ak-outpost-authentik-embedded-outpost", 9000, 9000, mtAuthAnonymous),
			},
			Ports: []mtPort{
				{Service: "ak-outpost-authentik-embedded-outpost", Port: 9000, TargetPort: 9000, HostPort: 18100, HTTP: true},
				{Service: "goauthentik-server", Port: 80, TargetPort: 9000, HostPort: 18100, HTTP: true},
				{Service: "goauthentik-server", Port: 443, TargetPort: 9443, HostPort: 18101},
			}},
		{Namespace: "kms", Deployment: "kms", Tier: mtTierUserFacing,
			Routes: []mtRoute{route("kms.viktorbarzin.me", "/", "kms-web-page", 80, 80, mtAuthAnonymous)},
			Ports:  []mtPort{{Service: "kms-web-page", Port: 80, TargetPort: 80, HostPort: 18102, HTTP: true}}},
		{Namespace: "kms", Deployment: "kms-diag", Tier: mtTierUserFacing,
			Routes: []mtRoute{route("kms.viktorbarzin.me", "/diag", "kms-diag", 8080, 8080, mtAuthAnonymous)},
			Ports:  []mtPort{{Service: "kms-diag", Port: 8080, TargetPort: 8080, HostPort: 18103, HTTP: true}}},
		{Namespace: "learn", Deployment: "learn", Tier: mtTierUserFacing,
			Routes: []mtRoute{
				route("pages.viktorbarzin.me", "/", "learn", 80, 3000, mtAuthForward),
				route("pages.viktorbarzin.me", "/assets/", "learn", 80, 3000, mtAuthAnonymous),
				route("pages.viktorbarzin.me", "/prep", "learn", 80, 3000, mtAuthAnonymous),
			},
			Ports: []mtPort{{Service: "learn", Port: 80, TargetPort: 3000, HostPort: 18104, HTTP: true}}},
		{Namespace: "learn", Deployment: "prep-sync", Tier: mtTierInternal,
			Routes: []mtRoute{route("pages.viktorbarzin.me", "/prep/api", "prep-sync", 80, 8080, mtAuthAnonymous)},
			Ports:  []mtPort{{Service: "prep-sync", Port: 80, TargetPort: 8080, HostPort: 18105, HTTP: true}}},
		{Namespace: "stremio", Deployment: "stremio-setup", Tier: mtTierUserFacing,
			Routes: []mtRoute{route("stremio.viktorbarzin.me", "/setup", "stremio-setup", 80, 8080, mtAuthAnonymous)},
			Ports:  []mtPort{{Service: "stremio-setup", Port: 80, TargetPort: 8080, HostPort: 18106, HTTP: true}}},
		{Namespace: "tatkovagradina", Deployment: "tatkovagradina", Tier: mtTierUserFacing,
			Routes: []mtRoute{
				route("tatkovagradina.com", "/", "tatkovagradina", 80, 3000, mtAuthAnonymous),
				route("www.tatkovagradina.com", "/", "tatkovagradina", 80, 3000, mtAuthAnonymous),
			},
			Ports: []mtPort{{Service: "tatkovagradina", Port: 80, TargetPort: 3000, HostPort: 18107, HTTP: true}}},
	}
}

// mtCaddyBlock is the handle block of one moved host in a Caddyfile.
func mtCaddyBlock(t *testing.T, cf, host string) string {
	t.Helper()
	i := strings.Index(cf, " host "+host+"\n")
	if i < 0 {
		t.Fatalf("no matcher for host %s:\n%s", host, cf)
	}
	rest := cf[i:]
	j := strings.Index(rest, "\n\t}\n")
	if j < 0 {
		t.Fatalf("unclosed block for %s", host)
	}
	return rest[:j]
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
	// Authentik alone held 50 connections in Sofia; about 40 Twins with pools join it.
	mem := pod.Spec.Containers[0].Resources.Limits[corev1.ResourceMemory]
	if mem.String() != "2Gi" {
		t.Errorf("memory %s, want 2Gi", mem.String())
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
		"host all all 10.10.0.0/16 scram-sha-256",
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
		"host authentik.viktorbarzin.me kms.viktorbarzin.me pages.viktorbarzin.me stremio.viktorbarzin.me tatkovagradina.com www.tatkovagradina.com\n",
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
	// The window path is answered before the app routes, and the Sofia
	// fallback comes after them.
	if strings.Index(cf, "maintenance-window") > strings.Index(cf, "reverse_proxy 192.168.8.20:") {
		t.Error("window path comes after the app routes")
	}
	if strings.Index(cf, "reverse_proxy https://10.0.20.203:443") < strings.LastIndex(cf, "\thandle @h") {
		t.Error("Sofia fallback is not after the app hosts")
	}
	// tatkovagradina.com and its www host both reach the shop.
	for _, h := range []string{"tatkovagradina.com", "www.tatkovagradina.com"} {
		if !strings.Contains(mtCaddyBlock(t, cf, h), "reverse_proxy 192.168.8.20:18107") {
			t.Errorf("%s does not reach the shop's hostPort", h)
		}
	}
}

// island.forward-auth: a forward-auth path strips client X-Authentik-*
// headers first, sends the outpost path to the Authentik Twin, asks the
// outpost's Caddy endpoint and copies its headers. An anonymous path of the
// same host gets no forward_auth.
func TestMtIsland_IslandForwardAuth_Caddyfile(t *testing.T) {
	cf, err := mtCaddyfile(islandTestParams(), islandTestApps())
	if err != nil {
		t.Fatal(err)
	}
	pages := mtCaddyBlock(t, cf, "pages.viktorbarzin.me")
	strip := strings.Index(pages, "request_header -X-Authentik-*")
	outpost := strings.Index(pages, "handle /outpost.goauthentik.io/* {\n\t\t\treverse_proxy 192.168.8.20:18100\n")
	fwd := strings.Index(pages, "forward_auth 192.168.8.20:18100 {\n\t\t\t\turi /outpost.goauthentik.io/auth/caddy\n")
	if strip < 0 || outpost < 0 || fwd < 0 || !(strip < outpost && outpost < fwd) {
		t.Fatalf("strip %d, outpost %d, forward_auth %d in:\n%s", strip, outpost, fwd, pages)
	}
	if !strings.Contains(pages, "copy_headers "+strings.Join(mtAuthentikHeaders, " ")) {
		t.Errorf("copy_headers missing:\n%s", pages)
	}
	// forward_auth sits inside the "/" handle, not the outer one: Caddy runs
	// forward_auth before request_header at one level.
	root := pages[strings.Index(pages, "\t\thandle {\n"):]
	if !strings.Contains(root, "forward_auth") {
		t.Errorf("the / handle has no forward_auth:\n%s", pages)
	}
	assets := pages[strings.Index(pages, "\t\thandle /assets/* {"):]
	assets = assets[:strings.Index(assets, "\t\t}\n")]
	if strings.Contains(assets, "forward_auth") || !strings.Contains(assets, "reverse_proxy 192.168.8.20:18104") {
		t.Errorf("/assets/ is anonymous in Sofia:\n%s", assets)
	}
	// Every moved host strips the headers; a host with no forward-auth
	// route gets no outpost route.
	kms := mtCaddyBlock(t, cf, "kms.viktorbarzin.me")
	if !strings.Contains(kms, "request_header -X-Authentik-*") || strings.Contains(kms, "outpost") || strings.Contains(kms, "forward_auth") {
		t.Errorf("kms block:\n%s", kms)
	}
}

// island.forward-auth: with no Authentik Twin in the set, a forward-auth
// host cannot be served, and check and start say so.
func TestMtIsland_IslandForwardAuth_RefusesWithoutAuthentik(t *testing.T) {
	apps := islandTestApps()[1:]
	if _, err := mtCaddyfile(islandTestParams(), apps); err == nil || !strings.Contains(err.Error(), "pages.viktorbarzin.me path / uses Authentik forward auth") {
		t.Fatalf("err = %v", err)
	}
	got := mtIslandBlockers(mtPrecision{NodeIP: "192.168.8.20", UnlistedProbe: "https://homepage.viktorbarzin.me/"}, apps)
	if len(got) != 1 || got[0].App != mtWindowScope || !strings.Contains(got[0].Reason, "learn/learn: host pages.viktorbarzin.me") {
		t.Fatalf("blockers %+v", got)
	}
}

// island.path-routing: a host served by several Deployments routes by path,
// longest first, as a string prefix the way Traefik's PathPrefix does.
func TestMtIsland_IslandPathRouting_LongestFirst(t *testing.T) {
	cf, err := mtCaddyfile(islandTestParams(), islandTestApps())
	if err != nil {
		t.Fatal(err)
	}
	kms := mtCaddyBlock(t, cf, "kms.viktorbarzin.me")
	diag, root := strings.Index(kms, "handle /diag* {\n\t\t\treverse_proxy 192.168.8.20:18103\n"), strings.Index(kms, "handle {\n\t\t\treverse_proxy 192.168.8.20:18102\n")
	if diag < 0 || root < 0 || diag > root {
		t.Fatalf("kms routes /diag at %d and / at %d:\n%s", diag, root, kms)
	}
	pages := mtCaddyBlock(t, cf, "pages.viktorbarzin.me")
	order := []string{"handle /outpost.goauthentik.io/*", "handle /prep/api* {\n\t\t\treverse_proxy 192.168.8.20:18105", "handle /assets/*", "handle /prep* {\n\t\t\treverse_proxy 192.168.8.20:18104", "handle {"}
	at := -1
	for _, o := range order {
		i := strings.Index(pages, o)
		if i <= at {
			t.Fatalf("%q is out of order (at %d, after %d):\n%s", o, i, at, pages)
		}
		at = i
	}
	if !strings.Contains(mtCaddyBlock(t, cf, "stremio.viktorbarzin.me"), "handle /setup* {\n\t\t\treverse_proxy 192.168.8.20:18106") {
		t.Errorf("stremio /setup does not reach stremio-setup:\n%s", cf)
	}
}

// island.path-routing: a host with no "/" route answers 404 for every other
// path instead of falling through to Sofia.
func TestMtIsland_IslandPathRouting_NoRootIs404(t *testing.T) {
	cf, err := mtCaddyfile(islandTestParams(), islandTestApps())
	if err != nil {
		t.Fatal(err)
	}
	if b := mtCaddyBlock(t, cf, "stremio.viktorbarzin.me"); !strings.HasSuffix(b, "\t\thandle {\n\t\t\trespond 404\n\t\t}") {
		t.Fatalf("stremio block:\n%s", b)
	}
	if b := mtCaddyBlock(t, cf, "kms.viktorbarzin.me"); strings.Contains(b, "respond 404") {
		t.Fatalf("kms has a / route:\n%s", b)
	}
}

// move.partial-host: a host whose Deployments partly stay still moves, and
// island-proxy answers 503 on the staying paths, ahead of the moved app's
// prefix that would catch them. Live: learn moves with pages "/", while
// pages-publish (/_state/) and prep-sync (/prep/api, on NFS) stay.
func TestMtIsland_MovePartialHost_ClosedPathsAnswer503(t *testing.T) {
	closed := func(host, path, svc string) mtRoute {
		return mtRoute{Host: host, Path: path, Tunnel: "sof", Auth: mtAuthAnonymous, Service: svc, ServicePort: 80, TargetPort: 8080}
	}
	var apps []mtApp
	for _, a := range islandTestApps() {
		switch a.key() {
		case "learn/prep-sync":
			continue // stays in Sofia
		case "learn/learn":
			a.Closed = []mtRoute{closed("pages.viktorbarzin.me", "/_state/", "pages-publish"), closed("pages.viktorbarzin.me", "/prep/api", "prep-sync"),
				{Host: "pages.viktorbarzin.me", Path: "/untunnelled", Service: "x", ServicePort: 80}}
		case "stremio/stremio-setup":
			a.Closed = []mtRoute{closed("stremio.viktorbarzin.me", "", "stremio")}
		}
		apps = append(apps, a)
	}
	cf, err := mtCaddyfile(islandTestParams(), apps)
	if err != nil {
		t.Fatal(err)
	}
	pages := mtCaddyBlock(t, cf, "pages.viktorbarzin.me")
	order := []string{"handle /prep/api* {\n\t\t\trespond 503\n\t\t}\n", "handle /_state/* {\n\t\t\trespond 503\n\t\t}\n", "handle /prep* {\n\t\t\treverse_proxy 192.168.8.20:18104", "handle {"}
	at := -1
	for _, o := range order {
		i := strings.Index(pages, o)
		if i <= at {
			t.Fatalf("move.partial-host: %q is out of order (at %d, after %d):\n%s", o, i, at, pages)
		}
		at = i
	}
	if strings.Contains(pages, "untunnelled") {
		t.Errorf("move.partial-host: a staying path outside every tunnel got a handle:\n%s", pages)
	}
	// A staying "/" closes the host's root: 503, not the 404 of a host
	// with no root at all.
	if b := mtCaddyBlock(t, cf, "stremio.viktorbarzin.me"); !strings.HasSuffix(b, "\t\thandle {\n\t\t\trespond 503\n\t\t}") || strings.Contains(b, "respond 404") {
		t.Errorf("move.partial-host: stremio's staying / is not 503:\n%s", b)
	}

	// Two moved apps on one host carry the same Closed routes: one handle.
	// A path a moved app serves is never closed.
	apps = islandTestApps()
	for i, a := range apps {
		if a.Namespace == "learn" {
			apps[i].Closed = []mtRoute{closed("pages.viktorbarzin.me", "/_state/", "pages-publish"), closed("pages.viktorbarzin.me", "/prep/api", "prep-sync")}
		}
	}
	cf, err = mtCaddyfile(islandTestParams(), apps)
	if err != nil {
		t.Fatal(err)
	}
	pages = mtCaddyBlock(t, cf, "pages.viktorbarzin.me")
	if n := strings.Count(pages, "handle /_state/*"); n != 1 {
		t.Errorf("move.partial-host: /_state/ has %d handles:\n%s", n, pages)
	}
	if !strings.Contains(pages, "handle /prep/api* {\n\t\t\treverse_proxy 192.168.8.20:18105") || strings.Count(pages, "respond 503") != 1 {
		t.Errorf("move.partial-host: a moved path was closed:\n%s", pages)
	}

	// A staying path is written into the Caddyfile too, so it passes the
	// same path check.
	for i, a := range apps {
		if a.Namespace == "learn" {
			apps[i].Closed = []mtRoute{closed("pages.viktorbarzin.me", "/a b", "pages-publish")}
		}
	}
	if _, err := mtCaddyfile(islandTestParams(), apps); err == nil || !strings.Contains(err.Error(), `"/a b"`) {
		t.Errorf("move.partial-host: bad staying path: err = %v", err)
	}
}

// move.sibling-names: island-proxy listens on the node IP on each moved
// Service port, plain HTTP, and routes each Service name form to the
// hostPort. A Service port the Precision already uses is refused.
func TestMtIsland_MoveSiblingNames_Listeners(t *testing.T) {
	cf, err := mtCaddyfile(islandTestParams(), islandTestApps())
	if err != nil {
		t.Fatal(err)
	}
	site := cf[strings.Index(cf, "\nhttp://:8080 {"):]
	site = site[:strings.Index(site, "\n}\n")]
	for _, want := range []string{
		"\tbind 192.168.8.20\n",
		"host kms-diag kms-diag.kms kms-diag.kms.svc kms-diag.kms.svc.cluster.local\n",
		"reverse_proxy 192.168.8.20:18103",
		"\thandle {\n\t\trespond 502\n\t}",
	} {
		if !strings.Contains(site, want) {
			t.Errorf("listener 8080 lacks %q:\n%s", want, site)
		}
	}
	if !strings.Contains(cf, "\nhttp://:80 {\n\tbind 192.168.8.20\n") || !strings.Contains(cf, "host learn learn.learn learn.learn.svc learn.learn.svc.cluster.local\n") {
		t.Errorf("no port 80 listener for learn:\n%s", cf)
	}
	// Port 443 gets no listener: Caddy refuses plain HTTP on 443, and a
	// caller of port 443 speaks TLS.
	if strings.Contains(cf, "http://:443") {
		t.Errorf("a 443 listener:\n%s", cf)
	}

	// A bare Service name two namespaces share on one port gets only the
	// qualified forms.
	apps := append(islandTestApps(), mtApp{Namespace: "other", Deployment: "x", Ports: []mtPort{{Service: "learn", Port: 80, TargetPort: 80, HostPort: 18110}}})
	cf, err = mtCaddyfile(islandTestParams(), apps)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(cf, "host learn learn.learn") || !strings.Contains(cf, "host learn.learn learn.learn.svc") || !strings.Contains(cf, "host learn.other learn.other.svc") {
		t.Errorf("shared bare name:\n%s", cf)
	}

	for _, port := range []int32{5432, 6379, 9100, 14401, 18100} {
		apps := append(islandTestApps(), mtApp{Namespace: "db", Deployment: "db", Ports: []mtPort{{Service: "db", Port: port, TargetPort: 5000, HostPort: 18120, HTTP: true}}})
		if _, err := mtCaddyfile(islandTestParams(), apps); err == nil || !strings.Contains(err.Error(), fmt.Sprintf("Service db port %d", port)) {
			t.Errorf("port %d: err = %v", port, err)
		}
	}
	// A port that is not HTTP on a taken port gets no listener and no
	// blocker: a sibling calling it over another protocol stays.
	apps = append(islandTestApps(), mtApp{Namespace: "orders", Deployment: "cache", Ports: []mtPort{{Service: "cache", Port: 6379, TargetPort: 6379, HostPort: 18120}}})
	cf, err = mtCaddyfile(islandTestParams(), apps)
	if err != nil || strings.Contains(cf, "http://:6379") {
		t.Errorf("redis port: err %v\n%s", err, cf)
	}
}

// move.sibling-names, island.forward-auth: a sibling listener binds the
// node IP, which the LAN reaches, and dials the Twin from the node IP,
// which the Twin's NetworkPolicy admits. So it answers only the Precision's
// pods and the node itself, and it strips X-Authentik-* like the host
// sites do. Otherwise a LAN client sending Host: learn.learn and a forged
// X-Authentik-Username would reach a forward-auth app as anyone.
func TestMtIsland_MoveSiblingNames_ListenersOnlyAnswerIslandPods(t *testing.T) {
	cf, err := mtCaddyfile(islandTestParams(), islandTestApps())
	if err != nil {
		t.Fatal(err)
	}
	site := cf[strings.Index(cf, "\nhttp://:80 {"):]
	site = site[:strings.Index(site, "\n}\n")]
	for _, want := range []string{
		"\t@outside not remote_ip 10.10.0.0/16 192.168.8.20/32\n",
		"\thandle @outside {\n\t\trespond 403\n\t}\n",
		"\trequest_header -X-Authentik-*\n",
	} {
		if !strings.Contains(site, want) {
			t.Errorf("listener 80 lacks %q:\n%s", want, site)
		}
	}
	if strings.Index(site, "handle @outside") > strings.Index(site, "handle @s0") {
		t.Errorf("the 403 comes after a route:\n%s", site)
	}
	// With no pod pool every Twin would get 403, so the listeners are
	// refused instead of written.
	p := islandTestParams()
	p.PodCIDRs = nil
	if _, err := mtCaddyfile(p, islandTestApps()); err == nil || !strings.Contains(err.Error(), "Calico IPv4 pool") {
		t.Errorf("no pool: err = %v", err)
	}
}

// A path is written into the Caddyfile, so anything but a plain path is
// refused, as is a host with spaces or braces.
func TestMtIsland_IslandParts_ProxyRejectsBadPath(t *testing.T) {
	for _, r := range []mtRoute{
		{Host: "a.viktorbarzin.me", Path: "/x {\n\trespond 200\n}", Tunnel: "sof", Service: "a", ServicePort: 80},
		{Host: "a.viktorbarzin.me", Path: "/a b", Tunnel: "sof", Service: "a", ServicePort: 80},
		{Host: "bad host {", Path: "/", Tunnel: "sof", Service: "a", ServicePort: 80},
	} {
		apps := []mtApp{{Namespace: "a", Deployment: "a", Routes: []mtRoute{r}, Ports: []mtPort{{Service: "a", Port: 80, TargetPort: 80, HostPort: 18100}}}}
		if _, _, err := mtIslandProxy(islandTestParams(), apps); err == nil {
			t.Errorf("route %+v was accepted", r)
		}
	}
	// A route whose Service port has no hostPort cannot be served.
	apps := []mtApp{{Namespace: "a", Deployment: "a", Routes: []mtRoute{{Host: "a.viktorbarzin.me", Path: "/", Tunnel: "sof", Service: "a", ServicePort: 80}}}}
	if _, _, err := mtIslandProxy(islandTestParams(), apps); err == nil || !strings.Contains(err.Error(), "has no hostPort") {
		t.Errorf("err = %v", err)
	}
}

// The unlisted probe proves the Sofia fallback, so its host must stay.
func TestMtIsland_IslandParts_RefusesMovedProbeHost(t *testing.T) {
	got := mtIslandBlockers(mtPrecision{NodeIP: "192.168.8.20", UnlistedProbe: "https://pages.viktorbarzin.me/assets/page.css"}, islandTestApps())
	if len(got) != 1 || got[0].App != mtWindowScope || !strings.Contains(got[0].Reason, "pages.viktorbarzin.me, which learn/learn moves") {
		t.Fatalf("blockers %+v", got)
	}
}

// island.redis-empty: island-redis starts empty and stays empty: no data
// volume, no snapshot, no append-only file, bound to the node IP, with
// Sofia's ACL users from Secret island-redis.
func TestMtIsland_IslandRedisEmpty_PodSpec(t *testing.T) {
	p := islandTestParams()
	p.RedisImage = "docker.io/library/redis:8.12.1-alpine"
	pod := mtIslandRedis(p)
	assertIslandPod(t, pod, "island-redis")
	c := pod.Spec.Containers[0]
	if c.Image != p.RedisImage {
		t.Errorf("image %q", c.Image)
	}
	cmd := strings.Join(c.Command, " ")
	for _, want := range []string{"redis-server --bind 192.168.8.20 --port 6379", `--save  --appendonly no`, "--aclfile /etc/island-redis/users.acl"} {
		if !strings.Contains(cmd, want) {
			t.Errorf("command %q lacks %q", cmd, want)
		}
	}
	if len(pod.Spec.Volumes) != 1 || pod.Spec.Volumes[0].Secret == nil || pod.Spec.Volumes[0].Secret.SecretName != "island-redis" {
		t.Errorf("volumes %+v: want only the ACL Secret", pod.Spec.Volumes)
	}
	if len(c.VolumeMounts) != 1 || !c.VolumeMounts[0].ReadOnly || c.VolumeMounts[0].MountPath != "/etc/island-redis" {
		t.Errorf("mounts %+v", c.VolumeMounts)
	}
	if got := strings.Join(c.ReadinessProbe.Exec.Command, " "); got != "redis-cli -h 192.168.8.20 ping" {
		t.Errorf("readiness %q", got)
	}
	if _, err := mtIslandRedisSecret([]byte("user netbox on #00 ~* +@all\n")); err == nil {
		t.Error("an ACL file with no default user must be refused")
	}
	if _, err := mtIslandRedisSecret([]byte("\n")); err == nil {
		t.Error("an empty ACL file must be refused")
	}
	sec, err := mtIslandRedisSecret([]byte("user default on nopass ~* &* +@all\n"))
	if err != nil || sec.Name != "island-redis" || sec.Namespace != mtIslandNamespace || len(sec.Data["users.acl"]) == 0 {
		t.Errorf("secret %+v err %v", sec.ObjectMeta, err)
	}
}

// island.services, twin.names: island-postgres answers Authentik's
// pgbouncer port 6432 on the node IP and forwards it to its own 5432.
func TestMtIsland_IslandServices_PostgresForwarder(t *testing.T) {
	_, pod := mtIslandPostgres(islandTestParams())
	if len(pod.Spec.Containers) != 2 {
		t.Fatalf("containers %d, want postgres and forwarder", len(pod.Spec.Containers))
	}
	pg, fw := pod.Spec.Containers[0], pod.Spec.Containers[1]
	if !strings.Contains(strings.Join(pg.Command, " "), "-c max_connections=300") {
		t.Errorf("postgres command lacks max_connections=300: %v", pg.Command)
	}
	if fw.Name != "forwarder" || fw.Image != mtiJobImage {
		t.Errorf("forwarder %s %s", fw.Name, fw.Image)
	}
	if got := strings.Join(fw.Command[len(fw.Command)-3:], " "); fw.Command[0] != "python3" || got != "192.168.8.20 6432 5432" {
		t.Errorf("forwarder argv %q", fw.Command)
	}
	if !strings.Contains(fw.Command[2], `asyncio.open_connection("127.0.0.1", DIAL)`) {
		t.Errorf("forwarder does not dial loopback:\n%s", fw.Command[2])
	}
	if h := fw.ReadinessProbe.TCPSocket; h == nil || h.Host != "192.168.8.20" || h.Port.IntValue() != 6432 {
		t.Errorf("forwarder readiness %+v", fw.ReadinessProbe)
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

// move.sibling-names, island.parts: the sibling listeners and pg_hba admit
// the Calico IPv4 pod pool, not the node's blocks at one moment. Calico
// claims another /26 for the Precision once about 60 pods run there, and
// a Twin started in that block would get 403 and a pg_hba refusal while
// it reports Ready. A disabled pool, an IPv6 pool and a pool not for
// workloads are left out.
func TestMtIsland_MoveSiblingNames_ParsePodPools(t *testing.T) {
	raw := `{"items":[
	 {"metadata":{"name":"default-ipv4-ippool"},"spec":{"cidr":"10.10.0.0/16","blockSize":26,"allowedUses":["Workload","Tunnel"]}},
	 {"metadata":{"name":"default-ipv6-ippool"},"spec":{"cidr":"fd62:f088:7d06:100::/56","blockSize":122}},
	 {"metadata":{"name":"old"},"spec":{"cidr":"10.20.0.0/16","disabled":true}},
	 {"metadata":{"name":"lb"},"spec":{"cidr":"10.30.0.0/24","allowedUses":["LoadBalancer"]}},
	 {"metadata":{"name":"extra"},"spec":{"cidr":"10.11.0.0/16"}}]}`
	got, err := mtParsePodPools([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(got, ",") != "10.10.0.0/16,10.11.0.0/16" {
		t.Fatalf("pools %v", got)
	}
	if _, err := mtParsePodPools([]byte(`{"items":[]}`)); err == nil {
		t.Fatal("no pool must be an error: pg_hba would admit nobody")
	}
}

// island.forward-auth: a moved host keeps the auth it has in Sofia. A
// basic-auth route gets Caddy basic_auth with the users of its Sofia
// Secret, read from Secret island-proxy-auth so no hash sits in the
// ConfigMap.
func TestMtIsland_IslandForwardAuth_BasicAuth(t *testing.T) {
	apps := append(islandTestApps(), mtApp{Namespace: "owntracks", Deployment: "owntracks", Tier: mtTierUserFacing,
		Routes: []mtRoute{{Host: "owntracks.viktorbarzin.me", Path: "/", Tunnel: "sof", Auth: mtAuthBasic, BasicAuthSecret: "owntracks/basic-auth-secret",
			Service: "owntracks", ServicePort: 80, TargetPort: 8083}},
		Ports: []mtPort{{Service: "owntracks", Port: 80, TargetPort: 8083, HostPort: 18111, HTTP: true}}})
	cm, pod, err := mtIslandProxy(islandTestParams(), apps)
	if err != nil {
		t.Fatal(err)
	}
	block := mtCaddyBlock(t, cm.Data["Caddyfile"], "owntracks.viktorbarzin.me")
	if !strings.Contains(block, "\t\thandle {\n\t\t\tbasic_auth {\n\t\t\t\timport /etc/island-auth/owntracks.basic-auth-secret\n\t\t\t}\n\t\t\treverse_proxy 192.168.8.20:18111\n") {
		t.Errorf("owntracks block:\n%s", block)
	}
	if strings.Contains(mtCaddyBlock(t, cm.Data["Caddyfile"], "kms.viktorbarzin.me"), "basic_auth") {
		t.Error("kms got basic_auth")
	}
	if got := mtIslandBasicAuthSecrets(apps); !slices.Equal(got, []string{"owntracks/basic-auth-secret"}) {
		t.Errorf("secrets %v", got)
	}
	var mounted bool
	for _, v := range pod.Spec.Volumes {
		if v.Secret != nil && v.Secret.SecretName == mtIslandProxyAuth {
			for _, m := range pod.Spec.Containers[0].VolumeMounts {
				mounted = mounted || (m.Name == v.Name && m.MountPath == mtIslandAuthDir && m.ReadOnly)
			}
		}
	}
	if !mounted {
		t.Errorf("proxy pod does not mount %s at %s: %+v", mtIslandProxyAuth, mtIslandAuthDir, pod.Spec)
	}

	// A basic-auth route without its Secret cannot be served.
	apps[len(apps)-1].Routes[0].BasicAuthSecret = ""
	if _, _, err := mtIslandProxy(islandTestParams(), apps); err == nil || !strings.Contains(err.Error(), "owntracks.viktorbarzin.me path / uses basic auth") {
		t.Errorf("err = %v", err)
	}
}

// island.forward-auth: auth island-proxy cannot reproduce refuses the window
// rather than serve the host open.
func TestMtIsland_IslandForwardAuth_RefusesOtherAuth(t *testing.T) {
	for _, auth := range []mtAuth{mtAuthIPAllowList, mtAuthForwardPublic} {
		apps := append(islandTestApps(), mtApp{Namespace: "lan", Deployment: "lan",
			Routes: []mtRoute{{Host: "lan.viktorbarzin.me", Path: "/", Tunnel: "sof", Auth: auth, Service: "lan", ServicePort: 80, TargetPort: 80}},
			Ports:  []mtPort{{Service: "lan", Port: 80, TargetPort: 80, HostPort: 18111, HTTP: true}}})
		got := mtIslandBlockers(mtPrecision{NodeIP: "192.168.8.20", UnlistedProbe: "https://homepage.viktorbarzin.me/"}, apps)
		if len(got) != 1 || !strings.Contains(got[0].Reason, fmt.Sprintf("lan/lan: host lan.viktorbarzin.me path / uses %s", auth)) {
			t.Errorf("%s: blockers %+v", auth, got)
		}
	}
}

// island.forward-auth: Secret island-proxy-auth holds each Sofia basic-auth
// Secret's users as Caddy reads them, "<user> <bcrypt hash>". Traefik reads
// every key of the Secret; a hash Caddy cannot check is refused.
func TestMtIsland_IslandForwardAuth_ProxyAuthSecret(t *testing.T) {
	const h1 = "$2a$10$fakefakefakefakefakefuOq0Wq7Jm3iX8tZ8iN0vQ1eYyq3n5Y2"
	const h2 = "$2y$05$fakefakefakefakefakefuQ0n3sVn7mK2rjc0Gdp4h3z6S9b8z1"
	sofia := map[string]corev1.Secret{
		"owntracks/basic-auth-secret": {Data: map[string][]byte{"auth": []byte("alice:" + h1 + "\nbob:" + h2 + "\n")}},
		"frigate/users":               {Data: map[string][]byte{"users": []byte("carol:" + h2)}},
	}
	sec, err := mtIslandProxyAuthSecret(sofia)
	if err != nil {
		t.Fatal(err)
	}
	if sec.Name != mtIslandProxyAuth || sec.Namespace != mtIslandNamespace {
		t.Errorf("secret %s/%s", sec.Namespace, sec.Name)
	}
	want := map[string]string{
		"owntracks.basic-auth-secret": "alice " + h1 + "\nbob " + h2 + "\n",
		"frigate.users":               "carol " + h2 + "\n",
	}
	if len(sec.StringData)+len(sec.Data) != len(want) {
		t.Errorf("keys %v", sec.Data)
	}
	for k, v := range want {
		if string(sec.Data[k]) != v {
			t.Errorf("%s = %q, want %q", k, sec.Data[k], v)
		}
	}
	for name, bad := range map[string]corev1.Secret{
		"apr1":       {Data: map[string][]byte{"users": []byte("alice:$apr1$fake$fakefakefakefakefake")}},
		"empty":      {Data: map[string][]byte{"users": []byte("\n")}},
		"typed":      {Type: corev1.SecretTypeBasicAuth, Data: map[string][]byte{"username": []byte("alice"), "password": []byte("fake")}},
		"space user": {Data: map[string][]byte{"users": []byte("al ice:" + h1)}},
	} {
		if _, err := mtIslandProxyAuthSecret(map[string]corev1.Secret{"x/y": bad}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// No basic-auth route: an empty Secret, so the pod spec never changes.
	if sec, err := mtIslandProxyAuthSecret(nil); err != nil || len(sec.Data) != 0 || sec.Name != mtIslandProxyAuth {
		t.Errorf("empty: %+v %v", sec, err)
	}
}
