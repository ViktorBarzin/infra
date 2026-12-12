package main

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"

	"golang.org/x/net/webdav"
)

// fakeStore is the store's /all/ front: x/net/webdav, which rclone serve
// webdav is built on, behind the admin login.
type fakeStore struct {
	mu    sync.Mutex
	fs    webdav.FileSystem
	calls []string          // "METHOD path", in order
	fail  map[string]int    // "METHOD path" -> status to answer instead
	agent map[string]string // "METHOD path" -> User-Agent
}

func newFakeStore(t *testing.T, w *fleetWorld) *fakeStore {
	s := &fakeStore{fs: webdav.NewMemFS(), fail: map[string]int{}, agent: map[string]string{}}
	h := &webdav.Handler{Prefix: "/all", FileSystem: s.fs, LockSystem: webdav.NewMemLS()}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) {
		call := r.Method + " " + r.URL.Path
		s.mu.Lock()
		s.calls = append(s.calls, call)
		s.agent[call] = r.UserAgent()
		code := s.fail[call]
		s.mu.Unlock()
		if u, p, ok := r.BasicAuth(); !ok || u != "admin" || p != "SECRET-storeadmin" {
			rw.WriteHeader(http.StatusUnauthorized)
			return
		}
		if code != 0 {
			rw.WriteHeader(code)
			return
		}
		h.ServeHTTP(rw, r)
	}))
	t.Cleanup(srv.Close)
	w.kv.data[fleetBackupsPath]["url"] = srv.URL
	w.env.client = srv.Client()
	return s
}

func (s *fakeStore) read(t *testing.T, name string) []byte {
	t.Helper()
	f, err := s.fs.OpenFile(context.Background(), name, os.O_RDONLY, 0)
	if err != nil {
		t.Fatalf("store has no %s: %v", name, err)
	}
	defer f.Close()
	b, err := io.ReadAll(f)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// put stores a file in the fake store, making its folders.
func (s *fakeStore) put(t *testing.T, name, body string) {
	t.Helper()
	ctx := context.Background()
	dir := ""
	for _, part := range strings.Split(strings.Trim(filepath.Dir(name), "/"), "/") {
		dir += "/" + part
		if err := s.fs.Mkdir(ctx, dir, 0o755); err != nil && !os.IsExist(err) {
			t.Fatal(err)
		}
	}
	f, err := s.fs.OpenFile(ctx, name, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(f, body); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

// siteBackup stores one Home Assistant backup the way the webdav agent
// writes it: the tar and its metadata at the Site root.
func (s *fakeStore) siteBackup(t *testing.T, slug, base, name, instanceID string) {
	t.Helper()
	meta := `{"backup_id":"b1","name":"` + name + `","date":"2026-12-08T02:00:00+02:00","size":5,"protected":true,` +
		`"extra_metadata":{"instance_id":"` + instanceID + `","with_automatic_settings":true}}`
	s.put(t, "/sites/"+slug+"/"+base+".tar", "tar-x")
	s.put(t, "/sites/"+slug+"/"+base+".metadata.json", meta)
}

// goldenTar writes a Home Assistant backup tar: ./backup.json with meta
// (none when meta is ""), and a member that stands for the config archive.
func goldenTar(t *testing.T, name, meta, filler string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	tw := tar.NewWriter(f)
	add := func(n, body string) {
		if err := tw.WriteHeader(&tar.Header{Name: n, Mode: 0o644, Size: int64(len(body)), Typeflag: tar.TypeReg}); err != nil {
			t.Fatal(err)
		}
		if _, err := io.WriteString(tw, body); err != nil {
			t.Fatal(err)
		}
	}
	if meta != "" {
		add("./backup.json", meta)
	}
	add("./homeassistant.tar.gz", filler)
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	return path
}

const goldenMeta = `{"slug":"abc123","name":"Golden","date":"2026-12-01T10:00:00.123456+02:00","homeassistant":{"version":"2026.12.2"},"extra":{"instance_id":"x","with_automatic_settings":false}}`

var goldenSecrets = fleetGoldenSecrets{Key: "SECRET-goldkey", OwnerUsername: "golden-owner", OwnerPassword: "SECRET-ownerpw"}

func fileSHA(t *testing.T, path string) (string, int64) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:]), int64(len(b))
}

