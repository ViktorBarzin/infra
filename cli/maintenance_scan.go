package main

import (
	"context"
	"fmt"
	"net"
	"regexp"
	"sort"
	"strings"

	corev1 "k8s.io/api/core/v1"
)

// twin.scan: find the names in a Twin's env, Secret and ConfigMap values that
// would stop working once the R730 is off, so the entry must allow each one.

// mtScanValue is one value to scan. Secret values get the name rules only;
// they are never sent to a resolver, because a fragment of a secret would
// leak to a public DNS server.
type mtScanValue struct {
	Where  string
	Value  string
	Secret bool
}

var (
	mtHostToken  = regexp.MustCompile(`[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+`)
	mtIPv4Token  = regexp.MustCompile(`(?:^|[^0-9.])((?:[0-9]{1,3}\.){3}[0-9]{1,3})(?:$|[^0-9.])`)
	mtIPv6Token  = regexp.MustCompile(`[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}`)
	mtWholeEmail = regexp.MustCompile(`^[^@\s]+@[A-Za-z0-9.-]+\.[A-Za-z]+$`)
	mtAlphaLabel = regexp.MustCompile(`\.[A-Za-z]+$`)
)

// mtSofiaNets are the Sofia ranges. London (192.168.8.0/24) is not here.
var mtSofiaNets = func() []*net.IPNet {
	var out []*net.IPNet
	for _, c := range []string{"10.0.0.0/8", "192.168.1.0/24", "2001:470:5a7f::/48", "fd62:f088:7d06::/48"} {
		_, n, err := net.ParseCIDR(c)
		if err != nil {
			panic(err)
		}
		out = append(out, n)
	}
	return out
}()

func mtIsSofiaIP(ip net.IP) bool {
	for _, n := range mtSofiaNets {
		if n.Contains(ip) {
			return true
		}
	}
	return false
}

// mtScanValues collects the values a Twin would read: env literals of every
// container and init container, and every key of each referenced Secret and
// ConfigMap.
func mtScanValues(src mtSource) []mtScanValue {
	var out []mtScanValue
	spec := src.Deployment.Spec.Template.Spec
	add := func(kind string, cs []corev1.Container) {
		for _, c := range cs {
			for _, e := range c.Env {
				if e.ValueFrom == nil && e.Value != "" {
					out = append(out, mtScanValue{Where: fmt.Sprintf("env %s (%s %s)", e.Name, kind, c.Name), Value: e.Value})
				}
			}
		}
	}
	add("init container", spec.InitContainers)
	add("container", spec.Containers)
	for _, name := range sortedKeys(src.ConfigMaps) {
		cm := src.ConfigMaps[name]
		for _, k := range sortedKeys(cm.Data) {
			out = append(out, mtScanValue{Where: fmt.Sprintf("configmap %s key %s", name, k), Value: cm.Data[k]})
		}
	}
	for _, name := range sortedKeys(src.Secrets) {
		s := src.Secrets[name]
		for _, k := range sortedKeys(s.Data) {
			out = append(out, mtScanValue{Where: fmt.Sprintf("secret %s key %s", name, k), Value: string(s.Data[k]), Secret: true})
		}
		for _, k := range sortedKeys(s.StringData) {
			out = append(out, mtScanValue{Where: fmt.Sprintf("secret %s key %s", name, k), Value: s.StringData[k], Secret: true})
		}
	}
	return out
}

// mtScan returns the names the entry does not allow, in value order. The
// entry's own hosts and mtDataNames are always allowed.
func mtScan(ctx context.Context, vals []mtScanValue, app mtApp, namespaces []string, resolve mtResolver) []mtFinding {
	allowed := map[string]bool{}
	for _, list := range [][]string{app.Allow, app.Hosts, mtDataNames} {
		for _, h := range list {
			allowed[strings.ToLower(h)] = true
		}
	}
	nsSet := map[string]bool{}
	for _, n := range namespaces {
		nsSet[n] = true
	}
	resolved := map[string]string{} // host -> Sofia address it resolves to, "" when none

	var out []mtFinding
	for _, v := range vals {
		if mtWholeEmail.MatchString(strings.TrimSpace(v.Value)) {
			continue
		}
		seen := map[string]bool{}
		flag := func(name, why string) {
			if !seen[name] {
				seen[name] = true
				out = append(out, mtFinding{Where: v.Where, Name: name, Why: why})
			}
		}
		for _, ipStr := range mtIPLiterals(v.Value) {
			if ip := net.ParseIP(ipStr); ip != nil && mtIsSofiaIP(ip) {
				flag(ipStr, "is a Sofia address")
			}
		}
		for _, tok := range mtHostToken.FindAllString(v.Value, -1) {
			host := strings.ToLower(tok)
			if !mtAlphaLabel.MatchString(host) || allowed[host] {
				continue
			}
			if why := mtNameRule(host, nsSet); why != "" {
				flag(host, why)
				continue
			}
			if v.Secret || resolve == nil {
				continue
			}
			addr, done := resolved[host]
			if !done {
				addr = mtResolveSofia(ctx, resolve, host)
				resolved[host] = addr
			}
			if addr != "" {
				flag(host, "resolves to Sofia address "+addr)
			}
		}
	}
	return out
}

// mtNameRule says why a name points at Sofia, or "" when it does not by name.
func mtNameRule(host string, namespaces map[string]bool) string {
	switch {
	case strings.HasSuffix(host, ".cluster.local") || strings.HasSuffix(host, ".svc") || strings.Contains(host, ".svc."):
		return "is a cluster-internal name"
	case host == "viktorbarzin.me" || strings.HasSuffix(host, ".viktorbarzin.me"):
		return "is served from Sofia (viktorbarzin.me)"
	case strings.HasSuffix(host, ".viktorbarzin.lan"):
		return "is a Sofia LAN name (viktorbarzin.lan)"
	}
	if labels := strings.Split(host, "."); len(labels) == 2 && namespaces[labels[1]] {
		return "names the cluster namespace " + labels[1]
	}
	return ""
}

// mtResolveSofia returns the first Sofia address host resolves to, or "".
// A lookup error counts as not Sofia: the name cannot reach Sofia either.
func mtResolveSofia(ctx context.Context, resolve mtResolver, host string) string {
	ips, err := resolve(ctx, host)
	if err != nil {
		return ""
	}
	for _, ip := range ips {
		if mtIsSofiaIP(ip) {
			return ip.String()
		}
	}
	return ""
}

// mtIPLiterals finds IPv4 and IPv6 literals in s.
func mtIPLiterals(s string) []string {
	var out []string
	for _, m := range mtIPv4Token.FindAllStringSubmatch(s, -1) {
		if net.ParseIP(m[1]) != nil {
			out = append(out, m[1])
		}
	}
	for _, m := range mtIPv6Token.FindAllString(s, -1) {
		if ip := net.ParseIP(m); ip != nil && ip.To4() == nil {
			out = append(out, m)
		}
	}
	sort.Strings(out)
	return out
}
