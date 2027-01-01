package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"reflect"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// The live objects the moved set and each Twin are built from. Everything
// here is read-only.

const (
	mtMiddlewareAnnotation = "traefik.ingress.kubernetes.io/router.middlewares"
	mtForwardAuthMarker    = "outpost.goauthentik.io"
	mtPublicOutpost        = "ak-outpost-public"
	mtDBStore              = "vault-database"
	mtDBRemotePrefix       = "static-creds/pg-"
)

// mtDroppedGuards are the forwardAuth services of the bot guards that
// island-proxy drops: the AI bot block, the Turnstile gate with its shared
// Anubis, and the x402 crawler wall (spec 005 island.forward-auth). They
// keep bots off public sites that have no sign-in; during a window those
// sites go out without them. Any other forwardAuth blocks the window.
var mtDroppedGuards = []string{"bot-block-proxy.", "turnstile-gate-shim.", "x402-gateway."}

func mtIsDroppedGuard(address string) bool {
	for _, g := range mtDroppedGuards {
		if strings.Contains(address, g) {
			return true
		}
	}
	return false
}

// mtMiddleware is the part of a Traefik Middleware the auth classes read.
type mtMiddleware struct {
	Metadata metav1.ObjectMeta `json:"metadata"`
	Spec     struct {
		ForwardAuth *struct {
			Address string `json:"address"`
		} `json:"forwardAuth"`
		BasicAuth *struct {
			Secret string `json:"secret"`
		} `json:"basicAuth"`
		IPAllowList *struct {
			SourceRange []string `json:"sourceRange"`
		} `json:"ipAllowList"`
		IPWhiteList *struct {
			SourceRange []string `json:"sourceRange"`
		} `json:"ipWhiteList"`
		Chain *struct {
			Middlewares []mtObjRef `json:"middlewares"`
		} `json:"chain"`
	} `json:"spec"`
}

// mtObjRef is a {name, namespace} reference; an empty namespace means the
// referring object's own.
type mtObjRef struct {
	Name      string `json:"name"`
	Namespace string `json:"namespace"`
}

// mtIngressRoute is the part of a Traefik IngressRoute the route finder
// reads (move.hosts).
type mtIngressRoute struct {
	Metadata metav1.ObjectMeta `json:"metadata"`
	Spec     struct {
		Routes []struct {
			Match       string     `json:"match"`
			Middlewares []mtObjRef `json:"middlewares"`
			Services    []struct {
				Name      string             `json:"name"`
				Namespace string             `json:"namespace"`
				Kind      string             `json:"kind"`
				Port      intstr.IntOrString `json:"port"`
			} `json:"services"`
		} `json:"routes"`
	} `json:"spec"`
}

// mtExternalSecret is the part of an ESO ExternalSecret that names a
// database role's Secret.
type mtExternalSecret struct {
	Metadata metav1.ObjectMeta `json:"metadata"`
	Spec     struct {
		SecretStoreRef struct {
			Name string `json:"name"`
		} `json:"secretStoreRef"`
		Target struct {
			Name string `json:"name"`
		} `json:"target"`
		Data []struct {
			RemoteRef struct {
				Key string `json:"key"`
			} `json:"remoteRef"`
		} `json:"data"`
	} `json:"spec"`
}

type mtObjList[T any] struct {
	Items []T `json:"items"`
}

func mtGetInto[T any](ctx context.Context, kube mtKubeReader, ns, resource, name string) (T, error) {
	var obj T
	raw, err := kube.Get(ctx, ns, resource, name)
	if err != nil {
		return obj, err
	}
	if err := json.Unmarshal(raw, &obj); err != nil {
		return obj, fmt.Errorf("decode %s %s/%s: %w", resource, ns, name, err)
	}
	return obj, nil
}

func mtListInto[T any](ctx context.Context, kube mtKubeReader, ns, resource, selector string) ([]T, error) {
	raw, err := kube.List(ctx, ns, resource, selector)
	if err != nil {
		return nil, fmt.Errorf("list %s in %q: %w", resource, ns, err)
	}
	var l mtObjList[T]
	if err := json.Unmarshal(raw, &l); err != nil {
		return nil, fmt.Errorf("decode %s list in %q: %w", resource, ns, err)
	}
	return l.Items, nil
}

