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

// parseMtList decodes maintenance-apps.yaml and checks it (list.excludes).
// Unknown keys are an error, so a typo cannot drop a rule.
func parseMtList(raw []byte) (mtList, error) {
	var top map[string]yaml.Node
	if err := yaml.Unmarshal(raw, &top); err == nil {
		if _, ok := top["apps"]; ok {
			return mtList{}, fmt.Errorf("%s: apps is gone (ADR-0055): the list holds exclude entries, and check computes what moves", mtListFile)
		}
	}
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

var (
	mtListHost  = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+$`)
	mtListLabel = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$`)
)

// mtValidAbsentName says whether n is a lowercase host, a "<svc>.<ns>"
// name, "ns:<namespace>" or an IP address.
func mtValidAbsentName(n string) bool {
	if ns, ok := strings.CutPrefix(n, "ns:"); ok {
		return mtListLabel.MatchString(ns)
	}
	return net.ParseIP(n) != nil || mtListHost.MatchString(n)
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
	for _, name := range sortedKeys(l.Tunnels) {
		tn := l.Tunnels[name]
		where := "tunnel " + name
		need(where, "namespace", tn.Namespace)
		need(where, "deployment", tn.Deployment)
		need(where, "secret", tn.Secret)
		need(where, "key", tn.Key)
		if len(tn.Domains) == 0 {
			errs = append(errs, fmt.Errorf("%s: domains is empty; it needs at least one", where))
		}
		for _, d := range tn.Domains {
			if !mtListHost.MatchString(d) {
				errs = append(errs, fmt.Errorf("%s: domain %q is not a lowercase host", where, d))
			}
		}
		if tn.MetricsPort < 1024 || tn.MetricsPort > 65535 {
			errs = append(errs, fmt.Errorf("%s: metrics_port %d is outside 1024-65535", where, tn.MetricsPort))
			continue
		}
		if prev, ok := ports[tn.MetricsPort]; ok {
			errs = append(errs, fmt.Errorf("%s: metrics_port %d is already used by %s", where, tn.MetricsPort, prev))
			continue
		}
		ports[tn.MetricsPort] = where
	}

	seen := map[string]bool{}
	for i, e := range l.Exclude {
		key := e.Namespace
		if e.Deployment != "" {
			key += "/" + e.Deployment
		}
		where := fmt.Sprintf("exclude[%d] %s", i, key)
		need(where, "namespace", e.Namespace)
		need(where, "reason", e.Reason)
		if seen[key] {
			errs = append(errs, fmt.Errorf("%s: %s is excluded twice", where, key))
		}
		seen[key] = true
	}

	checkNames := func(where string, names []string) {
		for _, n := range names {
			if !mtValidAbsentName(n) {
				errs = append(errs, fmt.Errorf("%s: %q is not a lowercase host, <svc>.<ns>, ns:<namespace> or IP", where, n))
			}
		}
	}
	checkNames("absent.shared", l.Absent.Shared)
	for _, ns := range sortedKeys(l.Absent.Namespaces) {
		if !mtListLabel.MatchString(ns) {
			errs = append(errs, fmt.Errorf("absent.namespaces: %q is not a namespace name", ns))
		}
		checkNames("absent.namespaces."+ns, l.Absent.Namespaces[ns])
	}

	userFacing := map[string]bool{}
	for _, ns := range l.Tiers.UserFacing {
		userFacing[ns] = true
	}
	for _, ns := range l.Tiers.Internal {
		if userFacing[ns] {
			errs = append(errs, fmt.Errorf("tiers: namespace %s is in both user_facing and internal", ns))
		}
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
