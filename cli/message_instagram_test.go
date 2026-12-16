package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestMessageInstagramJS runs the node tests of message_instagram_lib.js, so
// `go test ./...` covers both languages.
func TestMessageInstagramJS(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not installed; skipping message_instagram_test.js")
	}
	out, err := exec.Command(node, "message_instagram_test.js").CombinedOutput()
	if err != nil {
		t.Fatalf("message_instagram_test.js failed: %v\n%s", err, out)
	}
	if !strings.Contains(string(out), "all message_instagram tests passed") {
		t.Fatalf("message_instagram_test.js did not report success:\n%s", out)
	}
}

// The script the runner gets is the lib followed by the browser half, and the
// browser half calls the lib's functions by name.
func TestInstagramScriptIsLibThenMain(t *testing.T) {
	s := instagramScript()
	if !strings.HasPrefix(s, messageInstagramLibJS) {
		t.Fatal("instagram script does not start with message_instagram_lib.js")
	}
	if !strings.HasSuffix(s, messageInstagramJS) {
		t.Fatal("instagram script does not end with message_instagram.js")
	}
}

// Read only: the browser half must never type or open Instagram's own
// transcription, which asks for a Meta-sharing consent.
func TestInstagramScriptNeverTypesOrConsents(t *testing.T) {
	for _, banned := range []string{"keyboard", ".fill(", ".type(", "View transcription", ".press("} {
		if strings.Contains(messageInstagramJS, banned) {
			t.Errorf("message_instagram.js contains %q; the Instagram path is read-only", banned)
		}
	}
}

func TestCanonicalViaInstagram(t *testing.T) {
	for _, v := range []string{"ig", "insta", "instagram"} {
		if got := canonicalVia(v); got != "instagram" {
			t.Errorf("canonicalVia(%q) = %q, want instagram", v, got)
		}
	}
	if viaLabel("ig") != "Instagram" {
		t.Errorf("viaLabel(ig) = %q", viaLabel("ig"))
	}
}

func TestRequireViaInstagramIsReadOnly(t *testing.T) {
	if err := requireVia("read", "instagram"); err != nil {
		t.Errorf("read via instagram refused: %v", err)
	}
	for _, verb := range []string{"send", "contacts"} {
		err := requireVia(verb, "ig")
		if err == nil {
			t.Fatalf("%s via instagram allowed", verb)
		}
		if !strings.Contains(err.Error(), "read-only") {
			t.Errorf("%s refusal does not say read-only: %v", verb, err)
		}
	}
	if err := requireVia("send", "wa"); err != nil {
		t.Errorf("send via wa refused: %v", err)
	}
	if err := requireVia("read", "telegram"); err == nil {
		t.Error("unknown platform allowed")
	}
}

// `message send --via instagram` is refused before anything is previewed,
// confirmed or opened.
func TestMessageSendInstagramRefused(t *testing.T) {
	err := messageSend([]string{"--via", "instagram", "--to", "Alice Example", "--yes", "hi"})
	if err == nil || !strings.Contains(err.Error(), "read-only") {
		t.Fatalf("send via instagram: err = %v, want a read-only refusal", err)
	}
}

func TestParseMessageArgsLang(t *testing.T) {
	o, err := parseMessageArgs("read", []string{"--via", "ig", "--to", "Alice", "--lang", "bg"})
	if err != nil {
		t.Fatal(err)
	}
	if o.lang != "bg" {
		t.Errorf("lang = %q, want bg", o.lang)
	}
	o, _ = parseMessageArgs("read", []string{"--lang=en", "--to", "A"})
	if o.lang != "en" {
		t.Errorf("lang = %q, want en", o.lang)
	}
}