// mtSecretSelector skips Helm release Secrets: they are 160 MB of the
// cluster's Secrets and no pod reads them.
const mtSecretSelector = "owner!=helm"

// mtSnapshot is the live cluster, read once with one List per kind. The
// walk and every Twin work from it in memory.
type mtSnapshot struct {
	Deployments     []appsv1.Deployment
	Services        []corev1.Service
	Ingresses       []networkingv1.Ingress
	IngressRoutes   []mtIngressRoute
	Middlewares     []mtMiddleware
	PVCs            []corev1.PersistentVolumeClaim
	Secrets         []corev1.Secret
	ConfigMaps      []corev1.ConfigMap
	ExternalSecrets []mtExternalSecret
	CronJobs        []batchv1.CronJob
	Namespaces      []string
	// Groups is each labelled namespace's restart group (ADR-0066).
	Groups map[string]rsGroup
	// Node is the Precision, nil when it is not in the cluster.
	Node *corev1.Node

	secrets    map[string]corev1.Secret
	configMaps map[string]corev1.ConfigMap
	pvcs       map[string]corev1.PersistentVolumeClaim
	services   map[string][]corev1.Service
}

// mtReadSnapshot lists every kind cluster-wide, in parallel, and gets the
// Precision node. It changes nothing.
func mtReadSnapshot(ctx context.Context, kube mtKubeReader, nodeName string) (mtSnapshot, error) {
	var snap mtSnapshot
	var namespaces []corev1.Namespace
	var wg sync.WaitGroup
	var mu sync.Mutex
	var errs []error
	run := func(f func() error) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := f(); err != nil {
				mu.Lock()
				errs = append(errs, err)
				mu.Unlock()
			}
		}()
	}
	list := func(dst any, resource, selector string) func() error {
		return func() error {
			raw, err := kube.List(ctx, "", resource, selector)
			if err != nil {
				return fmt.Errorf("list %s: %w", resource, err)
			}
			if err := json.Unmarshal(raw, dst); err != nil {
				return fmt.Errorf("decode %s list: %w", resource, err)
			}
			return nil
		}
	}
	var (
		deps   mtObjList[appsv1.Deployment]
		svcs   mtObjList[corev1.Service]
		ings   mtObjList[networkingv1.Ingress]
		irs    mtObjList[mtIngressRoute]
		mws    mtObjList[mtMiddleware]
		pvcs   mtObjList[corev1.PersistentVolumeClaim]
		secs   mtObjList[corev1.Secret]
		cms    mtObjList[corev1.ConfigMap]
		ess    mtObjList[mtExternalSecret]
		cjs    mtObjList[batchv1.CronJob]
		nsList mtObjList[corev1.Namespace]
	)
	run(list(&deps, "deployments", ""))
	run(list(&svcs, "services", ""))
	run(list(&ings, "ingresses", ""))
	run(list(&irs, "ingressroutes.traefik.io", ""))
	run(list(&mws, "middlewares.traefik.io", ""))
	run(list(&pvcs, "persistentvolumeclaims", ""))
	run(list(&secs, "secrets", mtSecretSelector))
	run(list(&cms, "configmaps", ""))
	run(list(&ess, "externalsecrets.external-secrets.io", ""))
	run(list(&cjs, "cronjobs", ""))
	run(list(&nsList, "namespaces", ""))
	run(func() error {
		node, err := mtGetInto[corev1.Node](ctx, kube, "", "nodes", nodeName)
		switch {
		case errors.Is(err, errMtNotFound):
			return nil
		case err != nil:
			return fmt.Errorf("node %s: %w", nodeName, err)
		}
		mu.Lock()
		snap.Node = &node
		mu.Unlock()
		return nil
	})
	wg.Wait()
	if len(errs) > 0 {
		return snap, errors.Join(errs...)
	}
	snap.Deployments, snap.Services, snap.Ingresses = deps.Items, svcs.Items, ings.Items
	snap.IngressRoutes, snap.Middlewares, snap.PVCs = irs.Items, mws.Items, pvcs.Items
	snap.Secrets, snap.ConfigMaps, snap.ExternalSecrets, snap.CronJobs = secs.Items, cms.Items, ess.Items, cjs.Items
	namespaces = nsList.Items
	snap.Groups = map[string]rsGroup{}
	for _, n := range namespaces {
		snap.Namespaces = append(snap.Namespaces, n.Name)
		if g, _, _ := rsClassify(n.Name, n.Labels); g != rsNoGroup {
			snap.Groups[n.Name] = g
		}
	}
	sort.Strings(snap.Namespaces)
	sort.Slice(snap.Deployments, func(i, j int) bool {
		a, b := snap.Deployments[i], snap.Deployments[j]
		return a.Namespace+"/"+a.Name < b.Namespace+"/"+b.Name
	})
	snap.index()
	return snap, nil
}