// golden.save: the tar, then current.json, then Vault, with the key and the
// owner login only in current.json and Vault.
func TestFleetGoldenSaveStoresTheBackupThenCurrentThenVault(t *testing.T) {
	w := newFleetWorld(t)
	store := newFakeStore(t, w)
	file := goldenTar(t, "golden.tar", goldenMeta, "config-bytes")
	sha, size := fileSHA(t, file)

	if err := fleetGoldenSave(w.env, file, goldenSecrets, "tester"); err != nil {
		t.Fatalf("save: %v\nstderr:\n%s", err, w.stderr)
	}
	wantCalls := []string{"MKCOL /all/golden/", "PUT /all/golden/" + sha + ".tar", "PUT /all/golden/current.json"}
	if !reflect.DeepEqual(store.calls, wantCalls) {
		t.Errorf("store calls\n got %v\nwant %v", store.calls, wantCalls)
	}
	for call, ua := range store.agent {
		if !strings.HasPrefix(ua, "homelab-cli/") {
			t.Errorf("%s sent User-Agent %q", call, ua)
		}
	}
	orig, _ := os.ReadFile(file)
	if got := store.read(t, "/golden/"+sha+".tar"); string(got) != string(orig) {
		t.Error("the stored tar differs from the file")
	}
	var cur map[string]any
	if err := json.Unmarshal(store.read(t, "/golden/current.json"), &cur); err != nil {
		t.Fatal(err)
	}
	wantCur := map[string]any{
		"sha256": sha, "key": "SECRET-goldkey", "owner_username": "golden-owner", "owner_password": "SECRET-ownerpw",
		"made_at": "2026-12-01T08:00:00Z", "saved_at": "2026-12-09T12:00:00Z", "saved_by": "tester",
	}
	if !reflect.DeepEqual(cur, wantCur) {
		t.Errorf("current.json\n got %v\nwant %v", cur, wantCur)
	}
	wantVault := map[string]string{
		"sha256": sha, "key": "SECRET-goldkey", "owner_username": "golden-owner", "owner_password": "SECRET-ownerpw",
		"saved_at": "2026-12-09T12:00:00Z", "saved_by": "tester",
	}
	if got := w.kv.data[fleetGoldenPath]; !reflect.DeepEqual(got, wantVault) {
		t.Errorf("Vault %s\n got %v\nwant %v", fleetGoldenPath, got, wantVault)
	}
	if !reflect.DeepEqual(w.kv.puts, []string{fleetGoldenPath}) {
		t.Errorf("Vault writes %v", w.kv.puts)
	}
	var out map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &out); err != nil {
		t.Fatalf("stdout %q: %v", w.stdout, err)
	}
	wantOut := map[string]any{"sha256": sha, "size_bytes": float64(size), "saved_at": "2026-12-09T12:00:00Z"}
	if !reflect.DeepEqual(out, wantOut) {
		t.Errorf("stdout %v, want %v", out, wantOut)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// golden.save: the newest saved is the current one; the old tar stays for a
// Box that is still provisioning from it.
// golden.existing-unchanged: a new golden backup leaves the old tar in place,
// so a Box mid-provisioning still finds its file, and touches no Box.
func TestFleetGoldenSaveTwiceReplacesCurrentAndKeepsTheOldTar(t *testing.T) {
	w := newFleetWorld(t)
	store := newFakeStore(t, w)
	first := goldenTar(t, "a.tar", goldenMeta, "one")
	second := goldenTar(t, "b.tar", goldenMeta, "two")
	sha1, _ := fileSHA(t, first)
	sha2, _ := fileSHA(t, second)
	if err := fleetGoldenSave(w.env, first, goldenSecrets, "tester"); err != nil {
		t.Fatal(err)
	}
	if err := fleetGoldenSave(w.env, second, goldenSecrets, "tester"); err != nil {
		t.Fatalf("second save: %v", err)
	}
	store.read(t, "/golden/"+sha1+".tar")
	var cur struct {
		SHA string `json:"sha256"`
	}
	if err := json.Unmarshal(store.read(t, "/golden/current.json"), &cur); err != nil || cur.SHA != sha2 {
		t.Errorf("current.json names %q (%v), want %s", cur.SHA, err, sha2)
	}
	if w.kv.data[fleetGoldenPath]["sha256"] != sha2 || w.kv.version[fleetGoldenPath] != 2 {
		t.Errorf("Vault holds %v at version %d", w.kv.data[fleetGoldenPath]["sha256"], w.kv.version[fleetGoldenPath])
	}
}

func TestFleetGoldenSaveMadeAtIsTheBackupRequestDate(t *testing.T) {
	w := newFleetWorld(t)
	store := newFakeStore(t, w)
	meta := `{"name":"Golden","date":"2026-12-01T10:00:00+02:00","extra":{"supervisor.backup_request_date":"2026-11-30T23:30:00.5-01:00"}}`
	if err := fleetGoldenSave(w.env, goldenTar(t, "g.tar", meta, "x"), goldenSecrets, "tester"); err != nil {
		t.Fatal(err)
	}
	var cur struct {
		MadeAt string `json:"made_at"`
	}
	if err := json.Unmarshal(store.read(t, "/golden/current.json"), &cur); err != nil || cur.MadeAt != "2026-12-01T00:30:00Z" {
		t.Errorf("made_at %q (%v)", cur.MadeAt, err)
	}
}

// golden.save: current.json goes up only after the tar, and Vault only after
// both; a failed current.json leaves Vault as it was.
func TestFleetGoldenSaveWritesVaultLast(t *testing.T) {
	w := newFleetWorld(t)
	store := newFakeStore(t, w)
	store.fail["PUT /all/golden/current.json"] = http.StatusInternalServerError
	err := fleetGoldenSave(w.env, goldenTar(t, "g.tar", goldenMeta, "x"), goldenSecrets, "tester")
	if err == nil || !strings.Contains(err.Error(), "500") || !strings.Contains(err.Error(), "current.json") {
		t.Fatalf("want a named HTTP 500, got %v", err)
	}
	if len(w.kv.puts) != 0 {
		t.Errorf("Vault written after a failed upload: %v", w.kv.puts)
	}
	assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
}

func TestFleetGoldenSaveWrongAdminPassword(t *testing.T) {
	w := newFleetWorld(t)
	newFakeStore(t, w)
	w.kv.data[fleetBackupsPath]["admin_password"] = "SECRET-wrong"
	err := fleetGoldenSave(w.env, goldenTar(t, "g.tar", goldenMeta, "x"), goldenSecrets, "tester")
	if err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("want a named HTTP 401, got %v", err)
	}
	if len(w.kv.puts) != 0 {
		t.Errorf("Vault written: %v", w.kv.puts)
	}
	assertNoSecrets(t, err.Error())
}

