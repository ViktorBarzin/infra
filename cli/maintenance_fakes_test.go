package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"

	corev1 "k8s.io/api/core/v1"
	sigsyaml "sigs.k8s.io/yaml"
)

// Fakes for the maintenance verbs. No test makes a live call.

// fakeMtKube answers Get from objects keyed "ns/resource/name" and List from
// lists keyed "ns/resource" (or "ns/resource?selector"). It records every
// call, so a test can assert that nothing was written.
type fakeMtKube struct {
	mu      sync.Mutex
	objects map[string][]byte
	lists   map[string][]byte
	execs   map[string]string // "ns/pod/argv joined by space" -> stdout
	// sofiaPsql answers psql in the Sofia primary, by database; a database
	// with no entry prints nothing.
	sofiaPsql map[string]string
	calls     []string
	writes    []string
	applied   [][]byte
}

func newFakeMtKube() *fakeMtKube {
	return &fakeMtKube{objects: map[string][]byte{}, lists: map[string][]byte{}, execs: map[string]string{}}
}

func (f *fakeMtKube) record(call string, write bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, call)
	if write {
		f.writes = append(f.writes, call)
	}
}

func (f *fakeMtKube) Get(_ context.Context, ns, resource, name string) ([]byte, error) {
	key := ns + "/" + resource + "/" + name
	f.record("get "+key, false)
	if b, ok := f.objects[key]; ok {
		return b, nil
	}
	return nil, fmt.Errorf("%s: %w", key, errMtNotFound)
}

func (f *fakeMtKube) List(_ context.Context, ns, resource, selector string) ([]byte, error) {
	key := ns + "/" + resource
	if selector != "" {
		key += "?" + selector
	}
	f.record("list "+key, false)
	if b, ok := f.lists[key]; ok {
		return b, nil
	}
	return []byte(`{"apiVersion":"v1","kind":"List","items":[]}`), nil
}

func (f *fakeMtKube) Exec(_ context.Context, ns, pod, container string, argv []string, _ io.Reader, stdout io.Writer) error {
	key := ns + "/" + pod + "/" + strings.Join(argv, " ")
	f.record("exec "+key, false)
	if ns == "dbaas" && pod == mtFixturePrimary && len(argv) > 0 && argv[0] == "psql" {
		_, err := io.WriteString(stdout, f.sofiaPsql[argv[mtArgAfter(argv, "-d")]])
		return err
	}
	out, ok := f.execs[key]
	if !ok {
		return fmt.Errorf("fake exec: no answer for %q", key)
	}
	_, err := io.WriteString(stdout, out)
	return err
}

func (f *fakeMtKube) Apply(_ context.Context, manifest []byte) error {
	f.record("apply", true)
	f.mu.Lock()
	f.applied = append(f.applied, manifest)
	f.mu.Unlock()
	return nil
}

func (f *fakeMtKube) Delete(_ context.Context, ns, resource, name string) error {
	f.record("delete "+ns+"/"+resource+"/"+name, true)
	return nil
}

func (f *fakeMtKube) Scale(_ context.Context, ns, resource, name string, replicas int32) error {
	f.record(fmt.Sprintf("scale %s/%s/%s %d", ns, resource, name, replicas), true)
	return nil
}

func (f *fakeMtKube) Patch(_ context.Context, ns, resource, name string, _ []byte) error {
	f.record("patch "+ns+"/"+resource+"/"+name, true)
	return nil
}

// put stores an object under its Get key.
func (f *fakeMtKube) put(ns, resource, name string, body []byte) {
	f.objects[ns+"/"+resource+"/"+name] = body
}

// del removes an object, as if it did not exist.
func (f *fakeMtKube) del(ns, resource, name string) {
	delete(f.objects, ns+"/"+resource+"/"+name)
}

// mtFixture reads a file under testdata/maintenance.
func mtFixture(t *testing.T, rel string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "maintenance", rel))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// mtFixtureKinds maps a kind in cluster.yaml to the resource the fake
// serves it under.
var mtFixtureKinds = map[string]string{
	"Deployment":            "deployments",
	"Service":               "services",
	"Ingress":               "ingresses",
	"IngressRoute":          "ingressroutes.traefik.io",
	"Middleware":            "middlewares.traefik.io",
	"PersistentVolumeClaim": "persistentvolumeclaims",
	"Secret":                "secrets",
	"ConfigMap":             "configmaps",
	"ExternalSecret":        "externalsecrets.external-secrets.io",
	"CronJob":               "cronjobs",
	"Namespace":             "namespaces",
}

