package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

// Tests for the adapters to outside systems. Each runs against a fake or an
// httptest server; none makes a live call.

func TestMaintenance_checkReadOnly_kubectlArgv(t *testing.T) {
	cases := []struct {
		name string
		got  []string
		want string
	}{
		{"get namespaced", mtKubectlGetArgv("vaultwarden", "deployments", "vaultwarden"), "-n vaultwarden get deployments vaultwarden -o json"},
		{"get cluster", mtKubectlGetArgv("", "nodes", "dell-worker"), "get nodes dell-worker -o json"},
		{"list namespace", mtKubectlListArgv("shop", "ingresses", ""), "-n shop get ingresses -o json"},
		{"list everywhere", mtKubectlListArgv("", "middlewares.traefik.io", ""), "get middlewares.traefik.io -A -o json"},
		{"list selector", mtKubectlListArgv("shop", "pods", "app=shop"), "-n shop get pods -l app=shop -o json"},
		{"exec", mtKubectlExecArgv("garage", "deploy/garage", "", []string{"/garage", "key", "info", "GK1"}), "-n garage exec -i deploy/garage -- /garage key info GK1"},
		{"exec container", mtKubectlExecArgv("dbaas", "pg-1", "postgres", []string{"psql"}), "-n dbaas exec -i pg-1 -c postgres -- psql"},
		{"apply", mtKubectlApplyArgv(), "apply --server-side --field-manager=homelab-maintenance -f -"},
		{"delete", mtKubectlDeleteArgv("island", "deployments", "island-proxy"), "-n island delete deployments island-proxy --ignore-not-found"},
		{"scale", mtKubectlScaleArgv("cloudflared", "deployments", "cloudflared", 0), "-n cloudflared scale deployments/cloudflared --replicas=0"},
		{"patch", mtKubectlPatchArgv("shop", "cronjobs", "backup", []byte(`{"spec":{"suspend":true}}`)), `-n shop patch cronjobs backup --type=merge -p {"spec":{"suspend":true}}`},
	}
	for _, c := range cases {
		if strings.Join(c.got, " ") != c.want {
			t.Errorf("%s: argv %q, want %q", c.name, strings.Join(c.got, " "), c.want)
		}
	}
}

func TestMaintenance_checkReadOnly_kubectlNotFound(t *testing.T) {
	err := mtKubectlError([]string{"get", "nodes", "dell-worker"}, errors.New("exit status 1"), `Error from server (NotFound): nodes "dell-worker" not found`)
	if !errors.Is(err, errMtNotFound) {
		t.Fatalf("NotFound must map to errMtNotFound: %v", err)
	}
	err = mtKubectlError([]string{"get", "nodes"}, errors.New("exit status 1"), "Unable to connect to the server")
	if errors.Is(err, errMtNotFound) || !strings.Contains(err.Error(), "Unable to connect") {
		t.Fatalf("other errors pass through: %v", err)
	}
}

func TestMaintenance_checkReadOnly_kubectlRunsArgv(t *testing.T) {
	var got []string
	k := mtKubectl{run: func(_ context.Context, argv []string, stdin io.Reader, stdout io.Writer) error {
		got = argv
		if stdin != nil {
			b, _ := io.ReadAll(stdin)
			got = append(got, "stdin="+string(b))
		}
		_, err := io.WriteString(stdout, `{"ok":true}`)
		return err
	}}
	out, err := k.Get(context.Background(), "a", "secrets", "b")
	if err != nil || string(out) != `{"ok":true}` || strings.Join(got, " ") != "-n a get secrets b -o json" {
		t.Fatalf("get %q %v %v", out, err, got)
	}
	if err := k.Apply(context.Background(), []byte("kind: X")); err != nil || got[len(got)-1] != "stdin=kind: X" {
		t.Fatalf("apply must send the manifest on stdin: %v %v", got, err)
	}
}

