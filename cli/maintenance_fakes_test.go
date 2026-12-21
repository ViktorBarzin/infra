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
	calls   []string
	writes  []string
	applied [][]byte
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

// mtFixtureKube is a fake cluster holding both Listed apps as captured
// (with fake Secret values), the middlewares and the namespaces. The
// Precision node is absent, as it is today.
func mtFixtureKube(t *testing.T) *fakeMtKube {
	t.Helper()
	f := newFakeMtKube()
	for _, app := range []string{"vaultwarden", "tatkovagradina"} {
		f.put(app, "deployments", app, mtFixture(t, app+"/deployment.json"))
		for file, res := range map[string]string{
			"services.json":        "services",
			"ingresses.json":       "ingresses",
			"pvcs.json":            "persistentvolumeclaims",
			"externalsecrets.json": "externalsecrets.external-secrets.io",
			"cronjobs.json":        "cronjobs",
		} {
			raw := mtFixture(t, app+"/"+file)
			f.lists[app+"/"+res] = raw
			var l struct {
				Items []json.RawMessage `json:"items"`
			}
			if err := json.Unmarshal(raw, &l); err != nil {
				t.Fatal(err)
			}
			for _, it := range l.Items {
				var m struct {
					Metadata struct{ Name string } `json:"metadata"`
				}
				if err := json.Unmarshal(it, &m); err != nil {
					t.Fatal(err)
				}
				f.put(app, res, m.Metadata.Name, it)
			}
		}
		entries, err := os.ReadDir(filepath.Join("testdata", "maintenance", app, "secrets"))
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			f.put(app, "secrets", strings.TrimSuffix(e.Name(), ".json"), mtFixture(t, app+"/secrets/"+e.Name()))
		}
	}
	f.lists["/middlewares.traefik.io"] = mtFixture(t, "middlewares.json")
	f.lists["/namespaces"] = mtFixture(t, "namespaces.json")
	return f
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

func mtFixtureApp(t *testing.T, l mtList, ns string) mtApp {
	t.Helper()
	for _, a := range l.Apps {
		if a.Namespace == ns {
			return a
		}
	}
	t.Fatalf("no app in namespace %s", ns)
	return mtApp{}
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