// mtFixtureKube is a fake cluster: vaultwarden and tatkovagradina as
// captured (with fake Secret values), the captured middlewares and
// namespaces, and testdata/maintenance/cluster.yaml. It answers Get per
// object, the old per-namespace lists of the two captures, and one
// cluster-wide list per kind, as mtReadSnapshot asks. Garage answers for
// the shop's key. The Precision node is absent, as it is today.
// mtFixturePrimary is the Sofia primary of the check fixture.
const mtFixturePrimary = "pg-cluster-v18-1"

func mtFixtureKube(t *testing.T) *fakeMtKube {
	t.Helper()
	f := newFakeMtKube()
	f.sofiaPsql = map[string]string{}
	f.lists["dbaas/pods?cnpg.io/cluster=pg-cluster-v18"] = []byte(`{"items":[{"metadata":{"name":"` + mtFixturePrimary + `","namespace":"dbaas"}}]}`)
	all := map[string][]json.RawMessage{}
	add := func(resource string, raw json.RawMessage) {
		var m struct {
			Metadata struct{ Name, Namespace string } `json:"metadata"`
		}
		if err := json.Unmarshal(raw, &m); err != nil {
			t.Fatal(err)
		}
		f.put(m.Metadata.Namespace, resource, m.Metadata.Name, raw)
		all[resource] = append(all[resource], raw)
	}
	items := func(raw []byte) []json.RawMessage {
		var l struct {
			Items []json.RawMessage `json:"items"`
		}
		if err := json.Unmarshal(raw, &l); err != nil {
			t.Fatal(err)
		}
		return l.Items
	}
	for _, app := range []string{"vaultwarden", "tatkovagradina"} {
		add("deployments", mtFixture(t, app+"/deployment.json"))
		for file, res := range map[string]string{
			"services.json":        "services",
			"ingresses.json":       "ingresses",
			"pvcs.json":            "persistentvolumeclaims",
			"externalsecrets.json": "externalsecrets.external-secrets.io",
			"cronjobs.json":        "cronjobs",
		} {
			raw := mtFixture(t, app+"/"+file)
			f.lists[app+"/"+res] = raw
			for _, it := range items(raw) {
				add(res, it)
			}
		}
		entries, err := os.ReadDir(filepath.Join("testdata", "maintenance", app, "secrets"))
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			add("secrets", mtFixture(t, app+"/secrets/"+e.Name()))
		}
	}
	for _, it := range items(mtFixture(t, "middlewares.json")) {
		add("middlewares.traefik.io", it)
	}
	for _, it := range items(mtFixture(t, "namespaces.json")) {
		add("namespaces", it)
	}
	cluster, err := sigsyaml.YAMLToJSON(mtFixture(t, "cluster.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, it := range items(cluster) {
		var k struct {
			Kind string `json:"kind"`
		}
		if err := json.Unmarshal(it, &k); err != nil {
			t.Fatal(err)
		}
		res, ok := mtFixtureKinds[k.Kind]
		if !ok {
			t.Fatalf("cluster.yaml: kind %q has no resource", k.Kind)
		}
		if k.Kind == "Secret" {
			it = mtStringDataToData(t, it)
		}
		add(res, it)
	}
	for res, objs := range all {
		body, err := json.Marshal(map[string]any{"apiVersion": "v1", "kind": "List", "items": objs})
		if err != nil {
			t.Fatal(err)
		}
		key := "/" + res
		if res == "secrets" {
			key += "?" + mtSecretSelector
		}
		f.lists[key] = body
	}
	f.execs["garage/deploy/garage//garage key info GKa39b32492df35396c54ba940"] = string(mtFixture(t, "garage-key-info.txt"))
	f.execs["garage/deploy/garage//garage bucket info tatkovagradina"] = string(mtFixture(t, "garage-bucket-info.txt"))
	return f
}