func TestFleetGoldenSaveRefusesAFileThatIsNoBackup(t *testing.T) {
	dir := t.TempDir()
	junk := filepath.Join(dir, "junk.tar")
	if err := os.WriteFile(junk, []byte("not a tar at all\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	gz := filepath.Join(dir, "backup.tar.gz")
	src, _ := os.ReadFile(goldenTar(t, "inner.tar", goldenMeta, "x"))
	f, _ := os.Create(gz)
	zw := gzip.NewWriter(f)
	_, _ = zw.Write(src)
	_ = zw.Close()
	_ = f.Close()
	for name, file := range map[string]string{
		"no backup.json": goldenTar(t, "g.tar", "", "x"),
		"junk":           junk,
		"gzip":           gz,
		"bad json":       goldenTar(t, "b.tar", "{", "x"),
		"no date":        goldenTar(t, "d.tar", `{"name":"x"}`, "x"),
	} {
		t.Run(name, func(t *testing.T) {
			w := newFleetWorld(t)
			store := newFakeStore(t, w)
			err := fleetGoldenSave(w.env, file, goldenSecrets, "tester")
			if err == nil || !strings.Contains(err.Error(), "not a Home Assistant backup") {
				t.Fatalf("got %v", err)
			}
			if len(store.calls) != 0 || len(w.kv.puts) != 0 {
				t.Errorf("store calls %v, Vault writes %v", store.calls, w.kv.puts)
			}
		})
	}
}

func TestFleetGoldenSaveNeedsTheStoreSecret(t *testing.T) {
	w := newFleetWorld(t)
	delete(w.kv.data[fleetBackupsPath], "admin_password")
	err := fleetGoldenSave(w.env, goldenTar(t, "g.tar", goldenMeta, "x"), goldenSecrets, "tester")
	if err == nil || !strings.Contains(err.Error(), fleetBackupsPath+"#admin_password") {
		t.Fatalf("got %v", err)
	}
	assertNoSecrets(t, err.Error())
}

// golden.save: the key and the login come on stdin, never in argv.
func TestParseFleetGoldenSecrets(t *testing.T) {
	got, err := parseFleetGoldenSecrets(strings.NewReader(`{"key":"k","owner_username":"u","owner_password":"p"}` + "\n"))
	if err != nil || got != (fleetGoldenSecrets{Key: "k", OwnerUsername: "u", OwnerPassword: "p"}) {
		t.Fatalf("got %+v %v", got, err)
	}
	for name, in := range map[string]string{
		"empty key":     `{"key":"","owner_username":"u","owner_password":"p"}`,
		"no password":   `{"key":"k","owner_username":"u"}`,
		"unknown field": `{"key":"k","owner_username":"u","owner_password":"p","extra":1}`,
		"not json":      `key=k`,
		"two objects":   `{"key":"k","owner_username":"u","owner_password":"p"}{}`,
		"nothing":       ``,
	} {
		if _, err := parseFleetGoldenSecrets(strings.NewReader(in)); err == nil {
			t.Errorf("%s: parsed without error", name)
		} else if strings.Contains(err.Error(), "SECRET") {
			t.Errorf("%s: error echoes input: %v", name, err)
		}
	}
}

func TestParseFleetGoldenSaveArgs(t *testing.T) {
	if f, err := parseFleetGoldenSaveArgs([]string{"golden.tar"}); err != nil || f != "golden.tar" {
		t.Fatalf("got %q %v", f, err)
	}
	for name, args := range map[string][]string{
		"none":  {},
		"two":   {"a.tar", "b.tar"},
		"--key": {"a.tar", "--key", "SECRET-k"},
		"stdin": {"-"},
	} {
		if _, err := parseFleetGoldenSaveArgs(args); err == nil {
			t.Errorf("%s: %v parsed without error", name, args)
		} else {
			assertNoSecrets(t, err.Error())
		}
	}
}

// golden.save: a Box provisioned from golden G restores G's config folder,
// and with it G's instance_id. Saving a new golden from the same Home
// Assistant must still work, so save reads no Site folder.
func TestFleetGoldenSaveAcceptsABackupWhoseInstanceIDASiteShares(t *testing.T) {
	w := newFleetWorld(t)
	store := newFakeStore(t, w)
	store.siteBackup(t, "sim1", "Automatic_backup_2026.12.2_2026-12-08_02.00_00000000", "Automatic backup 2026.12.2", "x")
	if err := fleetGoldenSave(w.env, goldenTar(t, "g.tar", goldenMeta, "x"), goldenSecrets, "tester"); err != nil {
		t.Fatalf("save: %v", err)
	}
	for _, c := range store.calls {
		if strings.HasPrefix(c, "PROPFIND ") || strings.HasPrefix(c, "GET ") {
			t.Errorf("save read the store: %s", c)
		}
	}
}

// backup.own-login: a golden that holds a backup location for the fleet
// store would give every Box that Site's login, so save says so once.
func TestFleetGoldenSaveWarnsAboutABackupLocationInTheGolden(t *testing.T) {
	w := newFleetWorld(t)
	newFakeStore(t, w)
	if err := fleetGoldenSave(w.env, goldenTar(t, "g.tar", goldenMeta, "x"), goldenSecrets, "tester"); err != nil {
		t.Fatalf("save: %v", err)
	}
	if n := strings.Count(w.stderr.String(), "must not hold a backup location for the fleet store"); n != 1 {
		t.Errorf("want the warning once on stderr, got %d:\n%s", n, w.stderr)
	}
}

// scriptedAsk answers prompts in order and records them.
type scriptedAsk struct {
	answers []string
	asked   []string
	secret  []bool
}

func (a *scriptedAsk) ask(prompt string, secret bool) (string, error) {
	a.asked = append(a.asked, prompt)
	a.secret = append(a.secret, secret)
	if len(a.answers) == 0 {
		return "", io.EOF
	}
	v := a.answers[0]
	a.answers = a.answers[1:]
	return v, nil
}

// golden.save: on a terminal the key and the owner password are asked twice
// with no echo, so a typo is never stored.
func TestAskFleetGoldenSecrets(t *testing.T) {
	a := &scriptedAsk{answers: []string{"SECRET-k", "SECRET-k", "owner", "SECRET-p", "SECRET-p"}}
	got, err := askFleetGoldenSecrets(a.ask)
	if err != nil || got != (fleetGoldenSecrets{Key: "SECRET-k", OwnerUsername: "owner", OwnerPassword: "SECRET-p"}) {
		t.Fatalf("got %+v %v", got, err)
	}
	if want := []bool{true, true, false, true, true}; !reflect.DeepEqual(a.secret, want) {
		t.Errorf("echo off per prompt %v, want %v (prompts %q)", a.secret, want, a.asked)
	}
	for name, tc := range map[string]struct {
		answers []string
		word    string
	}{
		"key typo":      {[]string{"SECRET-k", "SECRET-K", "owner", "SECRET-p", "SECRET-p"}, "key"},
		"password typo": {[]string{"SECRET-k", "SECRET-k", "owner", "SECRET-p", "SECRET-q"}, "password"},
		"empty user":    {[]string{"SECRET-k", "SECRET-k", "", "SECRET-p", "SECRET-p"}, "owner_username"},
		"empty key":     {[]string{"", "", "owner", "SECRET-p", "SECRET-p"}, "key"},
	} {
		_, err := askFleetGoldenSecrets((&scriptedAsk{answers: tc.answers}).ask)
		if err == nil || !strings.Contains(err.Error(), tc.word) {
			t.Errorf("%s: want an error naming %q, got %v", name, tc.word, err)
			continue
		}
		assertNoSecrets(t, err.Error())
	}
}