// ---- marker ----

type fakeVault struct {
	mu     sync.Mutex
	data   map[string]string
	ver    int
	puts   []string
	apiKey string
}

func (v *fakeVault) run(name string, argv, _ []string) (string, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if name != "vault" {
		return "", fmt.Errorf("unexpected %s", name)
	}
	cmd := strings.Join(argv, " ")
	switch {
	case cmd == "kv get -field=cloudflare_api_key secret/platform":
		return v.apiKey, nil
	case cmd == "kv get -format=json secret/maintenance":
		if v.data == nil {
			return "", errors.New("No value found at secret/data/maintenance")
		}
		var env struct {
			Data struct {
				Data     map[string]string `json:"data"`
				Metadata struct {
					Version int `json:"version"`
				} `json:"metadata"`
			} `json:"data"`
		}
		env.Data.Data = v.data
		env.Data.Metadata.Version = v.ver
		raw, _ := json.Marshal(env)
		return string(raw), nil
	}
	return "", fmt.Errorf("unexpected vault %s", cmd)
}

func (v *fakeVault) runStdin(name string, argv, _ []string, stdin string) (string, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	cmd := strings.Join(argv, " ")
	if !strings.HasPrefix(cmd, "kv put -cas=") || !strings.HasSuffix(cmd, " secret/maintenance -") {
		return "", fmt.Errorf("unexpected vault %s", cmd)
	}
	if want := fmt.Sprintf("kv put -cas=%d secret/maintenance -", v.ver); cmd != want {
		return "", fmt.Errorf("cas mismatch: %s, want %s", cmd, want)
	}
	var d map[string]string
	if err := json.Unmarshal([]byte(stdin), &d); err != nil {
		return "", err
	}
	v.data = d
	v.ver++
	v.puts = append(v.puts, d["active"])
	return "", nil
}

type fakeCF struct {
	mu         sync.Mutex
	titles     []string
	value      *string
	calls      []string
	failWith   int
	failDelete int
	lastEmail  string
	lastKey    string
}

func (f *fakeCF) handler(t *testing.T) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.calls = append(f.calls, r.Method+" "+r.URL.Path)
		f.lastEmail, f.lastKey = r.Header.Get("X-Auth-Email"), r.Header.Get("X-Auth-Key")
		if f.failWith != 0 {
			w.WriteHeader(f.failWith)
			return
		}
		switch {
		case r.Method == "GET" && r.URL.Path == "/accounts/acct/storage/kv/namespaces":
			var res []map[string]string
			for i, title := range f.titles {
				res = append(res, map[string]string{"id": fmt.Sprintf("ns%d", i), "title": title})
			}
			_ = json.NewEncoder(w).Encode(struct {
				Success bool                `json:"success"`
				Result  []map[string]string `json:"result"`
			}{true, res})
		case r.URL.Path == "/accounts/acct/storage/kv/namespaces/ns0/values/active":
			switch r.Method {
			case "GET":
				if f.value == nil {
					w.WriteHeader(404)
					_, _ = io.WriteString(w, `{"success":false,"errors":[{"code":10009,"message":"get: 'key not found'"}]}`)
					return
				}
				_, _ = io.WriteString(w, *f.value)
			case "PUT":
				b, _ := io.ReadAll(r.Body)
				s := string(b)
				f.value = &s
				_, _ = io.WriteString(w, `{"success":true}`)
			case "DELETE":
				if f.failDelete != 0 {
					w.WriteHeader(f.failDelete)
					return
				}
				f.value = nil
				_, _ = io.WriteString(w, `{"success":true}`)
			}
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
			w.WriteHeader(500)
		}
	})
}