// index builds the lookup maps. Tests that build a snapshot by hand call it.
func (s *mtSnapshot) index() {
	s.secrets = map[string]corev1.Secret{}
	for _, x := range s.Secrets {
		s.secrets[x.Namespace+"/"+x.Name] = x
	}
	s.configMaps = map[string]corev1.ConfigMap{}
	for _, x := range s.ConfigMaps {
		s.configMaps[x.Namespace+"/"+x.Name] = x
	}
	s.pvcs = map[string]corev1.PersistentVolumeClaim{}
	for _, x := range s.PVCs {
		s.pvcs[x.Namespace+"/"+x.Name] = x
	}
	s.services = map[string][]corev1.Service{}
	for _, x := range s.Services {
		s.services[x.Namespace] = append(s.services[x.Namespace], x)
	}
	for ns := range s.services {
		sort.Slice(s.services[ns], func(i, j int) bool { return s.services[ns][i].Name < s.services[ns][j].Name })
	}
}

func (s mtSnapshot) deployment(ns, name string) (appsv1.Deployment, bool) {
	for _, d := range s.Deployments {
		if d.Namespace == ns && d.Name == name {
			return d, true
		}
	}
	return appsv1.Deployment{}, false
}

// nodeIP and nodeTaints fall back to the list's address and the
// opportunistic taint while the Precision is not in the cluster.
func (s mtSnapshot) nodeIP(p mtPrecision) string {
	if s.Node != nil {
		for _, a := range s.Node.Status.Addresses {
			if a.Type == corev1.NodeInternalIP && !strings.Contains(a.Address, ":") {
				return a.Address
			}
		}
	}
	return p.NodeIP
}

func (s mtSnapshot) nodeTaints() []corev1.Taint {
	if s.Node != nil {
		return s.Node.Spec.Taints
	}
	return []corev1.Taint{{Key: mtOpportunisticTaint, Value: "true", Effect: corev1.TaintEffectNoSchedule}}
}

// mtSelects says whether a Service with a selector picks pods with labels.
func mtSelects(svc corev1.Service, labels map[string]string) bool {
	if len(svc.Spec.Selector) == 0 {
		return false
	}
	for k, v := range svc.Spec.Selector {
		if labels[k] != v {
			return false
		}
	}
	return true
}

// mtDeploymentServices are the Services of the Deployment's namespace that
// select its pods, sorted by name.
func (s mtSnapshot) mtDeploymentServices(d appsv1.Deployment) []corev1.Service {
	var out []corev1.Service
	for _, svc := range s.services[d.Namespace] {
		if mtSelects(svc, d.Spec.Template.Labels) {
			out = append(out, svc)
		}
	}
	return out
}

// mtAuthStrength orders auth classes: the strongest one on a route wins.
func mtAuthStrength(a mtAuth) int {
	switch a {
	case mtAuthForwardPublic:
		return 4
	case mtAuthForward:
		return 3
	case mtAuthBasic:
		return 2
	case mtAuthIPAllowList:
		return 1
	}
	return 0
}

// mtMWClass is a Middleware's auth class and, for basic auth, the Secret
// it reads as "<ns>/<name>". Guards are the "<ns>-<name>" keys of the other
// forwardAuth Middlewares it applies, such as Turnstile, Anubis or x402:
// island-proxy reproduces none of them (island.forward-auth).
type mtMWClass struct {
	Auth        mtAuth
	Secret      string
	IPAllowList bool
	Guards      []string
}

