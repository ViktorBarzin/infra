package main

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"
)

// parseMtList decodes maintenance-apps.yaml and checks it (list.file,
// list.rules). Unknown keys are an error, so a typo cannot drop a rule.
func parseMtList(raw []byte) (mtList, error) {
	var l mtList
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	dec.KnownFields(true)
	if err := dec.Decode(&l); err != nil {
		return mtList{}, fmt.Errorf("%s: %w", mtListFile, err)
	}
	if err := l.validate(); err != nil {
		return mtList{}, fmt.Errorf("%s: %w", mtListFile, err)
	}
	return l, nil
}

func (l mtList) validate() error {
	var errs []error
	need := func(where, field, v string) {
		if strings.TrimSpace(v) == "" {
			errs = append(errs, fmt.Errorf("%s: %s is empty", where, field))
		}
	}
	m := l.Marker
	need("marker", "vault_path", m.VaultPath)
	need("marker", "kv_namespace_title", m.KVNamespaceTitle)
	need("marker", "kv_key", m.KVKey)
	need("marker", "cloudflare_account_id", m.CloudflareAccountID)

	p := l.Precision
	need("precision", "node", p.Node)
	need("precision", "ssh", p.SSH)
	need("precision", "ha_url", p.HAURL)
	if net.ParseIP(p.NodeIP) == nil {
		errs = append(errs, fmt.Errorf("precision: node_ip %q is not an IP address", p.NodeIP))
	}
	if len(p.Resolvers) == 0 {
		errs = append(errs, errors.New("precision: resolvers is empty"))
	}
	for _, r := range p.Resolvers {
		if net.ParseIP(r) == nil {
			errs = append(errs, fmt.Errorf("precision: resolver %q is not an IP address", r))
		}
	}

	ports := map[int]string{}
	claim := func(port int, owner string) {
		if prev, ok := ports[port]; ok {
			errs = append(errs, fmt.Errorf("%s: port %d is already used by %s", owner, port, prev))
			return
		}
		ports[port] = owner
	}
	for _, name := range sortedKeys(l.Tunnels) {
		tn := l.Tunnels[name]
		where := "tunnel " + name
		need(where, "namespace", tn.Namespace)
		need(where, "deployment", tn.Deployment)
		need(where, "secret", tn.Secret)
		need(where, "key", tn.Key)
		if tn.MetricsPort < 1024 || tn.MetricsPort > 65535 {
			errs = append(errs, fmt.Errorf("%s: metrics_port %d is outside 1024-65535", where, tn.MetricsPort))
			continue
		}
		claim(tn.MetricsPort, where+" metrics_port")
	}

	if len(l.Apps) == 0 {
		errs = append(errs, errors.New("apps: the list is empty"))
	}
	seen := map[string]bool{}
	for i, a := range l.Apps {
		where := fmt.Sprintf("apps[%d] %s", i, a.key())
		need(where, "namespace", a.Namespace)
		need(where, "deployment", a.Deployment)
		need(where, "stack", a.Stack)
		if _, ok := l.Tunnels[a.Tunnel]; !ok {
			errs = append(errs, fmt.Errorf("%s: tunnel %q is not a key of tunnels", where, a.Tunnel))
		}
		if len(a.Hosts) == 0 {
			errs = append(errs, fmt.Errorf("%s: needs at least one host", where))
		}
		for _, h := range a.Hosts {
			need(where, "host", h)
		}
		if seen[a.key()] {
			errs = append(errs, fmt.Errorf("%s: %s is listed twice", where, a.key()))
		}
		seen[a.key()] = true
		if a.HostPort < 1024 || a.HostPort > 65535 {
			errs = append(errs, fmt.Errorf("%s: host_port %d is outside 1024-65535", where, a.HostPort))
			continue
		}
		claim(int(a.HostPort), where+" host_port")
	}
	return errors.Join(errs...)
}

// mtReadList finds maintenance-apps.yaml in the infra checkout around cwd,
// then in the checkouts under home, and returns the list and its raw bytes.
// The Cloudflare account email comes from that checkout's config.tfvars.
func mtReadList(cwd, home string) (mtList, []byte, error) {
	var looked []string
	for _, root := range mtInfraRoots(cwd, home) {
		p := filepath.Join(root, mtListFile)
		looked = append(looked, p)
		raw, err := os.ReadFile(p)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return mtList{}, nil, err
		}
		l, err := parseMtList(raw)
		if err != nil {
			return mtList{}, nil, err
		}
		if l.Marker.CloudflareEmail == "" {
			l.Marker.CloudflareEmail = mtTfvarsString(filepath.Join(root, "config.tfvars"), "cloudflare_email")
		}
		return l, raw, nil
	}
	return mtList{}, nil, fmt.Errorf("%s not found (looked in %s); it ships at the infra repo root", mtListFile, strings.Join(looked, ", "))
}

// mtInfraRoots are the infra checkouts to search: the one holding cwd, then
// the usual clones in home.
func mtInfraRoots(cwd, home string) []string {
	var roots []string
	if r, err := findInfraRoot(cwd); err == nil {
		roots = append(roots, r)
	}
	if home != "" {
		for _, c := range infraCheckoutCandidates(home) {
			if isFile(filepath.Join(c, "terragrunt.hcl")) && isDir(filepath.Join(c, "stacks")) {
				roots = append(roots, c)
			}
		}
	}
	return roots
}

var mtTfvarsLine = regexp.MustCompile(`^\s*([A-Za-z0-9_]+)\s*=\s*"([^"]*)"\s*$`)

// mtTfvarsString reads one quoted string variable from a tfvars file. A
// missing file, a git-crypt locked file or a missing name gives "".
func mtTfvarsString(path, name string) string {
	raw, err := os.ReadFile(path)
	if err != nil || bytes.HasPrefix(raw, []byte("\x00GITCRYPT")) || bytes.HasPrefix(raw, []byte("GITCRYPT")) {
		return ""
	}
	sc := bufio.NewScanner(bytes.NewReader(raw))
	for sc.Scan() {
		if m := mtTfvarsLine.FindStringSubmatch(sc.Text()); m != nil && m[1] == name {
			return m[2]
		}
	}
	return ""
}