func newTestMarker(t *testing.T, v *fakeVault, cf *fakeCF) *mtMarkerStore {
	t.Helper()
	srv := httptest.NewServer(cf.handler(t))
	t.Cleanup(srv.Close)
	return &mtMarkerStore{
		cfg:   mtMarkerConfig{VaultPath: "secret/maintenance", KVNamespaceTitle: "maintenance-marker", KVKey: "active", CloudflareAccountID: "acct", CloudflareEmail: "ops@example.com"},
		kv:    vaultCLIKV{run: v.run, runStdin: v.runStdin},
		run:   v.run,
		http:  srv.Client(),
		cfAPI: srv.URL,
	}
}

func TestMaintenance_checkReadOnly_markerReadNoWindow(t *testing.T) {
	v := &fakeVault{apiKey: "k"}
	cf := &fakeCF{titles: []string{"maintenance-marker"}}
	m := newTestMarker(t, v, cf)
	st, err := m.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if st.VaultActive || st.KVActive || st.Window != nil {
		t.Fatalf("state %+v", st)
	}
	if len(cf.calls) != 2 {
		t.Fatalf("Read made %d Cloudflare calls %v, budget is 2", len(cf.calls), cf.calls)
	}
	if cf.lastEmail != "ops@example.com" || cf.lastKey != "k" {
		t.Fatalf("auth headers %q %q", cf.lastEmail, cf.lastKey)
	}
	if len(v.puts) != 0 {
		t.Fatal("check.read-only: Read wrote to Vault")
	}
}

func TestMaintenance_checkReadOnly_markerStoreMissing(t *testing.T) {
	m := newTestMarker(t, &fakeVault{apiKey: "k"}, &fakeCF{titles: []string{"other"}})
	_, err := m.Read(context.Background())
	if err == nil || !strings.Contains(err.Error(), "marker store missing") {
		t.Fatalf("err = %v", err)
	}
}

func TestMaintenance_checkReadOnly_markerStopsAtFirstRefusal(t *testing.T) {
	for _, code := range []int{401, 403, 429} {
		cf := &fakeCF{titles: []string{"maintenance-marker"}, failWith: code}
		m := newTestMarker(t, &fakeVault{apiKey: "k"}, cf)
		_, err := m.Read(context.Background())
		if err == nil || !strings.Contains(err.Error(), fmt.Sprint(code)) {
			t.Fatalf("%d: err = %v", code, err)
		}
		if len(cf.calls) != 1 {
			t.Fatalf("%d: %d calls, want a stop after the first", code, len(cf.calls))
		}
	}
}

func TestMaintenance_markerSetSaveClearRoundTrip(t *testing.T) {
	v := &fakeVault{apiKey: "k"}
	cf := &fakeCF{titles: []string{"maintenance-marker"}}
	m := newTestMarker(t, v, cf)
	ctx := context.Background()
	w := mtWindow{StartedAt: time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC), ListYAML: "apps: []", Apps: map[string]mtAppState{"a/a": {Reached: "copy-db", Replicas: 1}}}
	if err := m.Set(ctx, w); err != nil {
		t.Fatal(err)
	}
	if v.data["active"] != "true" || v.data["started_at"] != "2026-12-21T10:00:00Z" || cf.value == nil || *cf.value != "true" {
		t.Fatalf("after Set vault %v kv %v", v.data, cf.value)
	}
	st, err := m.Read(ctx)
	if err != nil || !st.VaultActive || !st.KVActive || st.Window == nil || st.Window.Apps["a/a"].Reached != "copy-db" {
		t.Fatalf("read after set: %+v %v", st, err)
	}
	w.Apps["a/a"] = mtAppState{Reached: "twin", Replicas: 1}
	if err := m.Save(ctx, w); err != nil {
		t.Fatal(err)
	}
	st, _ = m.Read(ctx)
	if st.Window.Apps["a/a"].Reached != "twin" {
		t.Fatalf("save lost: %+v", st.Window)
	}
	if err := m.Clear(ctx); err != nil {
		t.Fatal(err)
	}
	if v.data["active"] != "false" || cf.value != nil {
		t.Fatalf("after clear vault %v kv %v", v.data, cf.value)
	}
	if v.data["state"] == "" {
		t.Fatal("Clear keeps the record of the window")
	}
	st, _ = m.Read(ctx)
	if st.VaultActive || st.KVActive || st.Window != nil {
		t.Fatalf("read after clear %+v", st)
	}
	// Clearing twice is fine: the KV key is already gone.
	if err := m.Clear(ctx); err != nil {
		t.Fatalf("second clear: %v", err)
	}
	if !reflect.DeepEqual(v.puts, []string{"true", "true", "false", "false"}) {
		t.Fatalf("vault writes %v", v.puts)
	}
}

