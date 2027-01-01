package main

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Tests for the list file. Names carry the spec 005 ID list.excludes.

const mtGoodList = `marker:
  vault_path: secret/maintenance
  kv_namespace_title: maintenance-marker
  kv_key: active
  cloudflare_account_id: acct
precision:
  node: dell-worker
  node_ip: 192.168.8.20
  ssh: wizard@192.168.8.20
  ha_url: https://ha.example
  ha_instance: london
  plug_entity: ""
  resolvers: [1.1.1.1]
tunnels:
  sof:
    namespace: cloudflared
    deployment: cloudflared
    secret: cloudflared-tunnel
    key: TUNNEL_TOKEN
    metrics_port: 14401
    domains: [example.org]
exclude:
  - namespace: kube-system
    reason: platform
  - namespace: shop
    deployment: listmonk
    reason: needs Sofia
absent:
  shared:
    - mail.example.org
    - ns:mailserver
    - loki.monitoring
    - 10.96.0.10
  namespaces:
    shop:
      - nextcloud.example.org
`

func TestMaintenance_listExcludes_parsesGoodList(t *testing.T) {
	l, err := parseMtList([]byte(mtGoodList))
	if err != nil {
		t.Fatalf("list.excludes: %v", err)
	}
	if len(l.Exclude) != 2 || l.Exclude[1].Namespace != "shop" || l.Exclude[1].Deployment != "listmonk" || l.Exclude[1].Reason != "needs Sofia" {
		t.Fatalf("list.excludes: exclude = %+v", l.Exclude)
	}
	if len(l.Absent.Shared) != 4 || l.Absent.Namespaces["shop"][0] != "nextcloud.example.org" {
		t.Fatalf("list.excludes: absent = %+v", l.Absent)
	}
	if l.Tunnels["sof"].Domains[0] != "example.org" {
		t.Fatalf("list.excludes: parsed %+v", l)
	}
	if l.Tunnels["sof"].MetricsPort != 14401 || l.Precision.Resolvers[0] != "1.1.1.1" {
		t.Fatalf("list.excludes: parsed %+v", l)
	}
}

func TestMaintenance_listExcludes_refusesBadEntries(t *testing.T) {
	cases := []struct{ name, from, to, want string }{
		{"unknown key", "    reason: platform\n", "    reason: platform\n    colour: red\n", "colour"},
		{"exclude without namespace", "  - namespace: kube-system\n", "  - namespace: \"\"\n", "namespace"},
		{"exclude without reason", "    reason: platform\n", "    reason: \"\"\n", "reason"},
		{"tunnel without domains", "    domains: [example.org]\n", "    domains: []\n", "domains"},
		{"tunnel domain not a host", "domains: [example.org]", "domains: [\"Example Org\"]", "domain"},
		{"absent name with a scheme", "    - mail.example.org\n", "    - https://mail.example.org\n", "https://mail.example.org"},
		{"absent name in capitals", "    - loki.monitoring\n", "    - Loki.Monitoring\n", "Loki.Monitoring"},
		{"absent ns: without a name", "    - ns:mailserver\n", "    - \"ns:\"\n", "ns:"},
		{"absent namespace key", "    shop:\n", "    Shop:\n", "Shop"},
		{"no marker vault path", "vault_path: secret/maintenance", "vault_path: \"\"", "vault_path"},
		{"no kv title", "kv_namespace_title: maintenance-marker", "kv_namespace_title: \"\"", "kv_namespace_title"},
		{"no node", "  node: dell-worker\n", "  node: \"\"\n", "node"},
		{"bad node ip", "node_ip: 192.168.8.20", "node_ip: nope", "node_ip"},
		{"no resolvers", "resolvers: [1.1.1.1]", "resolvers: []", "resolvers"},
		{"no ha url", "ha_url: https://ha.example", "ha_url: \"\"", "ha_url"},
		{"no ssh", "ssh: wizard@192.168.8.20", "ssh: \"\"", "ssh"},
		{"tunnel without key", "    key: TUNNEL_TOKEN\n", "    key: \"\"\n", "key"},
		{"low metrics port", "metrics_port: 14401", "metrics_port: 80", "metrics_port"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			raw := strings.Replace(mtGoodList, c.from, c.to, 1)
			if raw == mtGoodList {
				t.Fatalf("test edit %q did not apply", c.from)
			}
			_, err := parseMtList([]byte(raw))
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("list.excludes: err = %v, want it to name %q", err, c.want)
			}
		})
	}
}