func TestIGThreadSlug(t *testing.T) {
	cases := map[string]string{
		"Alice Example":                           "alice-example",
		"  Alice  O'Brien ":                       "alice-o-brien",
		"Александър Стайков":                      "александър-стайков",
		"https://www.instagram.com/direct/t/123/": "https-www-instagram-com-direct-t-123",
		"../../etc":                               "etc",
		"":                                        "chat",
	}
	for in, want := range cases {
		if got := igThreadSlug(in); got != want {
			t.Errorf("igThreadSlug(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestIGThreadKeyArg(t *testing.T) {
	cases := map[string]string{
		"800000000000002": "800000000000002",
		"https://www.instagram.com/direct/t/800000000000002/": "800000000000002",
		"Alice Example": "",
	}
	for in, want := range cases {
		if got := igThreadKeyArg(in); got != want {
			t.Errorf("igThreadKeyArg(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestIGDataDir(t *testing.T) {
	t.Setenv("XDG_DATA_HOME", "/x/data")
	if got := igDataDir(); got != "/x/data/homelab/instagram" {
		t.Errorf("igDataDir = %q", got)
	}
	t.Setenv("XDG_DATA_HOME", "")
	t.Setenv("HOME", "/home/someone")
	if got := igDataDir(); got != "/home/someone/.local/share/homelab/instagram" {
		t.Errorf("igDataDir = %q", got)
	}
}

func TestIGCacheRoundTrip(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "instagram", "alice-example")
	if err := igEnsureDir(dir); err != nil {
		t.Fatal(err)
	}
	for _, d := range []string{dir, filepath.Dir(dir)} {
		fi, err := os.Stat(d)
		if err != nil {
			t.Fatal(err)
		}
		if fi.Mode().Perm() != 0o700 {
			t.Errorf("%s mode = %v, want 0700", d, fi.Mode().Perm())
		}
	}
	tr := igTranscript{Language: "bg", Duration: 60.5, Segments: []igSegment{{Start: 0, End: 22, Text: " Първо. "}, {Start: 22, End: 60, Text: "Второ."}}}
	if err := igWriteTranscript(dir, "4100000000000001", tr); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(filepath.Join(dir, "4100000000000001.txt"))
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("transcript mode = %v, want 0600", fi.Mode().Perm())
	}
	got := igLoadTranscripts(dir)
	if len(got) != 1 || got["4100000000000001"] != "Първо. Второ." {
		t.Errorf("igLoadTranscripts = %#v", got)
	}
}

func TestIGSaveAudio(t *testing.T) {
	src := filepath.Join(t.TempDir(), "4100000000000001.mp4")
	if err := os.WriteFile(src, []byte("audio"), 0o644); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	dst, err := igSaveAudio(src, dir, "4100000000000001")
	if err != nil {
		t.Fatal(err)
	}
	if filepath.Base(dst) != "4100000000000001.m4a" {
		t.Errorf("saved as %s", dst)
	}
	fi, _ := os.Stat(dst)
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("audio mode = %v, want 0600", fi.Mode().Perm())
	}
}

// Photos are cached as <id>.<ext>, mode 0600; a saved photo is found again by
// its id whatever its type, and other files in the folder are not photos.
func TestIGPhotoCache(t *testing.T) {
	out := t.TempDir()
	if err := os.WriteFile(filepath.Join(out, "5100000000000001.png"), []byte("png"), 0o644); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	dst, err := igSavePhoto(out, dir, "5100000000000001.png")
	if err != nil {
		t.Fatal(err)
	}
	if dst != filepath.Join(dir, "5100000000000001.png") {
		t.Errorf("saved as %s", dst)
	}
	fi, _ := os.Stat(dst)
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("photo mode = %v, want 0600", fi.Mode().Perm())
	}
	for _, name := range []string{"5200000000000001.jpg", "4100000000000001.m4a", "4100000000000001.txt", "thread.json"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	got := igLoadPhotos(dir)
	want := map[string]string{
		"5100000000000001": filepath.Join(dir, "5100000000000001.png"),
		"5200000000000001": filepath.Join(dir, "5200000000000001.jpg"),
	}
	if len(got) != len(want) || got["5100000000000001"] != want["5100000000000001"] || got["5200000000000001"] != want["5200000000000001"] {
		t.Errorf("igLoadPhotos = %#v, want %#v", got, want)
	}
	if _, err := igSavePhoto(out, dir, "../escape.jpg"); err == nil {
		t.Error("igSavePhoto took a name with a path in it")
	}
}

func TestParseTranscriberOutput(t *testing.T) {
	out := `{"file":"/tmp/a.m4a","language":"bg","duration":60.5,"segments":[{"start":0,"end":22,"text":" Здравей."}]}
not json, a stray log line
{"file":"/tmp/b.m4a","error":"ffmpeg failed"}
`
	got, err := parseTranscriberOutput(strings.NewReader(out))
	if err != nil {
		t.Fatal(err)
	}
	if got["/tmp/a.m4a"].Language != "bg" || got["/tmp/a.m4a"].Text() != "Здравей." {
		t.Errorf("a = %#v", got["/tmp/a.m4a"])
	}
	if got["/tmp/b.m4a"].Error != "ffmpeg failed" {
		t.Errorf("b = %#v", got["/tmp/b.m4a"])
	}
}

func TestFormatIGRead(t *testing.T) {
	res := igResult{
		Thread: igThread{Key: "800000000000002", Title: "Alice Example"},
		Messages: []igMessage{
			{ID: "m1", TsMs: 1797357660000, SenderName: "Alice Example", Kind: "voice", Audio: []igAudio{{Fbid: "41", DurationMs: 60501}}},
			{ID: "m2", TsMs: 1797357720000, SenderName: "Viktor Example", FromMe: true, Kind: "text", Text: "line one\nline two"},
			{ID: "m3", TsMs: 1797357780000, SenderName: "Alice Example", Kind: "photo", Text: "this one", Photos: []igPhoto{{Fbid: "51"}, {Fbid: "52", Error: "the CDN answered HTTP 404"}}},
			{ID: "m4", TsMs: 1797357840000, SenderName: "Alice Example", Kind: "voice", Audio: []igAudio{{Fbid: "42", DurationMs: 117802}}},
			{ID: "m5", TsMs: 1797357900000, SenderName: "Alice Example", Kind: "share", Text: "a post"},
			{ID: "m6", TsMs: 1797357960000, SenderName: "Alice Example", Kind: "voice", Audio: []igAudio{{Fbid: "43", DurationMs: 5000}}},
			{ID: "m7", TsMs: 1797358020000, SenderName: "Alice Example", Kind: "photo"},
			{ID: "m8", TsMs: 1797358080000, SenderName: "Alice Example", Kind: "photo", Photos: []igPhoto{{Fbid: "53"}}},
		},
	}
	photos := map[string]string{"51": "/data/alice-example/51.jpg"}
	transcripts := map[string]string{"41": "Здравей, това е тест."}
	failed := map[string]string{"43": "ffmpeg failed"}
	got := formatIGRead(res, transcripts, failed, photos, time.UTC)
	want := `--- Alice Example (Instagram, last 8) ---
2026-12-15 18:01 UTC  Alice Example: [voice 1:00] Здравей, това е тест.
2026-12-15 18:02 UTC  Viktor Example (you): line one
    line two
2026-12-15 18:03 UTC  Alice Example: [photo] /data/alice-example/51.jpg [photo] (not saved: the CDN answered HTTP 404) this one
2026-12-15 18:04 UTC  Alice Example: [voice 1:57] (audio not captured this run; run the read again to fetch it)
2026-12-15 18:05 UTC  Alice Example: [shared post] a post
2026-12-15 18:06 UTC  Alice Example: [voice 0:05] (transcription failed: ffmpeg failed)
2026-12-15 18:07 UTC  Alice Example: [photo] (not saved: no image URL in the page's data)
2026-12-15 18:08 UTC  Alice Example: [photo] (not saved this run)
`
	if got != want {
		t.Errorf("formatIGRead:\n%s\nwant:\n%s", got, want)
	}
}

// A read by thread id uses the directory an earlier read by name made, so the
// cache is one per chat whichever way --to names it.
func TestIGThreadDirFindsKeyFromEarlierRead(t *testing.T) {
	base := t.TempDir()
	if got := igThreadDir(base, "Alice Example"); got != filepath.Join(base, "alice-example") {
		t.Errorf("by name: %s", got)
	}
	if got := igThreadDir(base, "800000000000002"); got != filepath.Join(base, "800000000000002") {
		t.Errorf("unknown id: %s", got)
	}
	dir := filepath.Join(base, "alice-example")
	if err := igEnsureDir(dir); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "thread.json"), []byte(`{"key":"800000000000002","title":"Alice Example"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := igThreadDir(base, "https://www.instagram.com/direct/t/800000000000002/"); got != dir {
		t.Errorf("known id: %s, want %s", got, dir)
	}
}