// end.marker-cleared: when the Workers KV DELETE fails, Vault must still say
// active=true with the window record, so a rerun of end can load the window
// and resume from the marker step instead of sending the operator to abort.
func TestMaintenance_markerClear_kvDeleteFailsKeepsVaultActive(t *testing.T) {
	for _, code := range []int{429, 500} {
		v := &fakeVault{apiKey: "k"}
		cf := &fakeCF{titles: []string{"maintenance-marker"}}
		m := newTestMarker(t, v, cf)
		ctx := context.Background()
		w := mtWindow{StartedAt: time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC), Apps: map[string]mtAppState{}}
		if err := m.Set(ctx, w); err != nil {
			t.Fatal(err)
		}
		cf.failDelete = code
		if err := m.Clear(ctx); err == nil {
			t.Fatalf("%d: Clear succeeded with a failed KV DELETE", code)
		}
		if v.data["active"] != "true" {
			t.Fatalf("%d: vault active = %q after a failed KV DELETE, want true", code, v.data["active"])
		}
		cf.failDelete = 0
		st, err := m.Read(ctx)
		if err != nil || !st.VaultActive || !st.KVActive || st.Window == nil {
			t.Fatalf("%d: a rerun cannot load the window: %+v %v", code, st, err)
		}
		if err := m.Clear(ctx); err != nil {
			t.Fatalf("%d: retry: %v", code, err)
		}
		if v.data["active"] != "false" || cf.value != nil {
			t.Fatalf("%d: after retry vault %v kv %v", code, v.data, cf.value)
		}
	}
}

func TestMaintenance_markerNeedsEmail(t *testing.T) {
	m := newTestMarker(t, &fakeVault{apiKey: "k"}, &fakeCF{titles: []string{"maintenance-marker"}})
	m.cfg.CloudflareEmail = ""
	m.emailFallback = func() string { return "" }
	if _, err := m.Read(context.Background()); err == nil || !strings.Contains(err.Error(), "cloudflare_email") {
		t.Fatalf("err = %v", err)
	}
}

// ---- Home Assistant ----

func TestMaintenance_haStateAndCall(t *testing.T) {
	var posted []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" {
			w.WriteHeader(401)
			return
		}
		switch {
		case r.Method == "GET" && r.URL.Path == "/api/states/switch.precision":
			_, _ = io.WriteString(w, `{"entity_id":"switch.precision","state":"off"}`)
		case r.Method == "GET":
			w.WriteHeader(404)
		case r.Method == "POST" && r.URL.Path == "/api/services/switch/turn_on":
			b, _ := io.ReadAll(r.Body)
			posted = append(posted, string(b))
			_, _ = io.WriteString(w, `[]`)
		default:
			w.WriteHeader(400)
		}
	}))
	defer srv.Close()
	ha := &mtHAClient{base: srv.URL, http: srv.Client(), token: func() (string, error) { return "tok", nil }}
	ctx := context.Background()
	if s, err := ha.State(ctx, "switch.precision"); err != nil || s != "off" {
		t.Fatalf("state %q %v", s, err)
	}
	if _, err := ha.State(ctx, "switch.nope"); !errors.Is(err, errMtNotFound) {
		t.Fatalf("404 must be errMtNotFound: %v", err)
	}
	if err := ha.Call(ctx, "switch.turn_on", "switch.precision"); err != nil {
		t.Fatal(err)
	}
	if len(posted) != 1 || posted[0] != `{"entity_id":"switch.precision"}` {
		t.Fatalf("posted %v", posted)
	}
	if err := ha.Call(ctx, "noservice", "switch.precision"); err == nil {
		t.Fatal("a service without a domain must fail")
	}
}