// mtMiddlewareClasses classes every Middleware, following chains, keyed
// "<ns>-<name>" the way an Ingress annotation names them.
func mtMiddlewareClasses(mws []mtMiddleware) map[string]mtMWClass {
	byKey := map[string]mtMiddleware{}
	for _, m := range mws {
		byKey[m.Metadata.Namespace+"-"+m.Metadata.Name] = m
	}
	memo := map[string]mtMWClass{}
	var class func(key string, depth int) mtMWClass
	class = func(key string, depth int) mtMWClass {
		if v, ok := memo[key]; ok {
			return v
		}
		m, ok := byKey[key]
		if !ok || depth > 10 {
			return mtMWClass{}
		}
		var c mtMWClass
		raise := func(o mtMWClass) { c = mtFoldClass(c, o) }
		sp := m.Spec
		switch {
		case sp.ForwardAuth != nil && strings.Contains(sp.ForwardAuth.Address, mtForwardAuthMarker):
			if strings.Contains(sp.ForwardAuth.Address, mtPublicOutpost) {
				raise(mtMWClass{Auth: mtAuthForwardPublic})
			} else {
				raise(mtMWClass{Auth: mtAuthForward})
			}
		case sp.ForwardAuth != nil && !mtIsDroppedGuard(sp.ForwardAuth.Address):
			raise(mtMWClass{Guards: []string{key}})
		case sp.BasicAuth != nil:
			raise(mtMWClass{Auth: mtAuthBasic, Secret: m.Metadata.Namespace + "/" + sp.BasicAuth.Secret})
		case sp.IPAllowList != nil || sp.IPWhiteList != nil:
			raise(mtMWClass{Auth: mtAuthIPAllowList, IPAllowList: true})
		}
		if sp.Chain != nil {
			for _, ref := range sp.Chain.Middlewares {
				ns := ref.Namespace
				if ns == "" {
					ns = m.Metadata.Namespace
				}
				raise(class(ns+"-"+ref.Name, depth+1))
			}
		}
		memo[key] = c
		return c
	}
	out := map[string]mtMWClass{}
	for key := range byKey {
		out[key] = class(key, 0)
	}
	return out
}

// mtMiddlewareAuth is each Middleware's auth class, keyed "<ns>-<name>".
func mtMiddlewareAuth(mws []mtMiddleware) map[string]mtAuth {
	out := map[string]mtAuth{}
	for k, c := range mtMiddlewareClasses(mws) {
		out[k] = c.Auth
	}
	return out
}

// mtFoldClass joins two guards on one route: the strongest class wins,
// an IP allow list on either side stays as the flag, and the other guards
// add up.
func mtFoldClass(a, b mtMWClass) mtMWClass {
	out := a
	if mtAuthStrength(b.Auth) > mtAuthStrength(a.Auth) {
		out = b
	}
	out.IPAllowList = a.IPAllowList || b.IPAllowList
	out.Guards = nil
	if len(a.Guards)+len(b.Guards) > 0 {
		out.Guards = slices.Compact(slices.Sorted(slices.Values(append(slices.Clone(a.Guards), b.Guards...))))
	}
	return out
}

// mtStrongest folds Middleware classes into the route's class.
func mtStrongest(classes map[string]mtMWClass, keys []string) mtMWClass {
	var c mtMWClass
	for _, k := range keys {
		c = mtFoldClass(c, classes[k])
	}
	return c
}

// mtIngressMWKeys reads the router.middlewares annotation: each entry is
// "<ns>-<name>@kubernetescrd", or a bare name in the Ingress's namespace.
func mtIngressMWKeys(ing networkingv1.Ingress, classes map[string]mtMWClass) []string {
	var out []string
	for _, ref := range strings.Split(ing.Annotations[mtMiddlewareAnnotation], ",") {
		name, _, _ := strings.Cut(strings.TrimSpace(ref), "@")
		if name == "" {
			continue
		}
		if _, ok := classes[name]; ok {
			out = append(out, name)
		} else {
			out = append(out, ing.Namespace+"-"+name)
		}
	}
	return out
}

var (
	mtHostMatcher = lazyRegexp("Host\\(([^)]*)\\)")
	mtBacktick    = lazyRegexp("`([^`]+)`")
	mtPathMatcher = lazyRegexp("Path(?:Prefix)?\\(\\s*`([^`]+)`")
)