func TestMaintenance_listExcludes_refusesDuplicates(t *testing.T) {
	dupNS := strings.Replace(mtGoodList, "absent:\n", "  - namespace: kube-system\n    reason: again\nabsent:\n", 1)
	if _, err := parseMtList([]byte(dupNS)); err == nil || !strings.Contains(err.Error(), "kube-system is excluded twice") {
		t.Fatalf("list.excludes: duplicate namespace accepted: %v", err)
	}
	dupDeploy := strings.Replace(mtGoodList, "absent:\n", "  - namespace: shop\n    deployment: listmonk\n    reason: again\nabsent:\n", 1)
	if _, err := parseMtList([]byte(dupDeploy)); err == nil || !strings.Contains(err.Error(), "shop/listmonk is excluded twice") {
		t.Fatalf("list.excludes: duplicate Deployment accepted: %v", err)
	}
	dupMetrics := strings.Replace(mtGoodList, "exclude:\n", `  com:
    namespace: c
    deployment: cloudflared
    secret: s
    key: TUNNEL_TOKEN
    metrics_port: 14401
    domains: [example.com]
exclude:
`, 1)
	if _, err := parseMtList([]byte(dupMetrics)); err == nil || !strings.Contains(err.Error(), "metrics_port") {
		t.Fatalf("list.excludes: duplicate metrics_port accepted: %v", err)
	}
}

// list.excludes: the list must not name the apps that move. An old list with
// an apps section gets a message that says what changed.
func TestMaintenance_listExcludes_oldAppsSectionIsRefused(t *testing.T) {
	raw := mtGoodList + "apps:\n  - namespace: a\n    deployment: a\n"
	_, err := parseMtList([]byte(raw))
	if err == nil || !strings.Contains(err.Error(), "apps is gone (ADR-0055)") {
		t.Fatalf("list.excludes: err = %v", err)
	}
}

// list.excludes: the committed list parses, excludes the platform with
// reasons and names no app that moves.
func TestMaintenance_listExcludes_realFileParses(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", mtListFile))
	if err != nil {
		t.Fatal(err)
	}
	l, err := parseMtList(raw)
	if err != nil {
		t.Fatalf("list.excludes: %v", err)
	}
	reasons := map[string]string{}
	for _, e := range l.Exclude {
		if e.Deployment == "" {
			reasons[e.Namespace] = e.Reason
		}
	}
	for _, ns := range []string{"kube-system", "dbaas", "redis", "monitoring", "traefik", "vault", "cloudflared", "tang"} {
		if reasons[ns] != "platform" {
			t.Errorf("list.excludes: namespace %s reason %q, want platform", ns, reasons[ns])
		}
	}
	for _, ns := range []string{"vaultwarden", "tatkovagradina", "learn", "stremio"} {
		if _, ok := reasons[ns]; ok {
			t.Errorf("list.excludes: %s is excluded, but it is an approved Moved app", ns)
		}
	}
	if reasons[mtAuthentikNamespace] == "" {
		t.Error("list.excludes: the authentik namespace needs an entry; only its server moves")
	}
	if got := l.Tunnels["sof"].Domains; len(got) != 1 || got[0] != "viktorbarzin.me" {
		t.Errorf("list.excludes: sof domains %v", got)
	}
	if got := l.Tunnels["com"].Domains; len(got) != 1 || got[0] != "tatkovagradina.com" {
		t.Errorf("list.excludes: com domains %v", got)
	}
	if l.Marker.KVNamespaceTitle != "maintenance-marker" || l.Marker.KVKey != "active" {
		t.Fatalf("list.excludes: marker = %+v", l.Marker)
	}
	if l.Marker.CloudflareEmail != "" {
		t.Fatal("list.excludes: the Cloudflare email must come from config.tfvars, not the list")
	}
}