// mtStringDataToData moves a Secret's stringData into data, as the API
// server does. cluster.yaml writes fake values as stringData, so no
// base64 blob in the repo looks like a key.
func mtStringDataToData(t *testing.T, raw json.RawMessage) json.RawMessage {
	t.Helper()
	var s corev1.Secret
	if err := json.Unmarshal(raw, &s); err != nil {
		t.Fatal(err)
	}
	if s.Data == nil {
		s.Data = map[string][]byte{}
	}
	for k, v := range s.StringData {
		s.Data[k] = []byte(v)
	}
	s.StringData = nil
	out, err := json.Marshal(s)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// mtFixtureList is the committed list file, parsed.
func mtFixtureList(t *testing.T) mtList {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", mtListFile))
	if err != nil {
		t.Fatal(err)
	}
	l, err := parseMtList(raw)
	if err != nil {
		t.Fatal(err)
	}
	return l
}

// mtFixtureSizes answers the database sizes from prometheus-db-sizes.json.
func mtFixtureSizes(t *testing.T) mtDBSizes {
	t.Helper()
	body := mtFixture(t, "prometheus-db-sizes.json")
	return func(context.Context) (map[string]int64, error) { return mtParseDBSizes(body) }
}

// mtFixtureSnapshot reads the fake cluster the way check does.
func mtFixtureSnapshot(t *testing.T, kube *fakeMtKube, l mtList) mtSnapshot {
	t.Helper()
	snap, err := mtReadSnapshot(context.Background(), kube, l.Precision.Node)
	if err != nil {
		t.Fatal(err)
	}
	return snap
}

// mtFixtureWalk computes the moved set of the fake cluster with list l.
func mtFixtureWalk(t *testing.T, l mtList) (mtWalkResult, mtSnapshot) {
	t.Helper()
	kube := mtFixtureKube(t)
	snap := mtFixtureSnapshot(t, kube, l)
	sizes, err := mtFixtureSizes(t)(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	w, err := mtWalkSet(context.Background(), mtSetEnv{list: l, snap: snap, sizes: sizes, kube: kube, resolve: publicResolver().resolve})
	if err != nil {
		t.Fatal(err)
	}
	return w, snap
}

// mtFixtureSet is the moved set of the fake cluster with the committed list.
func mtFixtureSet(t *testing.T) mtMovedSet {
	t.Helper()
	w, _ := mtFixtureWalk(t, mtFixtureList(t))
	return w.Set
}

// mtFixtureSource is what the Twin of one Moved app of the fake cluster
// reads. The app must be in the moved set.
func mtFixtureSource(t *testing.T, ns, deploy string) mtSource {
	t.Helper()
	l := mtFixtureList(t)
	w, snap := mtFixtureWalk(t, l)
	for _, a := range w.Set.Moved {
		if a.Namespace == ns && a.Deployment == deploy {
			return mtSourceFor(snap, l, w.Set, a)
		}
	}
	t.Fatalf("%s/%s is not in the moved set; stays: %+v", ns, deploy, w.Set.Stays)
	return mtSource{}
}

// fakeMtResolver answers from a map and records every name it was asked.
type fakeMtResolver struct {
	mu      sync.Mutex
	answers map[string][]string
	asked   []string
}

func (r *fakeMtResolver) resolve(_ context.Context, host string) ([]net.IP, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.asked = append(r.asked, host)
	var ips []net.IP
	for _, s := range r.answers[host] {
		ips = append(ips, net.ParseIP(s))
	}
	if len(ips) == 0 {
		return nil, &net.DNSError{Err: "no such host", Name: host, IsNotFound: true}
	}
	return ips, nil
}

func (r *fakeMtResolver) askedSorted() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := append([]string(nil), r.asked...)
	sort.Strings(out)
	return out
}

// publicResolver resolves the shop's outside names to public addresses.
func publicResolver() *fakeMtResolver {
	return &fakeMtResolver{answers: map[string][]string{
		"smtp-relay.brevo.com":    {"1.179.115.1"},
		"nnjg0i-du.myshopify.com": {"23.227.38.74"},
		"v3-cinemeta.strem.io":    {"104.21.31.50"},
	}}
}

// fakeMtHA answers State from a map and records every Call.
type fakeMtHA struct {
	states map[string]string
	calls  []string
}

func (h *fakeMtHA) State(_ context.Context, entity string) (string, error) {
	s, ok := h.states[entity]
	if !ok {
		return "", fmt.Errorf("entity %s: %w", entity, errMtNotFound)
	}
	return s, nil
}

func (h *fakeMtHA) Call(_ context.Context, service, entity string) error {
	h.calls = append(h.calls, service+" "+entity)
	return nil
}

// fakeMtMarker returns a fixed state and records writes.
type fakeMtMarker struct {
	state  mtMarkerState
	err    error
	writes []string
}

func (m *fakeMtMarker) Read(context.Context) (mtMarkerState, error) { return m.state, m.err }
func (m *fakeMtMarker) Set(context.Context, mtWindow) error {
	m.writes = append(m.writes, "set")
	return nil
}
func (m *fakeMtMarker) Save(context.Context, mtWindow) error {
	m.writes = append(m.writes, "save")
	return nil
}
func (m *fakeMtMarker) Clear(context.Context) error {
	m.writes = append(m.writes, "clear")
	return nil
}
func (m *fakeMtMarker) ClearVault(context.Context) error {
	m.writes = append(m.writes, "clear vault")
	return nil
}