// mtMatchHosts reads every Host(`x`, ...) of a Traefik rule. HostRegexp
// and HostSNI are skipped.
func mtMatchHosts(match string) []string {
	var out []string
	for _, m := range mtHostMatcher().FindAllStringSubmatchIndex(match, -1) {
		if m[0] > 0 && isIdentByte(match[m[0]-1]) {
			continue
		}
		for _, h := range mtBacktick().FindAllStringSubmatch(match[m[2]:m[3]], -1) {
			out = append(out, strings.ToLower(h[1]))
		}
	}
	return out
}

func isIdentByte(b byte) bool {
	return b == '_' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9'
}

// mtTunnelFor is the tunnel whose domains cover host, "" when none does.
// The longest matching domain wins.
func mtTunnelFor(tunnels map[string]mtTunnel, host string) string {
	best, bestLen := "", 0
	for _, name := range sortedKeys(tunnels) {
		for _, d := range tunnels[name].Domains {
			if (host == d || strings.HasSuffix(host, "."+d)) && len(d) > bestLen {
				best, bestLen = name, len(d)
			}
		}
	}
	return best
}

// mtSvcRoute is one route as it reaches a Service, before the Deployment
// and target port are known. Port is the Service port by number or name.
type mtSvcRoute struct {
	Namespace, Service string
	Port               intstr.IntOrString
	Route              mtRoute
}

// mtServiceRoutes reads every Ingress rule and IngressRoute Host() route
// (move.hosts) down to the Service it reaches.
func mtServiceRoutes(snap mtSnapshot, tunnels map[string]mtTunnel) []mtSvcRoute {
	classes := mtMiddlewareClasses(snap.Middlewares)
	var out []mtSvcRoute
	for _, ing := range snap.Ingresses {
		c := mtStrongest(classes, mtIngressMWKeys(ing, classes))
		for _, r := range ing.Spec.Rules {
			if r.HTTP == nil || r.Host == "" {
				continue
			}
			host := strings.ToLower(r.Host)
			for _, p := range r.HTTP.Paths {
				b := p.Backend.Service
				if b == nil {
					continue
				}
				port := intstr.FromInt32(b.Port.Number)
				if b.Port.Name != "" {
					port = intstr.FromString(b.Port.Name)
				}
				path := p.Path
				if path == "" {
					path = "/"
				}
				out = append(out, mtSvcRoute{Namespace: ing.Namespace, Service: b.Name, Port: port, Route: mtRoute{
					Host: host, Path: path, Tunnel: mtTunnelFor(tunnels, host), Auth: c.Auth, IPAllowList: c.IPAllowList, Guards: c.Guards, BasicAuthSecret: c.Secret, Service: b.Name,
				}})
			}
		}
	}
	for _, ir := range snap.IngressRoutes {
		for _, r := range ir.Spec.Routes {
			hosts := mtMatchHosts(r.Match)
			if len(hosts) == 0 {
				continue
			}
			var keys []string
			for _, m := range r.Middlewares {
				ns := m.Namespace
				if ns == "" {
					ns = ir.Metadata.Namespace
				}
				keys = append(keys, ns+"-"+m.Name)
			}
			c := mtStrongest(classes, keys)
			path := ""
			if m := mtPathMatcher().FindStringSubmatch(r.Match); m != nil {
				path = m[1]
			}
			for _, svc := range r.Services {
				if svc.Kind != "" && svc.Kind != "Service" {
					continue
				}
				ns := svc.Namespace
				if ns == "" {
					ns = ir.Metadata.Namespace
				}
				for _, h := range hosts {
					out = append(out, mtSvcRoute{Namespace: ns, Service: svc.Name, Port: svc.Port, Route: mtRoute{
						Host: h, Path: path, Match: r.Match, Tunnel: mtTunnelFor(tunnels, h), Auth: c.Auth, IPAllowList: c.IPAllowList, Guards: c.Guards, BasicAuthSecret: c.Secret, Service: svc.Name,
					}})
				}
			}
		}
	}
	return out
}

// mtServicePort finds the Service port a route names, by number or name.
func mtServicePort(svc corev1.Service, p intstr.IntOrString) (corev1.ServicePort, bool) {
	for _, sp := range svc.Spec.Ports {
		if (p.Type == intstr.String && p.StrVal != "" && sp.Name == p.StrVal) || (p.Type == intstr.Int && sp.Port == p.IntVal) {
			return sp, true
		}
	}
	if p.Type == intstr.Int && p.IntVal == 0 && len(svc.Spec.Ports) == 1 {
		return svc.Spec.Ports[0], true
	}
	return corev1.ServicePort{}, false
}