func TestMaintenance_listFile_readListFindsRootAndEmail(t *testing.T) {
	root := t.TempDir()
	for _, d := range []string{"stacks", "cli"} {
		if err := os.MkdirAll(filepath.Join(root, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	mtWriteFile(t, filepath.Join(root, "terragrunt.hcl"), "")
	mtWriteFile(t, filepath.Join(root, mtListFile), mtGoodList)
	mtWriteFile(t, filepath.Join(root, "config.tfvars"), "a = 1\ncloudflare_email      = \"ops@example.com\"\n")

	l, raw, err := mtReadList(filepath.Join(root, "cli"), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if string(raw) != mtGoodList {
		t.Fatal("list.file: raw bytes differ from the file")
	}
	if l.Marker.CloudflareEmail != "ops@example.com" {
		t.Fatalf("email = %q, want it from config.tfvars", l.Marker.CloudflareEmail)
	}

	// The home fallback: ~/code/infra.
	home := t.TempDir()
	infra := filepath.Join(home, "code", "infra")
	if err := os.MkdirAll(filepath.Join(infra, "stacks"), 0o755); err != nil {
		t.Fatal(err)
	}
	mtWriteFile(t, filepath.Join(infra, "terragrunt.hcl"), "")
	mtWriteFile(t, filepath.Join(infra, mtListFile), mtGoodList)
	mtWriteFile(t, filepath.Join(infra, "config.tfvars"), "GITCRYPT\x00garbage")
	l, _, err = mtReadList(t.TempDir(), home)
	if err != nil {
		t.Fatal(err)
	}
	if l.Marker.CloudflareEmail != "" {
		t.Fatalf("a locked config.tfvars gave email %q", l.Marker.CloudflareEmail)
	}

	if _, _, err := mtReadList(t.TempDir(), t.TempDir()); err == nil {
		t.Fatal("no list anywhere must be an error")
	}
}

func mtWriteFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// drill.outage: precision.sofia_networks takes networks in CIDR form only;
// a host address or a word would cut the wrong range or none.
func TestDrillOutage_SofiaNetworksAreCIDRs(t *testing.T) {
	good := strings.Replace(mtGoodList, "  resolvers: [1.1.1.1]\n", "  resolvers: [1.1.1.1]\n  sofia_networks: [10.0.0.0/8, \"2001:470:5a7f::/48\"]\n", 1)
	l, err := parseMtList([]byte(good))
	if err != nil {
		t.Fatalf("drill.outage: %v", err)
	}
	if strings.Join(l.Precision.SofiaNetworks, ",") != "10.0.0.0/8,2001:470:5a7f::/48" {
		t.Fatalf("drill.outage: sofia_networks = %v", l.Precision.SofiaNetworks)
	}
	for _, bad := range []string{"10.0.20.5/8", "sofia", "10.0.0.0"} {
		raw := strings.Replace(mtGoodList, "  resolvers: [1.1.1.1]\n", "  resolvers: [1.1.1.1]\n  sofia_networks: [\""+bad+"\"]\n", 1)
		if _, err := parseMtList([]byte(raw)); err == nil || !strings.Contains(err.Error(), "sofia_networks") {
			t.Errorf("drill.outage: %q parsed (err %v), want a sofia_networks error", bad, err)
		}
	}
}

// drill.outage: the real list's sofia_networks cover every Sofia range the
// scan knows (mtSofiaNets), so the two lists cannot drift apart, and keep
// London, the public resolvers and Cloudflare out of the cut.
func TestDrillOutage_RealListCoversSofiaNets(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", mtListFile))
	if err != nil {
		t.Fatal(err)
	}
	l, err := parseMtList(raw)
	if err != nil {
		t.Fatal(err)
	}
	var cut []*net.IPNet
	for _, c := range l.Precision.SofiaNetworks {
		_, n, err := net.ParseCIDR(c)
		if err != nil {
			t.Fatal(err)
		}
		cut = append(cut, n)
	}
	inCut := func(ip net.IP) bool {
		for _, n := range cut {
			if n.Contains(ip) {
				return true
			}
		}
		return false
	}
	for _, n := range mtSofiaNets {
		if !inCut(n.IP) {
			t.Errorf("drill.outage: Sofia range %s is not in precision.sofia_networks", n)
		}
	}
	for _, keep := range append([]string{"192.168.8.20", "192.168.8.1", "104.16.0.1", l.Precision.NodeIP}, l.Precision.Resolvers...) {
		if inCut(net.ParseIP(keep)) {
			t.Errorf("drill.outage: %s is in precision.sofia_networks, but the Precision must keep reaching it", keep)
		}
	}
}
