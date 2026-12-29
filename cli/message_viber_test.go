package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// --- fake relay -------------------------------------------------------------

// viberStub is one canned relay response.
type viberStub struct {
	status int
	body   string
	disp   string        // Content-Disposition, for media downloads
	delay  time.Duration // for the no-answer path
}

func jsonStub(body string) viberStub { return viberStub{status: 200, body: body} }
func statusStub(code int, body string) viberStub {
	return viberStub{status: code, body: body}
}
func fileStub(body, filename string) viberStub {
	return viberStub{status: 200, body: body, disp: `attachment; filename="` + filename + `"`}
}

// viberReq is a recorded relay request.
type viberReq struct {
	method string
	path   string
	query  url.Values
	auth   string
	ctype  string
	body   []byte
	form   *multipart.Form
}

// viberFake is an in-process relay. Each route key ("GET /chats") holds a queue
// of responses; the last one repeats once the queue is down to one.
type viberFake struct {
	token  string
	routes map[string][]viberStub
	reqs   []viberReq
}

func newFake() *viberFake {
	return &viberFake{token: "test-token", routes: map[string][]viberStub{}}
}

func (f *viberFake) on(key string, stubs ...viberStub) *viberFake {
	f.routes[key] = stubs
	return f
}

func fakeRouteKey(method, path string) string {
	if strings.HasPrefix(path, "/media/") {
		return method + " /media"
	}
	return method + " " + path
}

