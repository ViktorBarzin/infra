package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// --- fakes ------------------------------------------------------------------

type viberFakeResp struct {
	out string
	err error
}

type viberFakeCall struct {
	key   string
	args  []string
	stdin string
}

// viberFake stands in for kubectl. Each key holds a queue of answers; the
// last answer repeats once the queue is down to one.
type viberFake struct {
	resp  map[string][]viberFakeResp
	calls []viberFakeCall
}

func viberFakeKey(args []string) string {
	for i, a := range args {
		if a == "viber-helper" && i+1 < len(args) {
			return "helper:" + args[i+1]
		}
	}
	if len(args) >= 4 && args[2] == "get" && args[3] == "statefulset" {
		return "replicas"
	}
	if len(args) >= 4 && args[2] == "get" && args[3] == "pod" {
		return "ready"
	}
	if len(args) >= 3 && args[2] == "scale" {
		return "scale"
	}
	return strings.Join(args, " ")
}

func (f *viberFake) Run(stdin []byte, args ...string) ([]byte, error) {
	key := viberFakeKey(args)
	f.calls = append(f.calls, viberFakeCall{key: key, args: args, stdin: string(stdin)})
	q := f.resp[key]
	if len(q) == 0 {
		return nil, fmt.Errorf("fake kubectl: no answer for %s", key)
	}
	r := q[0]
	if len(q) > 1 {
		f.resp[key] = q[1:]
	}
	return []byte(r.out), r.err
}

func (f *viberFake) keys() []string {
	var ks []string
	for _, c := range f.calls {
		ks = append(ks, c.key)
	}
	return ks
}

func (f *viberFake) count(key string) int {
	n := 0
	for _, c := range f.calls {
		if c.key == key {
			n++
		}
	}
	return n
}

func (f *viberFake) call(key string) (viberFakeCall, bool) {
	for _, c := range f.calls {
		if c.key == key {
			return c, true
		}
	}
	return viberFakeCall{}, false
}

func ok(out string) viberFakeResp { return viberFakeResp{out: out} }

func helperErr(js string) viberFakeResp {
	return viberFakeResp{out: js + "\n", err: errors.New("exit status 1")}
}

// awakeFake is a running, linked pod; tests add or replace answers.
func awakeFake() *viberFake {
	return &viberFake{resp: map[string][]viberFakeResp{
		"replicas":      {ok("1")},
		"ready":         {ok("True")},
		"helper:status": {ok(`{"state":"linked","newest_event":482}`)},
	}}
}

type fakeClock struct{ t time.Time }

func (c *fakeClock) now() time.Time                   { return c.t }
func (c *fakeClock) sleep(d time.Duration)            { c.t = c.t.Add(d) }
func (c *fakeClock) since(t0 time.Time) time.Duration { return c.t.Sub(t0) }

type viberTestEnv struct {
	c      *viberClient
	fake   *viberFake
	clock  *fakeClock
	stdout *bytes.Buffer
	stderr *bytes.Buffer
}

func newViberTestEnv(t *testing.T, f *viberFake) viberTestEnv {
	t.Helper()
	acct, err := viberAccountFor("wizard")
	if err != nil {
		t.Fatal(err)
	}
	clock := &fakeClock{t: time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)}
	var stdout, stderr bytes.Buffer
	c := &viberClient{
		acct:    acct,
		run:     f,
		stdout:  &stdout,
		stderr:  &stderr,
		now:     clock.now,
		sleep:   clock.sleep,
		dataDir: filepath.Join(t.TempDir(), "viber"),
	}
	return viberTestEnv{c: c, fake: f, clock: clock, stdout: &stdout, stderr: &stderr}
}

func msJSON(t time.Time) int64 { return t.UnixMilli() }

// --- access ----------------------------------------------------------------