// ---- DNS and public HTTP ----

func TestMaintenance_resolverDialsTheGivenServers(t *testing.T) {
	if got := mtDNSAddrs([]string{"1.1.1.1", "2606:4700:4700::1111"}); !reflect.DeepEqual(got, []string{"1.1.1.1:53", "[2606:4700:4700::1111]:53"}) {
		t.Fatalf("addrs %v", got)
	}
	if newMtResolver([]string{"1.1.1.1"}) == nil {
		t.Fatal("nil resolver")
	}
}

func TestMaintenance_publicGetResolvesThroughResolver(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Host, "app.example.test:") {
			w.WriteHeader(400)
			return
		}
		w.WriteHeader(201)
		_, _ = io.WriteString(w, "hello")
	}))
	defer srv.Close()
	u, _ := url.Parse(srv.URL)
	var asked []string
	get := mtPublicGetWith(func(_ context.Context, host string) ([]net.IP, error) {
		asked = append(asked, host)
		return []net.IP{net.ParseIP("127.0.0.1")}, nil
	}, time.Second)
	status, body, err := get(context.Background(), "http://app.example.test:"+u.Port()+"/x")
	if err != nil || status != 201 || body != "hello" {
		t.Fatalf("%d %q %v", status, body, err)
	}
	if len(asked) != 1 || asked[0] != "app.example.test" {
		t.Fatalf("asked %v", asked)
	}
}

// ---- Garage ----

func TestMaintenance_garageBucketsFromKeyInfo(t *testing.T) {
	kube := newFakeMtKube()
	kube.execs["garage/deploy/garage//garage key info GKa39b32492df35396c54ba940"] = string(mtFixture(t, "garage-key-info.txt"))
	got, err := mtGarageBuckets(context.Background(), kube, "GKa39b32492df35396c54ba940")
	if err != nil || !reflect.DeepEqual(got, []string{"tatkovagradina"}) {
		t.Fatalf("buckets %v %v", got, err)
	}
	if len(kube.writes) != 0 {
		t.Fatal("check.read-only: garage lookup wrote")
	}
	// Read-only grants do not count, and a bucket with no alias goes by id.
	text := "==== BUCKETS FOR THIS KEY ====\nPermissions  ID                Global aliases  Local aliases\nR            aaaa  readonly\nRWO          bbbb\n  W          cccc  writeonly\n"
	if got := mtParseGarageKeyBuckets(text); !reflect.DeepEqual(got, []string{"bbbb", "writeonly"}) {
		t.Fatalf("parsed %v", got)
	}
}

func TestMaintenance_garageBucketSize(t *testing.T) {
	size, err := mtParseGarageBucketSize(string(mtFixture(t, "garage-bucket-info.txt")))
	if err != nil {
		t.Fatal(err)
	}
	mib := 100.4
	if want := int64(mib * 1024 * 1024); size != want {
		t.Fatalf("size %d, want %d", size, want)
	}
	kube := newFakeMtKube()
	kube.execs["garage/deploy/garage//garage bucket info tatkovagradina"] = string(mtFixture(t, "garage-bucket-info.txt"))
	if got, err := mtGarageBucketSize(context.Background(), kube, "tatkovagradina"); err != nil || got != size {
		t.Fatalf("%d %v", got, err)
	}
	if _, err := mtParseGarageBucketSize("nothing here"); err == nil {
		t.Fatal("no size line must fail")
	}
}