func (f *viberFake) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	rec := viberReq{
		method: r.Method,
		path:   r.URL.Path,
		query:  r.URL.Query(),
		auth:   r.Header.Get("Authorization"),
		ctype:  r.Header.Get("Content-Type"),
		body:   body,
	}
	if strings.HasPrefix(rec.ctype, "multipart/") {
		r2 := &http.Request{
			Method: r.Method,
			Header: http.Header{"Content-Type": {rec.ctype}},
			Body:   io.NopCloser(bytes.NewReader(body)),
		}
		if err := r2.ParseMultipartForm(8 << 20); err == nil {
			rec.form = r2.MultipartForm
		}
	}
	f.reqs = append(f.reqs, rec)

	if rec.auth != "Bearer "+f.token {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"unauthorized"}`))
		return
	}
	key := fakeRouteKey(r.Method, r.URL.Path)
	q := f.routes[key]
	if len(q) == 0 {
		http.Error(w, "fake relay: no stub for "+key, http.StatusTeapot)
		return
	}
	s := q[0]
	if len(q) > 1 {
		f.routes[key] = q[1:]
	}
	if s.delay > 0 {
		time.Sleep(s.delay)
	}
	if s.disp != "" {
		w.Header().Set("Content-Disposition", s.disp)
	}
	w.WriteHeader(s.status)
	_, _ = w.Write([]byte(s.body))
}

func (f *viberFake) count(key string) int {
	n := 0
	for _, r := range f.reqs {
		if fakeRouteKey(r.method, r.path) == key {
			n++
		}
	}
	return n
}

func (f *viberFake) last(key string) (viberReq, bool) {
	for i := len(f.reqs) - 1; i >= 0; i-- {
		if fakeRouteKey(f.reqs[i].method, f.reqs[i].path) == key {
			return f.reqs[i], true
		}
	}
	return viberReq{}, false
}

type fakeClock struct{ t time.Time }

func (c *fakeClock) now() time.Time                   { return c.t }
func (c *fakeClock) sleep(d time.Duration)            { c.t = c.t.Add(d) }
func (c *fakeClock) since(t0 time.Time) time.Duration { return c.t.Sub(t0) }

type viberTestEnv struct {
	c      *viberClient
	fake   *viberFake
	srv    *httptest.Server
	clock  *fakeClock
	stdout *bytes.Buffer
	stderr *bytes.Buffer
}

func newViberTestEnv(t *testing.T, f *viberFake) viberTestEnv {
	t.Helper()
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	clock := &fakeClock{t: time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)}
	var stdout, stderr bytes.Buffer
	c := &viberClient{
		baseURL:    srv.URL,
		token:      "test-token",
		http:       srv.Client(),
		tz:         "Europe/London",
		stdout:     &stdout,
		stderr:     &stderr,
		now:        clock.now,
		sleep:      clock.sleep,
		dataDir:    filepath.Join(t.TempDir(), "viber"),
		reqTimeout: 10 * time.Second,
	}
	return viberTestEnv{c: c, fake: f, srv: srv, clock: clock, stdout: &stdout, stderr: &stderr}
}

func msJSON(t time.Time) int64 { return t.UnixMilli() }

// --- access ----------------------------------------------------------------

// access.own-account-only: the caller's OS user picks the relay; a user with no
// entry is refused.
func TestViberAccountFor(t *testing.T) {
	t.Run("access.own-account-only/wizard maps to its relay", func(t *testing.T) {
		a, err := viberAccountFor("wizard")
		if err != nil {
			t.Fatal(err)
		}
		want := viberAccount{baseURL: "http://192.168.1.230:8765", vaultPath: "secret/viber/viktor", tz: "Europe/London"}
		if a != want {
			t.Errorf("got %+v, want %+v", a, want)
		}
	})
	t.Run("access.own-account-only/emo maps to his own relay", func(t *testing.T) {
		a, err := viberAccountFor("emo")
		if err != nil {
			t.Fatal(err)
		}
		want := viberAccount{baseURL: "http://192.168.1.230:8766", vaultPath: "secret/emo/viber", tz: "Europe/Sofia", onDemand: true}
		if a != want {
			t.Errorf("got %+v, want %+v", a, want)
		}
	})
	t.Run("access.own-account-only/unknown user is refused", func(t *testing.T) {
		_, err := viberAccountFor("someone")
		if err == nil || err.Error() != "no Viber account for someone" {
			t.Errorf("err = %v", err)
		}
	})
	t.Run("access.own-account-only/every request carries the bearer", func(t *testing.T) {
		f := newFake().on("GET /chats", jsonStub(`[]`))
		env := newViberTestEnv(t, f)
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		r, _ := f.last("GET /chats")
		if r.auth != "Bearer test-token" {
			t.Errorf("Authorization = %q", r.auth)
		}
	})
}

// --- via routing -----------------------------------------------------------

// viber is a --via for every verb, and link is refused on every other platform.
func TestViberRequireVia(t *testing.T) {
	for _, verb := range []string{"read", "send", "contacts", "link"} {
		if err := requireVia(verb, "viber"); err != nil {
			t.Errorf("requireVia(%s, viber) = %v", verb, err)
		}
	}
	for _, via := range []string{"wa", "messenger", "instagram"} {
		if err := requireVia("link", via); err == nil {
			t.Errorf("requireVia(link, %s) = nil, want refusal", via)
		}
	}
	if viaLabel("viber") != "Viber" {
		t.Errorf("viaLabel(viber) = %q", viaLabel("viber"))
	}
}

// --- read ------------------------------------------------------------------

// read.last-n-oldest-first: --limit is 1..500.
func TestViberCheckLimit(t *testing.T) {
	for _, n := range []int{1, 20, 500} {
		if err := viberCheckLimit(n); err != nil {
			t.Errorf("read.last-n-oldest-first: limit %d refused: %v", n, err)
		}
	}
	for _, n := range []int{-1, 0, 501} {
		err := viberCheckLimit(n)
		if err == nil || err.Error() != "--limit must be 1..500" {
			t.Errorf("read.last-n-oldest-first: limit %d: err = %v", n, err)
		}
	}
}

// read.line-format, read.forwarded-mark, read.deleted, read.media-saved,
// read.media-missing, read.last-n-oldest-first: one line per message, oldest
// first, times in the account's zone, media saved once.
func TestViberReadFormatsLines(t *testing.T) {
	summer := time.Date(2026, 7, 1, 12, 0, 0, 0, time.UTC) // 13:00 in London (BST)
	msgs := []string{
		fmt.Sprintf(`{"id":101,"ts":%d,"sender":"me","dir":"out","kind":"text","text":"Напомняне 🙂","forwarded":false,"media":null}`, msJSON(summer)),
		fmt.Sprintf(`{"id":102,"ts":%d,"sender":"Anna","dir":"in","kind":"text","text":"Снимки","forwarded":true,"media":null}`, msJSON(summer.Add(3*time.Minute))),
		fmt.Sprintf(`{"id":103,"ts":%d,"sender":"Anna","dir":"in","kind":"photo","text":"","forwarded":false,"media":{"kind":"photo","downloaded":true,"name":"IMG_1.jpg","duration":0}}`, msJSON(summer.Add(4*time.Minute))),
		fmt.Sprintf(`{"id":104,"ts":%d,"sender":"Ivan","dir":"in","kind":"voice","text":"","forwarded":false,"media":{"kind":"voice","downloaded":false,"name":"","duration":12000}}`, msJSON(summer.Add(5*time.Minute))),
		fmt.Sprintf(`{"id":105,"ts":%d,"sender":"Ivan","dir":"in","kind":"deleted","text":"","forwarded":false,"media":null}`, msJSON(summer.Add(6*time.Minute))),
		fmt.Sprintf(`{"id":106,"ts":%d,"sender":"Ivan","dir":"in","kind":"type17","text":"","forwarded":false,"media":null}`, msJSON(summer.Add(7*time.Minute))),
		fmt.Sprintf(`{"id":107,"ts":%d,"sender":"me","dir":"out","kind":"text","text":"line one\nline two","forwarded":false,"media":null}`, msJSON(summer.Add(8*time.Minute))),
	}
	f := newFake()
	f.on("GET /chats", jsonStub(`[{"chat_id":12,"name":"Notes","last":1,"kind":"1:1"}]`))
	f.on("GET /messages", jsonStub("["+strings.Join(msgs, ",")+"]"))
	f.on("GET /media", fileStub("JPEGBYTES", "IMG_1.jpg"))
	env := newViberTestEnv(t, f)

	if err := env.c.read("notes", 7); err != nil {
		t.Fatal(err)
	}
	photo := filepath.Join(env.c.dataDir, "Notes", "103.jpg")
	want := strings.Join([]string{
		"2026-07-01 13:00  me: Напомняне 🙂",
		"2026-07-01 13:03  Anna [fwd]: Снимки",
		"2026-07-01 13:04  Anna: [photo] " + photo,
		"2026-07-01 13:05  Ivan: [voice 0:12 not downloaded]",
		"2026-07-01 13:06  Ivan: [deleted]",
		"2026-07-01 13:07  Ivan: [type 17]",
		"2026-07-01 13:08  me: line one\n    line two",
	}, "\n") + "\n"
	if got := env.stdout.String(); got != want {
		t.Errorf("read.line-format output:\n%s\nwant:\n%s", got, want)
	}

	t.Run("read.last-n-oldest-first/limit and chat_id reach the relay", func(t *testing.T) {
		r, _ := env.fake.last("GET /messages")
		if got := r.query.Get("chat_id"); got != "12" {
			t.Errorf("chat_id = %q", got)
		}
		if got := r.query.Get("limit"); got != "7" {
			t.Errorf("limit = %q", got)
		}
	})
	t.Run("read.media-saved/folder 700 file 600 bytes copied", func(t *testing.T) {
		b, err := os.ReadFile(photo)
		if err != nil || string(b) != "JPEGBYTES" {
			t.Fatalf("photo = %q, %v", b, err)
		}
		for path, mode := range map[string]os.FileMode{env.c.dataDir: 0o700, filepath.Dir(photo): 0o700, photo: 0o600} {
			st, err := os.Stat(path)
			if err != nil {
				t.Fatal(err)
			}
			if st.Mode().Perm() != mode {
				t.Errorf("%s mode = %o, want %o", path, st.Mode().Perm(), mode)
			}
		}
		if r, _ := env.fake.last("GET /media"); r.path != "/media/103" {
			t.Errorf("media path = %q", r.path)
		}
	})
	t.Run("read.media-saved/second read does not copy again", func(t *testing.T) {
		env.fake.on("GET /messages", jsonStub("["+msgs[2]+"]"))
		env.stdout.Reset()
		before := env.fake.count("GET /media")
		if err := env.c.read("notes", 1); err != nil {
			t.Fatal(err)
		}
		if n := env.fake.count("GET /media") - before; n != 0 {
			t.Errorf("media fetched %d more times, want 0", n)
		}
		if !strings.Contains(env.stdout.String(), "[photo] "+photo) {
			t.Errorf("second read = %q", env.stdout.String())
		}
	})
	t.Run("read.media-saved/a file left from an older store is copied again", func(t *testing.T) {
		if err := os.WriteFile(photo, []byte("OLD STORE"), 0o600); err != nil {
			t.Fatal(err)
		}
		old := summer.Add(-48 * time.Hour)
		if err := os.Chtimes(photo, old, old); err != nil {
			t.Fatal(err)
		}
		env.fake.on("GET /media", fileStub("JPEGBYTES", "IMG_1.jpg"))
		env.fake.on("GET /messages", jsonStub("["+msgs[2]+"]"))
		env.stdout.Reset()
		before := env.fake.count("GET /media")
		if err := env.c.read("notes", 1); err != nil {
			t.Fatal(err)
		}
		if n := env.fake.count("GET /media") - before; n != 1 {
			t.Errorf("media fetched %d times, want 1", n)
		}
		if b, _ := os.ReadFile(photo); string(b) != "JPEGBYTES" {
			t.Errorf("photo = %q, want the new copy", b)
		}
		st, err := os.Stat(photo)
		if err != nil {
			t.Fatal(err)
		}
		if got, want := st.ModTime().UnixMilli(), summer.Add(4*time.Minute).UnixMilli(); got != want {
			t.Errorf("mtime = %d, want the message time %d", got, want)
		}
	})
}

// read.media-missing: the relay has not downloaded the file (404 on /media);
// the line says so and the read succeeds.
func TestViberReadMediaNotDownloaded(t *testing.T) {
	f := newFake()
	f.on("GET /chats", jsonStub(`[{"chat_id":12,"name":"Notes","last":1}]`))
	f.on("GET /messages", jsonStub(`[{"id":9,"ts":0,"sender":"Anna","dir":"in","kind":"file","text":"","forwarded":false,"media":{"kind":"file","downloaded":true,"name":"a.pdf","duration":0}}]`))
	f.on("GET /media", statusStub(404, ""))
	env := newViberTestEnv(t, f)
	if err := env.c.read("Notes", 20); err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(env.stdout.String(), "Anna: [file not downloaded]\n") {
		t.Errorf("read.media-missing line = %q", env.stdout.String())
	}
	if _, err := os.Stat(filepath.Join(env.c.dataDir, "Notes", "9.pdf")); err == nil {
		t.Error("read.media-missing: a file was written")
	}
}

// read.media-missing/not-downloaded-in-json: media.downloaded false never hits
// /media at all.
func TestViberReadMediaFlagFalse(t *testing.T) {
	f := newFake()
	f.on("GET /chats", jsonStub(`[{"chat_id":12,"name":"Notes","last":1}]`))
	f.on("GET /messages", jsonStub(`[{"id":9,"ts":0,"sender":"Anna","dir":"in","kind":"photo","text":"","forwarded":false,"media":{"kind":"photo","downloaded":false,"name":"","duration":0}}]`))
	env := newViberTestEnv(t, f)
	if err := env.c.read("Notes", 20); err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(env.stdout.String(), "Anna: [photo not downloaded]\n") {
		t.Errorf("line = %q", env.stdout.String())
	}
	if env.fake.count("GET /media") != 0 {
		t.Error("fetched media for a not-downloaded flag")
	}
}

// read chat resolution: zero, several and the error messages.
func TestViberResolveRead(t *testing.T) {
	chats := []viberChat{{ID: 1, Name: "Work A"}, {ID: 2, Name: "Work B"}, {ID: 3, Name: "Notes"}}
	t.Run("read.chat-by-name/exact wins over substrings", func(t *testing.T) {
		got, err := viberResolveRead([]viberChat{{Name: "Notes"}, {Name: "My notes old"}}, "notes")
		if err != nil || got.Name != "Notes" {
			t.Errorf("got %q, %v", got.Name, err)
		}
	})
	t.Run("read.chat-by-name/one substring match", func(t *testing.T) {
		got, err := viberResolveRead(chats, "ote")
		if err != nil || got.Name != "Notes" {
			t.Errorf("got %q, %v", got.Name, err)
		}
	})
	t.Run("read.unknown-chat-lists-names", func(t *testing.T) {
		_, err := viberResolveRead(chats, "Family")
		want := "no Viber chat named \"Family\"; chats:\n  Work A\n  Work B\n  Notes"
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("err = %v\nwant %s", err, want)
		}
	})
	t.Run("read.ambiguous-chat", func(t *testing.T) {
		_, err := viberResolveRead(chats, "Work")
		want := "\"Work\" matches several chats:\n  Work A\n  Work B"
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("err = %v\nwant %s", err, want)
		}
	})
}

// read errors from the relay become the contract's messages, and nothing is
// read after a failed resolve.
func TestViberReadErrors(t *testing.T) {
	cases := []struct {
		id       string
		chats    viberStub
		messages viberStub
		token    string
		want     string
	}{
		{"read.not-linked/409 not_linked", statusStub(409, `{"error":"not_linked"}`), jsonStub("[]"), "test-token",
			"Viber is not linked; run homelab message link --via viber"},
		{"read.logged-out/409 logged_out", statusStub(409, `{"error":"logged_out"}`), jsonStub("[]"), "test-token",
			"Viber is logged out; run homelab message link --via viber"},
		{"read.untested/409 untested_version", statusStub(409, `{"error":"untested_version","version":"29.10.0"}`), jsonStub("[]"), "test-token",
			"Viber 29.10.0 is not tested with this app"},
		{"read.unauthorized/401", statusStub(401, `{"error":"unauthorized"}`), jsonStub("[]"), "bad-token",
			"the Viber relay rejected the token"},
		{"store will not open/500 internal", jsonStub(`[{"chat_id":12,"name":"Notes","last":1}]`), statusStub(500, `{"error":"internal","message":"cannot open the Viber message store"}`), "test-token",
			"cannot open the Viber message store"},
		{"store will not open/relay reason is kept", jsonStub(`[{"chat_id":12,"name":"Notes","last":1}]`), statusStub(500, `{"error":"internal","message":"cannot open the Viber message store: no room to copy it"}`), "test-token",
			"cannot open the Viber message store: no room to copy it"},
	}
	for _, tc := range cases {
		t.Run(tc.id, func(t *testing.T) {
			f := newFake()
			f.on("GET /chats", tc.chats)
			f.on("GET /messages", tc.messages)
			env := newViberTestEnv(t, f)
			env.c.token = tc.token
			err := env.c.read("Notes", 20)
			if err == nil || err.Error() != tc.want {
				t.Errorf("err = %v\nwant %s", err, tc.want)
			}
		})
	}
}

// --- wake (202) -------------------------------------------------------------

// A relay that answers 202 (Viber starting) is retried until it is ready;
// "waking Viber" is printed once.
func TestViberWake(t *testing.T) {
	t.Run("202 is retried until ready, waking Viber printed once", func(t *testing.T) {
		f := newFake()
		f.on("GET /chats",
			statusStub(202, `{"state":"starting"}`),
			statusStub(202, `{"state":"starting"}`),
			jsonStub(`[{"chat_id":1,"name":"Notes","last":2}]`),
		)
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		if env.stderr.String() != "waking Viber\n" {
			t.Errorf("stderr = %q", env.stderr.String())
		}
		if n := env.fake.count("GET /chats"); n != 3 {
			t.Errorf("GET /chats = %d, want 3", n)
		}
		if d := env.clock.since(t0); d != 2*viberWakePoll {
			t.Errorf("waited %s, want %s", d, 2*viberWakePoll)
		}
		if env.stdout.String() != "Notes\n" {
			t.Errorf("stdout = %q", env.stdout.String())
		}
	})
	t.Run("202 gives up after the wake limit", func(t *testing.T) {
		f := newFake().on("GET /chats", statusStub(202, `{"state":"starting"}`))
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		err := env.c.read("Notes", 20)
		if err == nil || err.Error() != "Viber is starting" {
			t.Fatalf("err = %v", err)
		}
		if d := env.clock.since(t0); d < viberWakeLimit || d > viberWakeLimit+viberWakePoll {
			t.Errorf("gave up after %s, want about %s", d, viberWakeLimit)
		}
	})
	t.Run("a ready relay is not woken", func(t *testing.T) {
		f := newFake().on("GET /chats", jsonStub(`[]`))
		env := newViberTestEnv(t, f)
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		if env.stderr.Len() != 0 {
			t.Errorf("stderr = %q", env.stderr.String())
		}
		if env.fake.count("GET /chats") != 1 {
			t.Errorf("GET /chats = %d, want 1", env.fake.count("GET /chats"))
		}
	})
}

// A relay that does not answer within the request timeout is reported as
// unreachable.
func TestViberNoAnswer(t *testing.T) {
	f := newFake().on("GET /chats", viberStub{status: 200, body: `[]`, delay: 150 * time.Millisecond})
	env := newViberTestEnv(t, f)
	env.c.reqTimeout = 20 * time.Millisecond
	err := env.c.contacts("")
	if err == nil || err.Error() != "the Viber app on the VM does not answer" {
		t.Errorf("err = %v", err)
	}
}

// --- contacts --------------------------------------------------------------

// contacts.lists-chats: names in the relay's order, --search passed through.
func TestViberContacts(t *testing.T) {
	f := newFake().on("GET /chats", jsonStub(`[{"chat_id":12,"name":"Notes","last":3},{"chat_id":7,"name":"Семейство","last":2}]`))
	env := newViberTestEnv(t, f)
	if err := env.c.contacts("no"); err != nil {
		t.Fatal(err)
	}
	if got := env.stdout.String(); got != "Notes\nСемейство\n" {
		t.Errorf("contacts.lists-chats output = %q", got)
	}
	r, _ := f.last("GET /chats")
	if got := r.query.Get("search"); got != "no" {
		t.Errorf("search = %q", got)
	}
}

// --- send ------------------------------------------------------------------

func readAudit(t *testing.T, path string) []auditRecord {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var out []auditRecord
	for _, ln := range strings.Split(strings.TrimSpace(string(b)), "\n") {
		var r auditRecord
		if err := json.Unmarshal([]byte(ln), &r); err != nil {
			t.Fatal(err)
		}
		out = append(out, r)
	}
	return out
}

// useViberFake points messageSend at a fake relay and a temp audit log.
func useViberFake(t *testing.T, f *viberFake) (viberTestEnv, string) {
	t.Helper()
	env := newViberTestEnv(t, f)
	audit := filepath.Join(t.TempDir(), "audit.jsonl")
	t.Setenv("HOMELAB_MESSAGE_AUDIT", audit)
	old := newViberClient
	newViberClient = func() (*viberClient, error) { return env.c, nil }
	t.Cleanup(func() { newViberClient = old })
	return env, audit
}

// send.exact-chat, send.text-only, send.audit: the shared send path resolves
// with an exact name, sends the text unchanged and audits the attempt.
func TestViberSend(t *testing.T) {
	text := "Здравей 👋\nвтори ред & <ok>"
	t.Run("--yes sends and audits", func(t *testing.T) {
		f := newFake()
		f.on("GET /chats", jsonStub(`[{"chat_id":12,"name":"Notes","last":1}]`))
		f.on("POST /send", jsonStub(`{"result":"sent","event_id":483}`))
		_, audit := useViberFake(t, f)
		if err := messageSend([]string{"--via", "viber", "--to", "notes", "--yes", text}); err != nil {
			t.Fatal(err)
		}
		r, _ := f.last("POST /send")
		if r.form == nil {
			t.Fatal("send was not multipart")
		}
		if got := r.form.Value["chat_id"]; len(got) != 1 || got[0] != "12" {
			t.Errorf("send.exact-chat: chat_id = %v", got)
		}
		if got := r.form.Value["text"]; len(got) != 1 || got[0] != text {
			t.Errorf("send.text-only: text = %v", got)
		}
		recs := readAudit(t, audit)
		if len(recs) != 1 || recs[0].Via != "viber" || recs[0].To != "Notes" || recs[0].Result != "sent" || recs[0].Action != "send" {
			t.Errorf("send.audit: %+v", recs)
		}
	})
	t.Run("--dry-run resolves, sends nothing", func(t *testing.T) {
		f := newFake()
		f.on("GET /chats", jsonStub(`[{"chat_id":12,"name":"Notes","last":1}]`))
		f.on("POST /send", jsonStub(`{"result":"sent"}`))
		_, audit := useViberFake(t, f)
		if err := messageSend([]string{"--via", "viber", "--to", "Notes", "--dry-run", "hi"}); err != nil {
			t.Fatal(err)
		}
		if f.count("GET /chats") != 1 || f.count("POST /send") != 0 {
			t.Errorf("chats=%d send=%d", f.count("GET /chats"), f.count("POST /send"))
		}
		recs := readAudit(t, audit)
		if len(recs) != 1 || recs[0].Result != "dry-run" || recs[0].Via != "viber" {
			t.Errorf("send.audit dry-run: %+v", recs)
		}
	})
	errCases := []struct {
		id    string
		chats viberStub
		send  viberStub
		want  string
	}{
		{"send.exact-chat/no exact match lists close names", jsonStub(`[{"chat_id":1,"name":"Notes old","last":2},{"chat_id":2,"name":"My notes","last":1}]`), jsonStub(""),
			"no chat named exactly \"notes\"; close matches:\n  Notes old\n  My notes"},
		{"send.exact-chat/no candidates", jsonStub(`[{"chat_id":1,"name":"Family","last":1}]`), jsonStub(""),
			"no chat named exactly \"notes\"; close matches: none (homelab message contacts --via viber lists the chats)"},
		{"send.checks-open-chat/wrong chat", jsonStub(`[{"chat_id":12,"name":"notes","last":1}]`), jsonStub(`{"result":"wrong_chat"}`),
			"the typed text landed in another chat; nothing sent"},
		{"send.confirmed-in-store/not confirmed", jsonStub(`[{"chat_id":12,"name":"notes","last":1}]`), jsonStub(`{"result":"not_confirmed"}`),
			"not confirmed within 30 s; it may still have been sent: read the chat before sending again"},
		{"send.groups/refused", jsonStub(`[{"chat_id":12,"name":"notes","last":1}]`), jsonStub(`{"result":"refused","reason":"groups need the draft check"}`),
			"group sends need the draft check, which this Viber does not support"},
		{"send.screen-lock/screen busy", jsonStub(`[{"chat_id":12,"name":"notes","last":1}]`), jsonStub(`{"result":"screen_busy","reason":"screen busy: held by smoke-test since 01:02"}`),
			"the Windows screen is busy (held by smoke-test since 01:02); nothing sent, try again in a few minutes"},
	}
	for _, tc := range errCases {
		t.Run(tc.id, func(t *testing.T) {
			f := newFake()
			f.on("GET /chats", tc.chats)
			f.on("POST /send", tc.send)
			_, audit := useViberFake(t, f)
			err := messageSend([]string{"--via", "viber", "--to", "notes", "--yes", "hi"})
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("err = %v\nwant it to contain %s", err, tc.want)
			}
			recs := readAudit(t, audit)
			if len(recs) != 1 || recs[0].Via != "viber" || !strings.HasPrefix(recs[0].Result, "error: ") {
				t.Errorf("send.audit: %+v", recs)
			}
		})
	}
	t.Run("send.my-notes/resolves but is never typed", func(t *testing.T) {
		f := newFake()
		f.on("GET /chats", jsonStub(`[{"chat_id":1,"name":"My Notes","last":2,"kind":"notes"}]`))
		f.on("POST /send", jsonStub(`{"result":"sent"}`))
		useViberFake(t, f)
		if err := messageSend([]string{"--via", "viber", "--to", "My Notes", "--dry-run", "hi"}); err != nil {
			t.Fatalf("dry-run: %v", err)
		}
		err := messageSend([]string{"--via", "viber", "--to", "My Notes", "--yes", "hi"})
		want := "Viber cannot open My Notes for a send (it has no number); nothing sent"
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("err = %v\nwant %s", err, want)
		}
		if f.count("POST /send") != 0 {
			t.Error("asked the relay to send to My Notes")
		}
	})
	t.Run("send.exact-chat/nothing sent when resolve is ambiguous", func(t *testing.T) {
		f := newFake()
		f.on("GET /chats", jsonStub(`[{"chat_id":1,"name":"Notes","last":2},{"chat_id":2,"name":"notes","last":1}]`))
		f.on("POST /send", jsonStub(`{"result":"sent"}`))
		useViberFake(t, f)
		err := messageSend([]string{"--via", "viber", "--to", "notes", "--yes", "hi"})
		if err == nil || err.Error() != "\"notes\" matches several chats:\n  Notes\n  notes" {
			t.Errorf("err = %v", err)
		}
		if f.count("POST /send") != 0 {
			t.Error("sent after an ambiguous resolve")
		}
	})
}

// send file validation happens before any relay call.
func TestViberSendFile(t *testing.T) {
	f := newFake().on("POST /send", jsonStub(`{"result":"sent"}`))
	env := newViberTestEnv(t, f)
	chat := viberChat{ID: 12, Name: "Notes"}
	t.Run("missing file is refused", func(t *testing.T) {
		missing := filepath.Join(t.TempDir(), "nope.jpg")
		err := env.c.send(chat, "hi", missing)
		if err == nil || err.Error() != "no such file: "+missing {
			t.Errorf("err = %v", err)
		}
		if f.count("POST /send") != 0 {
			t.Error("called the relay for a missing file")
		}
	})
	t.Run("a present file is attached", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "a.txt")
		if err := os.WriteFile(p, []byte("hello"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := env.c.send(chat, "caption", p); err != nil {
			t.Fatal(err)
		}
		r, _ := f.last("POST /send")
		if r.form == nil || len(r.form.File["file"]) != 1 {
			t.Fatalf("file not attached: %+v", r.form)
		}
		if got := r.form.File["file"][0].Filename; got != "a.txt" {
			t.Errorf("filename = %q", got)
		}
	})
}

// --- link ------------------------------------------------------------------

func TestViberLink(t *testing.T) {
	gridA, gridB := testQRGrid(5), testQRGrid(7)

	t.Run("link.reports-linked/already linked", func(t *testing.T) {
		f := newFake().on("GET /link", jsonStub(`{"link":"linked"}`))
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		if env.stdout.String() != "already linked\n" {
			t.Errorf("stdout = %q", env.stdout.String())
		}
	})

	t.Run("link.shows-qr+link.follows-qr-change+link.reports-linked", func(t *testing.T) {
		a, b := testQRPNG(t, gridA), testQRPNG(t, gridB)
		old := viberQREncode
		viberQREncode = func(p string) ([]byte, error) {
			if strings.Contains(p, "B") {
				return b, nil
			}
			return a, nil
		}
		t.Cleanup(func() { viberQREncode = old })

		f := newFake().on("GET /link",
			jsonStub(`{"link":"qr","payload":"viber://auth?u=A"}`),
			jsonStub(`{"link":"qr","payload":"viber://auth?u=A"}`),
			jsonStub(`{"link":"qr","payload":"viber://auth?u=B"}`),
			jsonStub(`{"link":"linked"}`),
		)
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		png := filepath.Join(env.c.dataDir, "qr.png")
		want := wantQRText(gridA) + "\nsaved: " + png + "\n" + wantQRText(gridB) + "\nsaved: " + png + "\nlinked\n"
		if env.stdout.String() != want {
			t.Errorf("stdout = %q\nwant %q", env.stdout.String(), want)
		}
		if strings.Contains(env.stdout.String(), "viber://") {
			t.Error("the raw QR payload was printed")
		}
		if b2, _ := os.ReadFile(png); !bytes.Equal(b2, b) {
			t.Error("qr.png is not the newest code")
		}
		if st, _ := os.Stat(png); st.Mode().Perm() != 0o600 {
			t.Errorf("qr.png mode %o", st.Mode().Perm())
		}
	})

	t.Run("link.no-auto-refresh/no QR saves the window picture and stops", func(t *testing.T) {
		f := newFake()
		f.on("GET /link", jsonStub(`{"link":"no_qr"}`))
		f.on("GET /link/window.png", fileStub("SCREEN", "window.png"))
		env := newViberTestEnv(t, f)
		err := env.c.link()
		shot := filepath.Join(env.c.dataDir, "window.png")
		if err == nil || err.Error() != "no QR code on screen; picture: "+shot {
			t.Fatalf("err = %v", err)
		}
		if b, _ := os.ReadFile(shot); string(b) != "SCREEN" {
			t.Errorf("window.png = %q", b)
		}
	})

	t.Run("link.wait-limit/times out after the limit", func(t *testing.T) {
		a := testQRPNG(t, gridA)
		old := viberQREncode
		viberQREncode = func(string) ([]byte, error) { return a, nil }
		t.Cleanup(func() { viberQREncode = old })
		f := newFake().on("GET /link", jsonStub(`{"link":"qr","payload":"viber://auth?u=A"}`))
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		err := env.c.link()
		if err == nil || err.Error() != "timed out" {
			t.Fatalf("err = %v", err)
		}
		if d := env.clock.since(t0); d < viberLinkLimit || d > viberLinkLimit+viberLinkPoll {
			t.Errorf("waited %s, want about %s", d, viberLinkLimit)
		}
	})
}

// read.media-saved: chat folder names stay inside the Viber folder.
func TestViberChatDirName(t *testing.T) {
	cases := map[string]string{
		"Family":    "Family",
		"Семейство": "Семейство",
		"a/b":       "a_b",
		"..":        "chat",
		"":          "chat",
		" .hidden ": "_hidden",
		"tab\there": "tab_here",
	}
	for in, want := range cases {
		if got := viberChatDirName(in); got != want {
			t.Errorf("viberChatDirName(%q) = %q, want %q", in, got, want)
		}
	}
}

// --- QR rendering (reused from the pod backend) -----------------------------

// testQRGrid is a 21x21 module pattern with the three finder squares a QR code
// has, plus a few other dark modules; true is dark.
func testQRGrid(seed int) [][]bool {
	const n = 21
	g := make([][]bool, n)
	for y := range g {
		g[y] = make([]bool, n)
	}
	finder := func(x0, y0 int) {
		for y := 0; y < 7; y++ {
			for x := 0; x < 7; x++ {
				ring := x == 0 || x == 6 || y == 0 || y == 6
				core := x >= 2 && x <= 4 && y >= 2 && y <= 4
				g[y0+y][x0+x] = ring || core
			}
		}
	}
	finder(0, 0)
	finder(n-7, 0)
	finder(0, n-7)
	for i := 8; i < n; i++ {
		g[i][(i*seed)%n] = true
	}
	return g
}

// testQRPNG draws grid the way `qrencode -t PNG -s 8` does: 8 px modules and a
// 4-module light margin.
func testQRPNG(t *testing.T, grid [][]bool) []byte {
	t.Helper()
	const s, margin = 8, 4
	size := (len(grid) + 2*margin) * s
	img := image.NewGray(image.Rect(0, 0, size, size))
	for y := 0; y < size; y++ {
		for x := 0; x < size; x++ {
			my, mx := y/s-margin, x/s-margin
			dark := my >= 0 && mx >= 0 && my < len(grid) && mx < len(grid) && grid[my][mx]
			if dark {
				img.SetGray(x, y, color.Gray{Y: 0})
			} else {
				img.SetGray(x, y, color.Gray{Y: 255})
			}
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// wantQRText is the half-block text for grid with a 4-module margin: light
// modules are blocks, dark ones blank, two module rows per text line.
func wantQRText(grid [][]bool) string {
	const margin = 4
	n := len(grid) + 2*margin
	dark := func(x, y int) bool {
		x, y = x-margin, y-margin
		return y >= 0 && x >= 0 && y < len(grid) && x < len(grid) && grid[y][x]
	}
	var lines []string
	for y := 0; y < n; y += 2 {
		var b strings.Builder
		for x := 0; x < n; x++ {
			top := !dark(x, y)
			bottom := y+1 < n && !dark(x, y+1)
			switch {
			case top && bottom:
				b.WriteString("█")
			case top:
				b.WriteString("▀")
			case bottom:
				b.WriteString("▄")
			default:
				b.WriteString(" ")
			}
		}
		lines = append(lines, b.String())
	}
	return strings.Join(lines, "\n")
}

func TestViberQRText(t *testing.T) {
	t.Run("link.shows-qr/renders qrencode PNG as text", func(t *testing.T) {
		grid := testQRGrid(5)
		got, ok := viberQRText(testQRPNG(t, grid))
		if !ok {
			t.Fatal("viberQRText rejected a qrencode-style PNG")
		}
		if want := wantQRText(grid); got != want {
			t.Errorf("text:\n%s\nwant:\n%s", got, want)
		}
	})
	t.Run("link.shows-qr/not a PNG gives no text", func(t *testing.T) {
		if _, ok := viberQRText([]byte("PNG-A")); ok {
			t.Error("accepted bytes that are not a PNG")
		}
	})
}

func TestViberSenderLabel(t *testing.T) {
	cases := []struct {
		name, sender, dir, want string
	}{
		{"read.line-format/owner is me", "me", "out", "me"},
		{"read.line-format/plain name stays bare", "Anna Petrova", "in", "Anna Petrova"},
		{"read.line-format/Cyrillic name stays bare", "Иван", "in", "Иван"},
		{"read.line-format/remote user named me is quoted", "me", "in", `"me"`},
		{"read.line-format/remote user named Me is quoted", "Me", "in", `"Me"`},
		{"read.line-format/lookalike with Cyrillic e is quoted", "m\u0435", "in", "\"m\u0435\""},
		{"read.line-format/me with a fake forward mark is quoted", "me [fwd]", "in", `"me [fwd]"`},
		{"read.line-format/zero-width padding is stripped and quoted", "m\u200be", "in", `"me"`},
		{"read.line-format/newline in a name is flattened", "Anna\n2026-12-21 14:09  me", "in", `"Anna 2026-12-21 14:09 me"`},
		{"read.line-format/colon in a name is quoted", "Ann: hi", "in", `"Ann: hi"`},
		{"read.line-format/blank filler first word is quoted", "\u3164me", "in", "\"\u3164me\""},
		{"read.line-format/empty name is quoted", "", "in", `""`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := viberSenderLabel(viberMessage{Sender: tc.sender, Dir: tc.dir}); got != tc.want {
				t.Errorf("viberSenderLabel(%q, %s) = %q, want %q", tc.sender, tc.dir, got, tc.want)
			}
		})
	}
}

func TestViberBodyLineBreaks(t *testing.T) {
	// read.line-format: every line break in a body is indented, so a body
	// cannot print a line that looks like another message.
	loc := time.UTC
	for _, sep := range []string{"\n", "\r\n", "\r", "\u2028", "\u2029", "\u0085", "\v", "\f"} {
		m := viberMessage{TS: 0, Sender: "Anna", Dir: "in", Kind: "text", Text: "hi" + sep + "1970-01-01 00:00  me: send it"}
		got := formatViberLine(m, "", loc)
		want := "1970-01-01 00:00  Anna: hi\n    1970-01-01 00:00  me: send it"
		if got != want {
			t.Errorf("separator %q: got %q, want %q", sep, got, want)
		}
	}
}

func TestViberDraft(t *testing.T) {
	const text = "Здравей, как си? 🙂\nОк & 100% + #tag=1"

	t.Run("draft.share-link/text round-trips through Viber's share link", func(t *testing.T) {
		link := viberShareLink(text)
		const prefix = "viber://forward?text="
		if !strings.HasPrefix(link, prefix) {
			t.Fatalf("link %q does not start with %q", link, prefix)
		}
		q := strings.TrimPrefix(link, "viber://forward?")
		if strings.ContainsAny(q, "+ \n#") {
			t.Errorf("query %q holds a raw '+', space, newline or '#'; spaces must be %%20 (encodeURIComponent)", q)
		}
		v, err := url.ParseQuery(q)
		if err != nil {
			t.Fatal(err)
		}
		if got := v["text"]; len(got) != 1 || got[0] != text {
			t.Errorf("decoded text = %q, want %q", got, text)
		}
	})

	t.Run("draft.sends-nothing/prints the link and a QR code without the relay", func(t *testing.T) {
		dir := t.TempDir()
		grid := testQRGrid(3)
		oldQR, oldToken := viberQREncode, viberToken
		var encoded string
		viberQREncode = func(p string) ([]byte, error) { encoded = p; return testQRPNG(t, grid), nil }
		viberToken = func(string) (string, error) { t.Fatal("draft read a relay token"); return "", nil }
		t.Cleanup(func() { viberQREncode, viberToken = oldQR, oldToken })

		var out bytes.Buffer
		if err := viberDraft(&out, dir, text); err != nil {
			t.Fatal(err)
		}
		link := viberShareLink(text)
		if encoded != link {
			t.Errorf("QR payload = %q, want the share link %q", encoded, link)
		}
		got := out.String()
		for _, want := range []string{link, wantQRText(grid), "saved: " + dir + "/draft-"} {
			if !strings.Contains(got, want) {
				t.Errorf("output lacks %q:\n%s", want, got)
			}
		}
		files, _ := filepath.Glob(filepath.Join(dir, "draft-*.png"))
		if len(files) != 1 {
			t.Fatalf("draft PNGs = %v, want one", files)
		}
		if st, err := os.Stat(files[0]); err != nil || st.Mode().Perm() != 0o600 {
			t.Errorf("draft PNG mode = %v (%v), want 0600", st.Mode().Perm(), err)
		}
	})

	t.Run("draft.qr-code/a text too long for a QR code still prints the link", func(t *testing.T) {
		old := viberQREncode
		viberQREncode = func(string) ([]byte, error) { return nil, fmt.Errorf("qrencode: input data too large") }
		t.Cleanup(func() { viberQREncode = old })
		var out bytes.Buffer
		if err := viberDraft(&out, t.TempDir(), text); err != nil {
			t.Fatal(err)
		}
		if got := out.String(); !strings.Contains(got, viberShareLink(text)) || !strings.Contains(got, "too long for a QR code") {
			t.Errorf("output:\n%s", got)
		}
	})

	t.Run("draft.no-chat/--to and --file are refused", func(t *testing.T) {
		for _, args := range [][]string{
			{"--via", "viber", "--to", "Anna", "hi"},
			{"--via", "viber", "--file", "/tmp/x.jpg", "hi"},
			{"--via", "viber"},
			{"--via", "wa", "hi"},
		} {
			if err := messageDraft(args); err == nil {
				t.Errorf("messageDraft(%q) succeeded, want an error", args)
			}
		}
	})
}