// mtTargetPort resolves a Service port's targetPort against the pods of d.
// A name no container declares gives false.
func mtTargetPort(sp corev1.ServicePort, d appsv1.Deployment) (int32, bool) {
	tp := sp.TargetPort
	switch {
	case tp.Type == intstr.Int && tp.IntVal != 0:
		return tp.IntVal, true
	case tp.Type == intstr.String && tp.StrVal != "":
		for _, c := range mtAllContainers(d.Spec.Template.Spec) {
			for _, cp := range c.Ports {
				if cp.Name == tp.StrVal {
					return cp.ContainerPort, true
				}
			}
		}
		return 0, false
	}
	return sp.Port, true
}

// mtRoutes maps every route to the Deployments its Service selects, keyed
// "<ns>/<deploy>", with the Service and target ports filled in.
func mtRoutes(snap mtSnapshot, tunnels map[string]mtTunnel) map[string][]mtRoute {
	out := map[string][]mtRoute{}
	svcByKey := map[string]corev1.Service{}
	for _, s := range snap.Services {
		svcByKey[s.Namespace+"/"+s.Name] = s
	}
	for _, sr := range mtServiceRoutes(snap, tunnels) {
		svc, ok := svcByKey[sr.Namespace+"/"+sr.Service]
		if !ok {
			continue
		}
		sp, ok := mtServicePort(svc, sr.Port)
		for _, d := range snap.Deployments {
			if d.Namespace != svc.Namespace || !mtSelects(svc, d.Spec.Template.Labels) {
				continue
			}
			r := sr.Route
			if ok {
				r.ServicePort = sp.Port
				r.TargetPort, _ = mtTargetPort(sp, d)
			}
			key := d.Namespace + "/" + d.Name
			out[key] = append(out[key], r)
		}
	}
	for k := range out {
		rs := out[k]
		sort.SliceStable(rs, func(i, j int) bool {
			if rs[i].Host != rs[j].Host {
				return rs[i].Host < rs[j].Host
			}
			return rs[i].Path < rs[j].Path
		})
		out[k] = mtDedupRoutes(rs)
	}
	return out
}

func mtDedupRoutes(rs []mtRoute) []mtRoute {
	var out []mtRoute
	for i, r := range rs {
		if i > 0 && reflect.DeepEqual(r, rs[i-1]) {
			continue
		}
		out = append(out, r)
	}
	return out
}

// mtSourceFor gathers what the Twin of one Moved app reads, from the
// snapshot. set gives the moved siblings whose Service names the Twin
// keeps (move.sibling-names).
func mtSourceFor(snap mtSnapshot, list mtList, set mtMovedSet, app mtApp) mtSource {
	dep, _ := snap.deployment(app.Namespace, app.Deployment)
	return mtSourceOf(snap, list, set, app, dep)
}