// access.own-account-only, access.one-pod-per-account: the caller's OS user
// picks the pod; a user with no entry is refused.
func TestViberAccountFor(t *testing.T) {
	t.Run("access.own-account-only/wizard maps to viber-viktor", func(t *testing.T) {
		a, err := viberAccountFor("wizard")
		if err != nil {
			t.Fatal(err)
		}
		want := viberAccount{namespace: "viber", statefulSet: "viber-viktor", pod: "viber-viktor-0", tz: "Europe/London"}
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
	t.Run("access.one-pod-per-account/exec targets the account pod and container", func(t *testing.T) {
		env := newViberTestEnv(t, awakeFake())
		env.fake.resp["helper:chats"] = []viberFakeResp{ok(`{"chat_id":12,"name":"Notes","last":1}` + "\n")}
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		c, _ := env.fake.call("helper:chats")
		got := strings.Join(c.args, " ")
		if got != "-n viber exec viber-viktor-0 -c viber -- viber-helper chats" {
			t.Errorf("exec args = %q", got)
		}
	})
}

// --- via routing -----------------------------------------------------------

// link.shows-qr, send.preview-confirm: viber is a --via for every verb, and
// link is refused on every other platform.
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
// read.media-missing, read.last-n-oldest-first: one line per message, in the
// helper's order (oldest first), times in the account's zone.
func TestViberReadFormatsLines(t *testing.T) {
	summer := time.Date(2026, 7, 1, 12, 0, 0, 0, time.UTC) // 13:00 in London (BST)
	lines := []string{
		fmt.Sprintf(`{"id":101,"ts":%d,"sender":"me","dir":"out","kind":"text","text":"Напомняне 🙂","forwarded":false,"media":null}`, msJSON(summer)),
		fmt.Sprintf(`{"id":102,"ts":%d,"sender":"Anna","dir":"in","kind":"text","text":"Снимки","forwarded":true,"media":null}`, msJSON(summer.Add(3*time.Minute))),
		fmt.Sprintf(`{"id":103,"ts":%d,"sender":"Anna","dir":"in","kind":"photo","text":"","forwarded":false,"media":{"kind":"photo","downloaded":true,"name":"IMG_1.jpg","ext":"jpg","duration":0}}`, msJSON(summer.Add(4*time.Minute))),
		fmt.Sprintf(`{"id":104,"ts":%d,"sender":"Ivan","dir":"in","kind":"voice","text":"","forwarded":false,"media":{"kind":"voice","downloaded":false,"name":"","ext":"","duration":12}}`, msJSON(summer.Add(5*time.Minute))),
		fmt.Sprintf(`{"id":105,"ts":%d,"sender":"Ivan","dir":"in","kind":"deleted","text":"","forwarded":false,"media":null}`, msJSON(summer.Add(6*time.Minute))),
		fmt.Sprintf(`{"id":106,"ts":%d,"sender":"Ivan","dir":"in","kind":"type17","text":"","forwarded":false,"media":null}`, msJSON(summer.Add(7*time.Minute))),
		fmt.Sprintf(`{"id":107,"ts":%d,"sender":"me","dir":"out","kind":"text","text":"line one\nline two","forwarded":false,"media":null}`, msJSON(summer.Add(8*time.Minute))),
	}
	f := awakeFake()
	f.resp["helper:resolve"] = []viberFakeResp{ok(`{"chat_id":12,"name":"Notes"}` + "\n")}
	f.resp["helper:read"] = []viberFakeResp{ok(strings.Join(lines, "\n") + "\n")}
	f.resp["helper:media"] = []viberFakeResp{ok("JPEGBYTES")}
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

	t.Run("read.last-n-oldest-first/limit reaches the helper", func(t *testing.T) {
		c, _ := env.fake.call("helper:read")
		if got := strings.Join(c.args, " "); !strings.HasSuffix(got, "viber-helper read --chat-id 12 --limit 7") {
			t.Errorf("read args = %q", got)
		}
	})
	t.Run("read.chat-by-name/resolve without --exact", func(t *testing.T) {
		c, _ := env.fake.call("helper:resolve")
		if got := strings.Join(c.args, " "); !strings.HasSuffix(got, "viber-helper resolve --name notes") {
			t.Errorf("resolve args = %q", got)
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
		c, _ := env.fake.call("helper:media")
		if got := strings.Join(c.args, " "); !strings.HasSuffix(got, "viber-helper media --event-id 103") {
			t.Errorf("media args = %q", got)
		}
	})
	t.Run("read.media-saved/second read does not copy again", func(t *testing.T) {
		env.fake.resp["helper:read"] = []viberFakeResp{ok(lines[2] + "\n")}
		env.stdout.Reset()
		if err := env.c.read("notes", 1); err != nil {
			t.Fatal(err)
		}
		if n := env.fake.count("helper:media"); n != 1 {
			t.Errorf("media fetched %d times, want 1", n)
		}
		if !strings.Contains(env.stdout.String(), "[photo] "+photo) {
			t.Errorf("second read = %q", env.stdout.String())
		}
	})
	t.Run("read.media-saved/a file left from an older store is copied again", func(t *testing.T) {
		// Event IDs restart when the store is recreated (relink, lost volume),
		// so an existing <id>.<ext> counts only if its mtime is the message time.
		if err := os.WriteFile(photo, []byte("OLD STORE"), 0o600); err != nil {
			t.Fatal(err)
		}
		old := summer.Add(-48 * time.Hour)
		if err := os.Chtimes(photo, old, old); err != nil {
			t.Fatal(err)
		}
		before := env.fake.count("helper:media")
		env.fake.resp["helper:read"] = []viberFakeResp{ok(lines[2] + "\n")}
		env.stdout.Reset()
		if err := env.c.read("notes", 1); err != nil {
			t.Fatal(err)
		}
		if n := env.fake.count("helper:media") - before; n != 1 {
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
	t.Run("read.no-writes/only resolve, read and media run in the pod", func(t *testing.T) {
		for _, k := range env.fake.keys() {
			switch k {
			case "replicas", "ready", "helper:status", "helper:resolve", "helper:read", "helper:media":
			default:
				t.Errorf("read ran %s", k)
			}
		}
	})
}

// read.media-missing: the helper says the file is not downloaded; the line
// says so and the read succeeds.
func TestViberReadMediaNotDownloaded(t *testing.T) {
	f := awakeFake()
	f.resp["helper:resolve"] = []viberFakeResp{ok(`{"chat_id":12,"name":"Notes"}`)}
	f.resp["helper:read"] = []viberFakeResp{ok(`{"id":9,"ts":0,"sender":"Anna","dir":"in","kind":"file","text":"","forwarded":false,"media":{"kind":"file","downloaded":true,"name":"a.pdf","ext":"pdf","duration":0}}`)}
	f.resp["helper:media"] = []viberFakeResp{helperErr(`{"error":"not_downloaded","message":"no file"}`)}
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

// read.unknown-chat-lists-names, read.ambiguous-chat, read.not-linked and the
// edge cases: helper errors become the contract's messages.
func TestViberReadErrors(t *testing.T) {
	cases := []struct {
		id      string
		resolve viberFakeResp
		status  viberFakeResp
		want    string
	}{
		{"read.unknown-chat-lists-names", helperErr(`{"error":"no_chat","message":"no chat","candidates":["Family","Notes"]}`), ok(`{"state":"linked","newest_event":1}`),
			"no Viber chat named \"Work\"; chats:\n  Family\n  Notes"},
		{"read.ambiguous-chat", helperErr(`{"error":"ambiguous","message":"several","candidates":["Work A","Work B"]}`), ok(`{"state":"linked","newest_event":1}`),
			"\"Work\" matches several chats:\n  Work A\n  Work B"},
		{"read.not-linked/status qr", ok(""), ok(`{"state":"qr","qr":"viber://auth?u=x","qr_utf8":"##"}`),
			"Viber is not linked; run homelab message link --via viber"},
		{"read.not-linked/helper not_linked", helperErr(`{"error":"not_linked","message":"x"}`), ok(`{"state":"linked","newest_event":1}`),
			"Viber is not linked; run homelab message link --via viber"},
		{"read.not-linked/logged out", ok(""), ok(`{"state":"logged_out"}`),
			"Viber is logged out on this device (removed from the phone); run homelab message link --via viber"},
		{"store will not open", helperErr(`{"error":"store_unavailable","message":"cannot open the Viber message store"}`), ok(`{"state":"linked","newest_event":1}`),
			"cannot open the Viber message store"},
		{"store will not open/helper reason is kept", helperErr(`{"error":"store_unavailable","message":"cannot open the Viber message store: no room in /run/viber to copy it"}`), ok(`{"state":"linked","newest_event":1}`),
			"cannot open the Viber message store: no room in /run/viber to copy it"},
	}
	for _, tc := range cases {
		t.Run(tc.id, func(t *testing.T) {
			f := awakeFake()
			f.resp["helper:status"] = []viberFakeResp{tc.status}
			f.resp["helper:resolve"] = []viberFakeResp{tc.resolve}
			env := newViberTestEnv(t, f)
			err := env.c.read("Work", 20)
			if err == nil || err.Error() != tc.want {
				t.Errorf("err = %v\nwant %s", err, tc.want)
			}
			if f.count("helper:read") != 0 {
				t.Error("read ran after a failed resolve")
			}
		})
	}
}

// --- wake ------------------------------------------------------------------

// sleep.wake-on-call: a stopped pod is scaled to 1, waited for, and read only
// after Viber is linked and its newest event held still for 5 s.
func TestViberWake(t *testing.T) {
	t.Run("sleep.wake-on-call/scales, waits ready, waits for a still store", func(t *testing.T) {
		f := &viberFake{resp: map[string][]viberFakeResp{
			"replicas": {ok("0")},
			"scale":    {ok("statefulset.apps/viber-viktor scaled")},
			"ready":    {viberFakeResp{err: errors.New("NotFound")}, ok("False"), ok("True")},
			"helper:status": {
				ok(`{"state":"starting"}`),
				ok(`{"state":"linked","newest_event":480}`),
				ok(`{"state":"linked","newest_event":482}`),
				ok(`{"state":"linked","newest_event":482}`),
				ok(`{"state":"linked","newest_event":482}`),
			},
			"helper:chats": {ok(`{"chat_id":1,"name":"Notes","last":2}`)},
		}}
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		if env.stderr.String() != "waking Viber\n" {
			t.Errorf("stderr = %q", env.stderr.String())
		}
		sc, _ := f.call("scale")
		if got := strings.Join(sc.args, " "); got != "-n viber scale statefulset viber-viktor --replicas=1" {
			t.Errorf("scale args = %q", got)
		}
		if n := f.count("helper:status"); n != 5 {
			t.Errorf("status polled %d times, want 5", n)
		}
		keys := f.keys()
		if keys[len(keys)-1] != "helper:chats" {
			t.Errorf("chats did not run last: %v", keys)
		}
		// 2 ready polls + 4 status polls, 3 s apart.
		if d := env.clock.since(t0); d != 18*time.Second {
			t.Errorf("waited %s, want 18s", d)
		}
	})
	t.Run("sleep.wake-on-call/gives up 90 s after the scale", func(t *testing.T) {
		f := &viberFake{resp: map[string][]viberFakeResp{
			"replicas":      {ok("0")},
			"scale":         {ok("")},
			"ready":         {ok("True")},
			"helper:status": {ok(`{"state":"starting"}`)},
		}}
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		err := env.c.read("Notes", 20)
		if err == nil || err.Error() != "Viber is starting" {
			t.Fatalf("err = %v", err)
		}
		if d := env.clock.since(t0); d < 90*time.Second || d > 93*time.Second {
			t.Errorf("gave up after %s", d)
		}
	})
	t.Run("sleep.wake-on-call/a running pod is not scaled", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:chats"] = []viberFakeResp{ok("")}
		env := newViberTestEnv(t, f)
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		if f.count("scale") != 0 || env.stderr.Len() != 0 {
			t.Errorf("scaled a running pod; stderr %q", env.stderr.String())
		}
		if f.count("helper:status") != 1 {
			t.Errorf("status polled %d times on a running pod", f.count("helper:status"))
		}
	})
}

// --- contacts --------------------------------------------------------------

// contacts.lists-chats: names in the helper's order, --search passed through.
func TestViberContacts(t *testing.T) {
	f := awakeFake()
	f.resp["helper:chats"] = []viberFakeResp{ok(`{"chat_id":12,"name":"Notes","last":3}` + "\n" + `{"chat_id":7,"name":"Семейство","last":2}` + "\n")}
	env := newViberTestEnv(t, f)
	if err := env.c.contacts("no"); err != nil {
		t.Fatal(err)
	}
	if got := env.stdout.String(); got != "Notes\nСемейство\n" {
		t.Errorf("contacts.lists-chats output = %q", got)
	}
	c, _ := f.call("helper:chats")
	if got := strings.Join(c.args, " "); !strings.HasSuffix(got, "viber-helper chats --search no") {
		t.Errorf("chats args = %q", got)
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

// useViberFake points messageSend at a fake pod and a temp audit log.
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

// send.exact-chat, send.preview-confirm, send.text-only, send.audit: the
// shared send path resolves with --exact, sends the text unchanged and
// audits the attempt as via viber.
func TestViberSend(t *testing.T) {
	text := "Здравей 👋\nвтори ред & <ok>"
	t.Run("send.preview-confirm/--yes sends and audits", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:resolve"] = []viberFakeResp{ok(`{"chat_id":12,"name":"Notes"}`)}
		f.resp["helper:send"] = []viberFakeResp{ok(`{"result":"sent","event_id":483}`)}
		_, audit := useViberFake(t, f)
		if err := messageSend([]string{"--via", "viber", "--to", "notes", "--yes", text}); err != nil {
			t.Fatal(err)
		}
		rc, _ := f.call("helper:resolve")
		if got := strings.Join(rc.args, " "); !strings.HasSuffix(got, "viber-helper resolve --name notes --exact") {
			t.Errorf("send.exact-chat: resolve args = %q", got)
		}
		sc, _ := f.call("helper:send")
		if got := strings.Join(sc.args, " "); got != "-n viber exec -i viber-viktor-0 -c viber -- viber-helper send" {
			t.Errorf("send args = %q", got)
		}
		var in struct {
			ChatID int64  `json:"chat_id"`
			Text   string `json:"text"`
		}
		if err := json.Unmarshal([]byte(sc.stdin), &in); err != nil {
			t.Fatal(err)
		}
		if in.ChatID != 12 || in.Text != text {
			t.Errorf("send.text-only: stdin = %+v", in)
		}
		recs := readAudit(t, audit)
		if len(recs) != 1 || recs[0].Via != "viber" || recs[0].To != "Notes" || recs[0].Result != "sent" || recs[0].Action != "send" {
			t.Errorf("send.audit: %+v", recs)
		}
	})
	t.Run("send.preview-confirm/--dry-run resolves, sends nothing", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:resolve"] = []viberFakeResp{ok(`{"chat_id":12,"name":"Notes"}`)}
		_, audit := useViberFake(t, f)
		if err := messageSend([]string{"--via", "viber", "--to", "Notes", "--dry-run", "hi"}); err != nil {
			t.Fatal(err)
		}
		if f.count("helper:resolve") != 1 || f.count("helper:send") != 0 {
			t.Errorf("calls = %v", f.keys())
		}
		recs := readAudit(t, audit)
		if len(recs) != 1 || recs[0].Result != "dry-run" || recs[0].Via != "viber" {
			t.Errorf("send.audit dry-run: %+v", recs)
		}
	})
	errCases := []struct {
		id      string
		resolve viberFakeResp
		send    viberFakeResp
		want    string
	}{
		{"send.exact-chat/no exact match lists close names", helperErr(`{"error":"no_chat","message":"x","candidates":["Notes old","My notes"]}`), ok(""),
			"no chat named exactly \"notes\"; close matches:\n  Notes old\n  My notes"},
		{"send.exact-chat/no candidates", helperErr(`{"error":"no_chat","message":"x","candidates":[]}`), ok(""),
			"no chat named exactly \"notes\"; close matches: none (homelab message contacts --via viber lists the chats)"},
		{"send.checks-open-chat/wrong chat", ok(`{"chat_id":12,"name":"Notes"}`), helperErr(`{"error":"wrong_chat","message":"open chat is Family","open":"Family"}`),
			"wrong chat open in Viber (\"Family\"); nothing typed; viber-helper: open chat is Family"},
		{"send.checks-open-chat/helper reason is kept for a left-over draft", ok(`{"chat_id":12,"name":"Notes"}`), helperErr(`{"error":"wrong_chat","message":"the message box still holds a draft after clearing; nothing typed","open":"Notes"}`),
			"wrong chat open in Viber (\"Notes\"); nothing typed; viber-helper: the message box still holds a draft after clearing; nothing typed"},
		{"send.checks-open-chat/helper reason is kept when the window is missing", ok(`{"chat_id":12,"name":"Notes"}`), helperErr(`{"error":"wrong_chat","message":"no Viber window","open":""}`),
			"nothing typed; viber-helper: no Viber window"},
		{"send.confirmed-in-store/not confirmed warns it may have gone out", ok(`{"chat_id":12,"name":"Notes"}`), helperErr(`{"error":"not_confirmed","message":"x"}`),
			"not confirmed within 30 s; it may still have been sent: read the chat before sending again"},
	}
	for _, tc := range errCases {
		t.Run(tc.id, func(t *testing.T) {
			f := awakeFake()
			f.resp["helper:resolve"] = []viberFakeResp{tc.resolve}
			f.resp["helper:send"] = []viberFakeResp{tc.send}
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
	t.Run("send.exact-chat/nothing sent when resolve fails", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:resolve"] = []viberFakeResp{helperErr(`{"error":"ambiguous","message":"x","candidates":["Notes","notes"]}`)}
		useViberFake(t, f)
		err := messageSend([]string{"--via", "viber", "--to", "notes", "--yes", "hi"})
		if err == nil || err.Error() != "\"notes\" matches several chats:\n  Notes\n  notes" {
			t.Errorf("err = %v", err)
		}
		if f.count("helper:send") != 0 {
			t.Error("sent after a failed resolve")
		}
	})
}

// --- link ------------------------------------------------------------------

// link.reports-linked, link.shows-qr, link.follows-qr-change,
// link.no-auto-refresh, link.wait-limit.
func TestViberLink(t *testing.T) {
	t.Run("link.reports-linked/already linked", func(t *testing.T) {
		env := newViberTestEnv(t, awakeFake())
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		if env.stdout.String() != "already linked\n" {
			t.Errorf("stdout = %q", env.stdout.String())
		}
	})
	t.Run("link.shows-qr+link.follows-qr-change+link.reports-linked", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{
			ok(`{"state":"qr","qr":"viber://auth?u=A","qr_utf8":"QR-A"}`),
			ok(`{"state":"qr","qr":"viber://auth?u=A","qr_utf8":"QR-A"}`),
			ok(`{"state":"qr","qr":"viber://auth?u=B","qr_utf8":"QR-B"}`),
			ok(`{"state":"linked","newest_event":3}`),
		}
		f.resp["helper:qr-png"] = []viberFakeResp{ok("PNG-A"), ok("PNG-B")}
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		png := filepath.Join(env.c.dataDir, "qr.png")
		want := "QR-A\nsaved: " + png + "\nQR-B\nsaved: " + png + "\nlinked\n"
		if env.stdout.String() != want {
			t.Errorf("stdout = %q\nwant %q", env.stdout.String(), want)
		}
		if strings.Contains(env.stdout.String(), "viber://") {
			t.Error("the raw QR payload was printed")
		}
		b, _ := os.ReadFile(png)
		if string(b) != "PNG-B" {
			t.Errorf("qr.png = %q", b)
		}
		if st, _ := os.Stat(png); st.Mode().Perm() != 0o600 {
			t.Errorf("qr.png mode %o", st.Mode().Perm())
		}
		if f.count("helper:qr-png") != 2 {
			t.Errorf("qr-png called %d times, want 2", f.count("helper:qr-png"))
		}
	})
	t.Run("link.no-auto-refresh/no QR saves a screenshot and presses nothing", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{ok(`{"state":"no_qr"}`)}
		f.resp["helper:screenshot"] = []viberFakeResp{ok("SCREEN")}
		env := newViberTestEnv(t, f)
		err := env.c.link()
		shot := filepath.Join(env.c.dataDir, "screen.png")
		if err == nil || err.Error() != "no QR code on screen; screenshot: "+shot {
			t.Fatalf("err = %v", err)
		}
		if b, _ := os.ReadFile(shot); string(b) != "SCREEN" {
			t.Errorf("screen.png = %q", b)
		}
		for _, k := range f.keys() {
			if k != "replicas" && k != "ready" && k != "helper:status" && k != "helper:screenshot" {
				t.Errorf("link ran %s", k)
			}
		}
	})
	t.Run("link.reports-linked/no QR after a scan keeps waiting for linked", func(t *testing.T) {
		// After a scan the code leaves the screen before Viber writes its
		// profile, so status reads no_qr for a while.
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{
			ok(`{"state":"qr","qr":"viber://auth?u=A","qr_utf8":"QR-A"}`),
			ok(`{"state":"no_qr"}`),
			ok(`{"state":"no_qr"}`),
			ok(`{"state":"linked","newest_event":3}`),
		}
		f.resp["helper:qr-png"] = []viberFakeResp{ok("PNG-A")}
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		png := filepath.Join(env.c.dataDir, "qr.png")
		if want := "QR-A\nsaved: " + png + "\nlinked\n"; env.stdout.String() != want {
			t.Errorf("stdout = %q\nwant %q", env.stdout.String(), want)
		}
		if f.count("helper:screenshot") != 0 {
			t.Error("took a screenshot while the scan was completing")
		}
	})
	t.Run("link.no-auto-refresh/no QR for 2 minutes after a code saves a screenshot", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{
			ok(`{"state":"qr","qr":"viber://auth?u=A","qr_utf8":"QR-A"}`),
			ok(`{"state":"no_qr"}`),
		}
		f.resp["helper:qr-png"] = []viberFakeResp{ok("PNG-A")}
		f.resp["helper:screenshot"] = []viberFakeResp{ok("SCREEN")}
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		err := env.c.link()
		shot := filepath.Join(env.c.dataDir, "screen.png")
		if err == nil || err.Error() != "no QR code on screen; screenshot: "+shot {
			t.Fatalf("err = %v", err)
		}
		if d := env.clock.since(t0); d < 2*time.Minute || d > 2*time.Minute+6*time.Second {
			t.Errorf("waited %s, want about 2 minutes", d)
		}
		for _, k := range f.keys() {
			switch k {
			case "replicas", "ready", "helper:status", "helper:qr-png", "helper:screenshot":
			default:
				t.Errorf("link ran %s", k)
			}
		}
	})
	t.Run("link.wait-limit/times out after 10 minutes", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{ok(`{"state":"qr","qr":"viber://auth?u=A","qr_utf8":"QR-A"}`)}
		f.resp["helper:qr-png"] = []viberFakeResp{ok("PNG")}
		env := newViberTestEnv(t, f)
		t0 := env.clock.now()
		err := env.c.link()
		if err == nil || err.Error() != "timed out" {
			t.Fatalf("err = %v", err)
		}
		if d := env.clock.since(t0); d < 10*time.Minute || d > 10*time.Minute+3*time.Second {
			t.Errorf("waited %s", d)
		}
	})
	t.Run("sleep.wake-on-call/link waits only until not starting", func(t *testing.T) {
		f := &viberFake{resp: map[string][]viberFakeResp{
			"replicas":      {ok("0")},
			"scale":         {ok("")},
			"ready":         {ok("True")},
			"helper:status": {ok(`{"state":"starting"}`), ok(`{"state":"linked","newest_event":5}`), ok(`{"state":"linked","newest_event":6}`)},
		}}
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		if f.count("helper:status") != 2 || env.stdout.String() != "already linked\n" {
			t.Errorf("status polls %d, stdout %q", f.count("helper:status"), env.stdout.String())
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

// --- review round 2 ---------------------------------------------------------

// testQRGrid is a 21x21 module pattern with the three finder squares a QR
// code has, plus a few other dark modules; true is dark.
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

// testQRPNG draws grid the way `qrencode -t PNG -s 8` does: 8 px modules and
// a 4-module light margin.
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

func TestViberLinkLoggedOut(t *testing.T) {
	t.Run("link.shows-qr+link.follows-qr-change+link.reports-linked/logged out shows the new code", func(t *testing.T) {
		gridA, gridB := testQRGrid(5), testQRGrid(7)
		pngA, pngB := testQRPNG(t, gridA), testQRPNG(t, gridB)
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{
			ok(`{"state":"logged_out"}`),
			ok(`{"state":"logged_out"}`),
			ok(`{"state":"logged_out"}`),
			ok(`{"state":"linked","newest_event":3}`),
		}
		f.resp["helper:qr-png"] = []viberFakeResp{ok(string(pngA)), ok(string(pngA)), ok(string(pngB))}
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(env.c.dataDir, "qr.png")
		want := wantQRText(gridA) + "\nsaved: " + path + "\n" + wantQRText(gridB) + "\nsaved: " + path + "\nlinked\n"
		if env.stdout.String() != want {
			t.Errorf("stdout = %q\nwant %q", env.stdout.String(), want)
		}
		if b, _ := os.ReadFile(path); !bytes.Equal(b, pngB) {
			t.Error("qr.png is not the newest code")
		}
		if st, _ := os.Stat(path); st.Mode().Perm() != 0o600 {
			t.Errorf("qr.png mode %o", st.Mode().Perm())
		}
		if strings.Count(env.stderr.String(), "logged out") != 1 {
			t.Errorf("stderr = %q, want one logged-out note", env.stderr.String())
		}
		for _, k := range f.keys() {
			if k != "replicas" && k != "ready" && k != "helper:status" && k != "helper:qr-png" {
				t.Errorf("link ran %s (link.no-auto-refresh)", k)
			}
		}
	})
	t.Run("link.wait-limit/logged out with no code yet keeps waiting", func(t *testing.T) {
		f := awakeFake()
		f.resp["helper:status"] = []viberFakeResp{
			ok(`{"state":"logged_out"}`),
			ok(`{"state":"linked","newest_event":3}`),
		}
		f.resp["helper:qr-png"] = []viberFakeResp{helperErr(`{"error":"bad_request","message":"no Viber login QR code on screen"}`)}
		env := newViberTestEnv(t, f)
		if err := env.c.link(); err != nil {
			t.Fatal(err)
		}
		if env.stdout.String() != "linked\n" {
			t.Errorf("stdout = %q", env.stdout.String())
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
