package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Tests for the list file. Names carry the spec 005 IDs list.file and
// list.rules.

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
apps:
  - namespace: a
    deployment: a
    stack: a
    tunnel: sof
    hosts: [a.example]
    host_port: 18081
`

func TestMaintenance_listFile_parsesGoodList(t *testing.T) {
	l, err := parseMtList([]byte(mtGoodList))
	if err != nil {
		t.Fatalf("list.file: %v", err)
	}
	if len(l.Apps) != 1 || l.Apps[0].key() != "a/a" || l.Apps[0].HostPort != 18081 {
		t.Fatalf("list.file: apps = %+v", l.Apps)
	}
	if l.Tunnels["sof"].MetricsPort != 14401 || l.Precision.Resolvers[0] != "1.1.1.1" {
		t.Fatalf("list.file: parsed %+v", l)
	}
}

func TestMaintenance_listRules_refusesBadEntries(t *testing.T) {
	cases := []struct{ name, from, to, want string }{
		{"unknown key", "  host_port: 18081\n", "  host_port: 18081\n    colour: red\n", "colour"},
		{"no namespace", "  - namespace: a\n", "  - namespace: \"\"\n", "namespace"},
		{"no stack", "    stack: a\n", "    stack: \"\"\n", "stack"},
		{"unknown tunnel", "    tunnel: sof\n", "    tunnel: nope\n", "tunnel"},
		{"no hosts", "    hosts: [a.example]\n", "    hosts: []\n", "host"},
		{"low host_port", "host_port: 18081", "host_port: 80", "host_port"},
		{"high host_port", "host_port: 18081", "host_port: 70000", "host_port"},
		{"no marker vault path", "vault_path: secret/maintenance", "vault_path: \"\"", "vault_path"},
		{"no kv title", "kv_namespace_title: maintenance-marker", "kv_namespace_title: \"\"", "kv_namespace_title"},
		{"no node", "  node: dell-worker\n", "  node: \"\"\n", "node"},
		{"bad node ip", "node_ip: 192.168.8.20", "node_ip: nope", "node_ip"},
		{"no resolvers", "resolvers: [1.1.1.1]", "resolvers: []", "resolvers"},
		{"no ha url", "ha_url: https://ha.example", "ha_url: \"\"", "ha_url"},
		{"no ssh", "ssh: wizard@192.168.8.20", "ssh: \"\"", "ssh"},
		{"tunnel without key", "    key: TUNNEL_TOKEN\n", "    key: \"\"\n", "key"},
		{"host_port clashes with metrics port", "host_port: 18081", "host_port: 14401", "14401"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			raw := strings.Replace(mtGoodList, c.from, c.to, 1)
			if raw == mtGoodList {
				t.Fatalf("test edit %q did not apply", c.from)
			}
			_, err := parseMtList([]byte(raw))
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("list.rules: err = %v, want it to name %q", err, c.want)
			}
		})
	}
}

func TestMaintenance_listRules_refusesDuplicates(t *testing.T) {
	dupApp := mtGoodList + `  - namespace: a
    deployment: a
    stack: b
    tunnel: sof
    hosts: [b.example]
    host_port: 18082
`
	if _, err := parseMtList([]byte(dupApp)); err == nil || !strings.Contains(err.Error(), "a/a") {
		t.Fatalf("list.rules: duplicate app accepted: %v", err)
	}
	dupPort := mtGoodList + `  - namespace: b
    deployment: b
    stack: b
    tunnel: sof
    hosts: [b.example]
    host_port: 18081
`
	if _, err := parseMtList([]byte(dupPort)); err == nil || !strings.Contains(err.Error(), "18081") {
		t.Fatalf("list.rules: duplicate host_port accepted: %v", err)
	}
	dupMetrics := strings.Replace(mtGoodList, "apps:\n", `  com:
    namespace: c
    deployment: cloudflared
    secret: s
    key: TUNNEL_TOKEN
    metrics_port: 14401
apps:
`, 1)
	if _, err := parseMtList([]byte(dupMetrics)); err == nil || !strings.Contains(err.Error(), "metrics_port") {
		t.Fatalf("list.rules: duplicate metrics_port accepted: %v", err)
	}
}

// list.file: the committed list parses and names both Listed apps.
func TestMaintenance_listFile_realFileParses(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", mtListFile))
	if err != nil {
		t.Fatal(err)
	}
	l, err := parseMtList(raw)
	if err != nil {
		t.Fatalf("list.file: %v", err)
	}
	var keys []string
	for _, a := range l.Apps {
		keys = append(keys, a.key())
	}
	if strings.Join(keys, ",") != "vaultwarden/vaultwarden,tatkovagradina/tatkovagradina" {
		t.Fatalf("list.file: apps = %v", keys)
	}
	if l.Marker.KVNamespaceTitle != "maintenance-marker" || l.Marker.KVKey != "active" {
		t.Fatalf("list.file: marker = %+v", l.Marker)
	}
	if l.Marker.CloudflareEmail != "" {
		t.Fatal("list.file: the Cloudflare email must come from config.tfvars, not the list")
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