// mtSourceOf is mtSourceFor for a given pod owner: a Deployment, or the
// stand-in mtDBGroups makes for a CronJob's pod template.
func mtSourceOf(snap mtSnapshot, list mtList, set mtMovedSet, app mtApp, dep appsv1.Deployment) mtSource {
	ns := app.Namespace
	src := mtSource{
		App:        app,
		Secrets:    map[string]corev1.Secret{},
		ConfigMaps: map[string]corev1.ConfigMap{},
		PVCs:       map[string]corev1.PersistentVolumeClaim{},
		DBSecrets:  map[string]string{},
		Namespaces: append([]string(nil), snap.Namespaces...),
		NodeIP:     snap.nodeIP(list.Precision),
		NodeTaints: snap.nodeTaints(),
	}
	dep = mtWithoutLoop(dep)
	src.Deployment = dep
	src.Services = snap.mtDeploymentServices(dep)

	spec := dep.Spec.Template.Spec
	for _, ref := range mtPodSecretRefs(spec) {
		if s, ok := snap.secrets[ns+"/"+ref.Name]; ok {
			src.Secrets[ref.Name] = s
		}
	}
	for _, ref := range mtPodConfigMapRefs(spec) {
		if c, ok := snap.configMaps[ns+"/"+ref.Name]; ok {
			src.ConfigMaps[ref.Name] = c
		}
	}
	for _, v := range spec.Volumes {
		if v.PersistentVolumeClaim == nil {
			continue
		}
		if p, ok := snap.pvcs[ns+"/"+v.PersistentVolumeClaim.ClaimName]; ok {
			src.PVCs[p.Name] = p
		}
	}
	for _, es := range snap.ExternalSecrets {
		if es.Metadata.Namespace != ns || es.Spec.SecretStoreRef.Name != mtDBStore {
			continue
		}
		target := es.Spec.Target.Name
		if target == "" {
			target = es.Metadata.Name
		}
		for _, d := range es.Spec.Data {
			if role, ok := strings.CutPrefix(d.RemoteRef.Key, mtDBRemotePrefix); ok {
				src.DBSecrets[mtRoleKey(role)] = target
			}
		}
	}
	if len(src.PVCs) > 0 {
		for _, cj := range snap.CronJobs {
			if cj.Namespace != ns {
				continue
			}
			for _, v := range cj.Spec.JobTemplate.Spec.Template.Spec.Volumes {
				if v.PersistentVolumeClaim != nil {
					if _, ok := src.PVCs[v.PersistentVolumeClaim.ClaimName]; ok {
						src.CronJobs = append(src.CronJobs, cj.Name)
						break
					}
				}
			}
		}
		sort.Strings(src.CronJobs)
	}
	src.IslandNames = mtIslandNames(snap)
	src.SiblingNames = mtSiblingNames(snap, set, ns)
	return src
}

// mtRoleKey reads "-" and "_" in a database role as equal.
func mtRoleKey(role string) string { return strings.ReplaceAll(role, "-", "_") }

// mtIslandNames are the Postgres and Garage names and every form of each
// Redis Service: the names the Island answers on the node IP.
func mtIslandNames(snap mtSnapshot) []string {
	out := append(append([]string(nil), mtIslandPostgresNames...), mtIslandGarageNames...)
	for _, s := range snap.services[mtRedisNamespace] {
		out = append(out, mtClusterNames(s.Name, mtRedisNamespace)...)
	}
	sort.Strings(out)
	return out
}

// mtSiblingNames are the bare name and three forms of each Service in ns
// that selects a moved Deployment.
func mtSiblingNames(snap mtSnapshot, set mtMovedSet, ns string) []string {
	seen := map[string]bool{}
	var out []string
	for _, svc := range snap.services[ns] {
		for _, a := range set.Moved {
			if a.Namespace != ns {
				continue
			}
			d, ok := snap.deployment(ns, a.Deployment)
			if !ok || !mtSelects(svc, d.Spec.Template.Labels) {
				continue
			}
			for _, n := range append([]string{svc.Name}, mtClusterNames(svc.Name, ns)...) {
				if !seen[n] {
					seen[n] = true
					out = append(out, n)
				}
			}
			break
		}
	}
	sort.Strings(out)
	return out
}

// mtDBSizeQuery reads every shared-Postgres database's size from the CNPG
// exporter (move.rules: the 1 GiB cap).
const mtDBSizeQuery = `cnpg_pg_database_size_bytes{cnpg_role="primary"}`

// newMtDBSizes asks Prometheus once per call.
func newMtDBSizes() mtDBSizes {
	return func(ctx context.Context) (map[string]int64, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		body, err := lbGetBody(promHost, "/api/v1/query", url.Values{"query": {mtDBSizeQuery}})
		if err != nil {
			return nil, fmt.Errorf("prometheus %s: %w", mtDBSizeQuery, err)
		}
		return mtParseDBSizes(body)
	}
}

