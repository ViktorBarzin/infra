package main

import (
	"context"
	"fmt"
	"net"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"golang.org/x/net/publicsuffix"
	corev1 "k8s.io/api/core/v1"
)

// twin.scan: find the names in a Twin's env, Secret and ConfigMap values that
// would stop working once the R730 is off. The moved-set walk decides which
// of them make a Deployment stay.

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

// mtNameKind says how the scan knew a name points at Sofia.
type mtNameKind int

const (
	mtNameCluster  mtNameKind = iota // an in-cluster Service or cluster-internal name
	mtNameHost                       // a Sofia public or LAN host
	mtNameIP                         // a Sofia address literal
	mtNameResolved                   // a name a public resolver answers with a Sofia address
)

// mtFinding is one name in a value that the Twin would lose. Canonical is
// the form the Absent services use: "<svc>.<ns>" for a Service name, else
// the host or the address. Namespace and Service are set for Service names.
// Port is the ":port" written after the name, 0 when none. HTTP is true when
// the name follows http://, https://, ws:// or wss://.
type mtFinding struct {
	Where, Name, Canonical, Why string
	Kind                        mtNameKind
	Namespace, Service          string
	Port                        int32
	HTTP                        bool
}

// mtNameIndex knows the namespaces and their Services, so a two-label
// "a.b" counts as a Service name only when a is a Service in namespace b.
// It also knows every host an Ingress or IngressRoute serves, whatever its
// domain.
type mtNameIndex struct {
	services map[string]map[string]bool
	hosts    map[string]bool
}

func mtNewNameIndex(snap mtSnapshot) mtNameIndex {
	idx := mtNameIndex{services: map[string]map[string]bool{}, hosts: map[string]bool{}}
	for _, r := range mtServiceRoutes(snap, nil) {
		idx.hosts[r.Route.Host] = true
	}
	for _, ns := range snap.Namespaces {
		idx.services[ns] = map[string]bool{}
	}
	for _, s := range snap.Services {
		if idx.services[s.Namespace] == nil {
			idx.services[s.Namespace] = map[string]bool{}
		}
		idx.services[s.Namespace][s.Name] = true
	}
	return idx
}

var (
	mtHTTPPrefix = regexp.MustCompile(`(?i)(?:^|[^a-z0-9+.-])(?:https?|wss?)://(?:[^/@\s]*@)?$`)
	mtWordBreaks = " \t\r\n\"'`,;=()<>[]{}|"
	mtPortDigits = regexp.MustCompile(`^:([0-9]{1,5})`)
)