// mtParseDBSizes reads an instant-query answer keyed by datname. A name
// that repeats keeps its largest size. No series at all is an error: it
// would make every database look missing.
func mtParseDBSizes(body []byte) (map[string]int64, error) {
	var r struct {
		Status string `json:"status"`
		Error  string `json:"error"`
		Data   struct {
			Result []struct {
				Metric map[string]string `json:"metric"`
				Value  []any             `json:"value"`
			} `json:"result"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &r); err != nil {
		return nil, fmt.Errorf("prometheus answer: %w", err)
	}
	if r.Status != "success" {
		return nil, fmt.Errorf("prometheus answer: status %q %s", r.Status, r.Error)
	}
	out := map[string]int64{}
	for _, s := range r.Data.Result {
		name := s.Metric["datname"]
		if name == "" || len(s.Value) != 2 {
			continue
		}
		str, ok := s.Value[1].(string)
		if !ok {
			return nil, fmt.Errorf("prometheus answer: database %s has a non-string value", name)
		}
		f, err := strconv.ParseFloat(str, 64)
		if err != nil {
			return nil, fmt.Errorf("prometheus answer: database %s: %w", name, err)
		}
		if prev, seen := out[name]; !seen || int64(f) > prev {
			out[name] = int64(f)
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("prometheus answer: %s returned no series", mtDBSizeQuery)
	}
	return out, nil
}

// mtRef is one Secret or ConfigMap a pod spec names.
type mtRef struct {
	Name     string
	Optional bool
}

func mtOptional(p *bool) bool { return p != nil && *p }

// mtAddRef keeps one entry per name; a name is optional only when every
// reference to it is.
func mtAddRef(refs *[]mtRef, name string, optional bool) {
	if name == "" {
		return
	}
	for i, r := range *refs {
		if r.Name == name {
			(*refs)[i].Optional = r.Optional && optional
			return
		}
	}
	*refs = append(*refs, mtRef{Name: name, Optional: optional})
}

func mtAllContainers(spec corev1.PodSpec) []corev1.Container {
	return append(append([]corev1.Container(nil), spec.InitContainers...), spec.Containers...)
}

// mtPodSecretRefs lists every Secret the pod spec names: env, envFrom,
// volumes, projected sources and imagePullSecrets.
func mtPodSecretRefs(spec corev1.PodSpec) []mtRef {
	var refs []mtRef
	for _, c := range mtAllContainers(spec) {
		for _, e := range c.Env {
			if e.ValueFrom != nil && e.ValueFrom.SecretKeyRef != nil {
				mtAddRef(&refs, e.ValueFrom.SecretKeyRef.Name, mtOptional(e.ValueFrom.SecretKeyRef.Optional))
			}
		}
		for _, ef := range c.EnvFrom {
			if ef.SecretRef != nil {
				mtAddRef(&refs, ef.SecretRef.Name, mtOptional(ef.SecretRef.Optional))
			}
		}
	}
	for _, v := range spec.Volumes {
		if v.Secret != nil {
			mtAddRef(&refs, v.Secret.SecretName, mtOptional(v.Secret.Optional))
		}
		if v.Projected != nil {
			for _, s := range v.Projected.Sources {
				if s.Secret != nil {
					mtAddRef(&refs, s.Secret.Name, mtOptional(s.Secret.Optional))
				}
			}
		}
	}
	for _, p := range spec.ImagePullSecrets {
		mtAddRef(&refs, p.Name, false)
	}
	return refs
}

// mtPodConfigMapRefs lists every ConfigMap the pod spec names.
func mtPodConfigMapRefs(spec corev1.PodSpec) []mtRef {
	var refs []mtRef
	for _, c := range mtAllContainers(spec) {
		for _, e := range c.Env {
			if e.ValueFrom != nil && e.ValueFrom.ConfigMapKeyRef != nil {
				mtAddRef(&refs, e.ValueFrom.ConfigMapKeyRef.Name, mtOptional(e.ValueFrom.ConfigMapKeyRef.Optional))
			}
		}
		for _, ef := range c.EnvFrom {
			if ef.ConfigMapRef != nil {
				mtAddRef(&refs, ef.ConfigMapRef.Name, mtOptional(ef.ConfigMapRef.Optional))
			}
		}
	}
	for _, v := range spec.Volumes {
		if v.ConfigMap != nil {
			mtAddRef(&refs, v.ConfigMap.Name, mtOptional(v.ConfigMap.Optional))
		}
		if v.Projected != nil {
			for _, s := range v.Projected.Sources {
				if s.ConfigMap != nil {
					mtAddRef(&refs, s.ConfigMap.Name, mtOptional(s.ConfigMap.Optional))
				}
			}
		}
	}
	return refs
}

func mtContainsFold(xs []string, x string) bool {
	for _, s := range xs {
		if strings.EqualFold(s, x) {
			return true
		}
	}
	return false
}