// mtScan returns the Sofia names in vals that allowed does not accept, in
// value order (twin.scan). allowed gets the canonical name; nil accepts
// nothing. A name that no rule classes is sent to resolve when resolve is
// not nil, the value is not a Secret's, and the name has a public suffix
// (mtPublicName). JavaScript calls (`self.send(`), email addresses and the
// `Name <a@b>` form are not names.
func mtScan(ctx context.Context, vals []mtScanValue, allowed func(string) bool, idx mtNameIndex, resolve mtResolver) []mtFinding {
	ok := func(name string) bool { return allowed != nil && allowed(name) }
	resolved := map[string]string{} // host -> Sofia address it resolves to, "" when none
	var out []mtFinding
	for _, v := range vals {
		if mtWholeEmail.MatchString(strings.TrimSpace(v.Value)) {
			continue
		}
		seen := map[string]bool{}
		add := func(f mtFinding) {
			if ok(f.Canonical) || seen[f.Canonical] {
				return
			}
			seen[f.Canonical] = true
			f.Where = v.Where
			out = append(out, f)
		}
		for _, ipStr := range mtIPLiterals(v.Value) {
			if ip := net.ParseIP(ipStr); ip != nil && mtIsSofiaIP(ip) {
				add(mtFinding{Name: ipStr, Canonical: ipStr, Kind: mtNameIP, Why: "is a Sofia address"})
			}
		}
		for _, loc := range mtHostToken.FindAllStringIndex(v.Value, -1) {
			start, end := loc[0], loc[1]
			host := strings.ToLower(v.Value[start:end])
			if !mtAlphaLabel.MatchString(host) {
				continue
			}
			if end < len(v.Value) && v.Value[end] == '(' {
				continue // a JavaScript call such as self.send(
			}
			wordStart := strings.LastIndexAny(v.Value[:start], mtWordBreaks) + 1
			prefix := v.Value[wordStart:start]
			if start > 0 && v.Value[start-1] == '@' && !strings.Contains(prefix, "://") {
				continue // the domain of an email address
			}
			f, classed := mtNameRule(host, idx)
			if !classed {
				if v.Secret || resolve == nil || ok(host) {
					continue
				}
				if !mtPublicName(host) {
					continue
				}
				addr, done := resolved[host]
				if !done {
					addr = mtResolveSofia(ctx, resolve, host)
					resolved[host] = addr
				}
				if addr == "" {
					continue
				}
				f = mtFinding{Name: host, Canonical: host, Kind: mtNameResolved, Why: "resolves to Sofia address " + addr}
			}
			f.HTTP = mtHTTPPrefix.MatchString(prefix)
			if m := mtPortDigits.FindStringSubmatch(v.Value[end:]); m != nil {
				if p, err := strconv.Atoi(m[1]); err == nil && p < 65536 {
					f.Port = int32(p)
				}
			}
			add(f)
		}
	}
	return out
}

// mtPublicName says whether host sits under a public suffix list entry:
// an ICANN one, or a private one such as myshopify.com. An unknown last
// label, as in self.send or app.internal, gives false.
func mtPublicName(host string) bool {
	suffix, icann := publicsuffix.PublicSuffix(host)
	return suffix != host && (icann || strings.Contains(suffix, "."))
}

// mtCanonicalName strips ".svc" and ".svc.cluster.local" from a Service
// name, leaving "<svc>.<ns>". Other names come back unchanged.
func mtCanonicalName(host string) string {
	for _, suf := range []string{".svc.cluster.local", ".svc"} {
		if base, ok := strings.CutSuffix(host, suf); ok {
			parts := strings.Split(base, ".")
			if len(parts) >= 2 {
				return parts[len(parts)-2] + "." + parts[len(parts)-1]
			}
			return host
		}
	}
	return host
}

// mtNameRule classes a name by its form alone. It returns false when the
// form says nothing.
func mtNameRule(host string, idx mtNameIndex) (mtFinding, bool) {
	f := mtFinding{Name: host, Canonical: mtCanonicalName(host)}
	switch {
	case f.Canonical != host:
		f.Kind, f.Why = mtNameCluster, "is a cluster-internal name"
		f.Service, f.Namespace, _ = strings.Cut(f.Canonical, ".")
		return f, true
	case strings.HasSuffix(host, ".cluster.local") || strings.Contains(host, ".svc."):
		f.Kind, f.Why = mtNameCluster, "is a cluster-internal name"
		return f, true
	case host == "viktorbarzin.me" || strings.HasSuffix(host, ".viktorbarzin.me"):
		f.Kind, f.Why = mtNameHost, "is served from Sofia (viktorbarzin.me)"
		return f, true
	case strings.HasSuffix(host, ".viktorbarzin.lan"):
		f.Kind, f.Why = mtNameHost, "is a Sofia LAN name (viktorbarzin.lan)"
		return f, true
	case idx.hosts[host]:
		f.Kind, f.Why = mtNameHost, "is a host the cluster serves"
		return f, true
	}
	if svc, ns, ok := strings.Cut(host, "."); ok && !strings.Contains(ns, ".") && idx.services[ns][svc] {
		f.Kind, f.Why = mtNameCluster, "names Service "+svc+" in namespace "+ns
		f.Service, f.Namespace = svc, ns
		return f, true
	}
	return mtFinding{}, false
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
