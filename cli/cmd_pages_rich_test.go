package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// recordServer answers every POST with reply and keeps the last path + body.
func recordServer(t *testing.T, reply string) (*string, *map[string]any) {
	t.Helper()
	var gotPath string
	got := map[string]any{}
	newPagesTestServer(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		b, _ := io.ReadAll(r.Body)
		got = map[string]any{}
		_ = json.Unmarshal(b, &got)
		w.Write([]byte(reply))
	}))
	return &gotPath, &got
}

func TestPagesPublishHTMLFileSendsAOneFileBundle(t *testing.T) {
	p, body := recordServer(t, `{"url":"https://pages.viktorbarzin.me/2026-11-12-viewer.html","path":"wizard/2026-11-12-viewer.html"}`)
	fp := writeTempMD(t, "viewer.html", "<title>V</title>")
	out, err := captureStdout(t, func() error { return pagesPublish([]string{fp, "--status", "done"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/publish-bundle" {
		t.Fatalf("path = %q", *p)
	}
	b := *body
	if b["name"] != "viewer.html" || b["status"] != "done" || b["public"] != false {
		t.Fatalf("body = %v", b)
	}
	files := b["files"].([]any)
	if len(files) != 1 || files[0].(map[string]any)["path"] != "viewer.html" {
		t.Fatalf("files = %v", files)
	}
	if !strings.HasPrefix(out, "https://pages.viktorbarzin.me/2026-11-12-viewer.html\n") {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesPublishDirSendsEveryFileAndSkipsDotfiles(t *testing.T) {
	p, body := recordServer(t, `{"url":"u","path":"wizard/2026-11-12-demo","public_url":"https://pages.viktorbarzin.me/p/abc/"}`)
	dir := filepath.Join(t.TempDir(), "demo")
	for name, data := range map[string]string{
		"index.md":        "# Demo",
		"img/a.png":       "\x89PNG",
		".DS_Store":       "junk",
		".git/config":     "nope",
		"img/.hidden.png": "nope",
	} {
		fp := filepath.Join(dir, name)
		os.MkdirAll(filepath.Dir(fp), 0o755)
		os.WriteFile(fp, []byte(data), 0o644)
	}
	out, err := captureStdout(t, func() error { return pagesPublish([]string{dir + "/", "--public", "--shared"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/publish-bundle" {
		t.Fatalf("path = %q", *p)
	}
	b := *body
	if b["name"] != "demo" || b["public"] != true || b["shared"] != true {
		t.Fatalf("body = %v", b)
	}
	var paths []string
	for _, f := range b["files"].([]any) {
		m := f.(map[string]any)
		paths = append(paths, m["path"].(string))
		if m["path"] == "img/a.png" {
			raw, _ := base64.StdEncoding.DecodeString(m["content"].(string))
			if m["encoding"] != "base64" || string(raw) != "\x89PNG" {
				t.Fatalf("binary file not base64: %v", m)
			}
		}
	}
	sort.Strings(paths)
	if strings.Join(paths, ",") != "img/a.png,index.md" {
		t.Fatalf("paths = %v", paths)
	}
	if !strings.Contains(out, "https://pages.viktorbarzin.me/p/abc/") {
		t.Fatalf("public url not printed: %q", out)
	}
}

func TestPagesPublishMarkdownPublicFlag(t *testing.T) {
	p, body := recordServer(t, `{"url":"u","path":"wizard/x.html","public_url":"https://pages.viktorbarzin.me/p/t/"}`)
	fp := writeTempMD(t, "x.md", "# X")
	out, err := captureStdout(t, func() error { return pagesPublish([]string{fp, "--public"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/publish" || (*body)["public"] != true {
		t.Fatalf("path %q body %v", *p, *body)
	}
	if !strings.Contains(out, "public: https://pages.viktorbarzin.me/p/t/") {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesPublishDirOverTheLimitFailsLocally(t *testing.T) {
	newPagesTestServer(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Fatal("must not call the API")
	}))
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "index.html"), []byte("x"), 0o644)
	big := make([]byte, pagesMaxFileBytes+1)
	os.WriteFile(filepath.Join(dir, "clip.mp4"), big, 0o644)
	err := pagesPublish([]string{dir})
	if err == nil || !strings.Contains(err.Error(), "clip.mp4") {
		t.Fatalf("err = %v", err)
	}
}

// Viktor, 2026-12-13: one publish carries an image-heavy site of 1000 files
// with files up to 25 MiB.
func TestPagesPublishDirOf1000FilesWithA25MiBFileIsSent(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"wizard/2026-12-13-site"}`)
	dir := filepath.Join(t.TempDir(), "site")
	os.MkdirAll(filepath.Join(dir, "img"), 0o755)
	os.WriteFile(filepath.Join(dir, "index.html"), []byte("<title>S</title>"), 0o644)
	for i := 0; i < 998; i++ {
		os.WriteFile(filepath.Join(dir, "img", fmt.Sprintf("%04d.png", i)), []byte("\x89PNG"), 0o644)
	}
	os.WriteFile(filepath.Join(dir, "clip.mp4"), make([]byte, 25<<20), 0o644)
	if _, err := captureStdout(t, func() error { return pagesPublish([]string{dir}) }); err != nil {
		t.Fatal(err)
	}
	if n := len((*body)["files"].([]any)); n != 1000 {
		t.Fatalf("sent %d files, want 1000", n)
	}
}

func TestPagesShareAndUnshare(t *testing.T) {
	p, body := recordServer(t, `{"url":"https://pages.viktorbarzin.me/p/tok/","page":"wizard/x.html"}`)
	out, err := captureStdout(t, func() error { return pagesShare([]string{"https://pages.viktorbarzin.me/x.html"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/share" || (*body)["page"] != "https://pages.viktorbarzin.me/x.html" {
		t.Fatalf("path %q body %v", *p, *body)
	}
	if strings.TrimSpace(out) != "https://pages.viktorbarzin.me/p/tok/" {
		t.Fatalf("out = %q", out)
	}

	p, body = recordServer(t, `{"removed":1,"page":"wizard/x.html"}`)
	out, err = captureStdout(t, func() error { return pagesUnshare([]string{"x.html", "--shared"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/unshare" || (*body)["shared"] != true {
		t.Fatalf("path %q body %v", *p, *body)
	}
	if !strings.Contains(out, "removed 1 public link") {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesShareNeedsAPage(t *testing.T) {
	t.Setenv("PAGES_API_KEY", "k")
	if err := pagesShare(nil); err == nil {
		t.Fatal("want usage error")
	}
}

func TestPagesShareVerbsRegistered(t *testing.T) {
	want := map[string]Tier{"pages share": TierWrite, "pages unshare": TierWrite}
	for _, c := range pagesCommands() {
		if tier, ok := want[strings.Join(c.Path, " ")]; ok {
			if c.Tier != tier {
				t.Errorf("%v tier = %q", c.Path, c.Tier)
			}
			delete(want, strings.Join(c.Path, " "))
		}
	}
	if len(want) != 0 {
		t.Fatalf("not registered: %v", want)
	}
}

func TestPagesPublishExpiresFlagAndPrintsExpiryAndWarnings(t *testing.T) {
	p, body := recordServer(t, `{"url":"u","path":"wizard/x.html","expires":"2027-02-10","warnings":["700 prose words outside the blocks; the plan budget is 600."]}`)
	fp := writeTempMD(t, "x.md", "# X")
	var out string
	errOut := captureStderr(t, func() {
		var err error
		out, err = captureStdout(t, func() error { return pagesPublish([]string{fp, "--expires", "30d"}) })
		if err != nil {
			t.Fatal(err)
		}
	})
	if *p != "/publish" || (*body)["expires"] != "30d" {
		t.Fatalf("path %q body %v", *p, *body)
	}
	if !strings.Contains(out, "expires: 2027-02-10") {
		t.Fatalf("out = %q", out)
	}
	if !strings.Contains(errOut, "warning: 700 prose words") {
		t.Fatalf("stderr = %q", errOut)
	}
}

func TestPagesPublishExpiresNeverOnADir(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"wizard/d","expires":null}`)
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "index.html"), []byte("x"), 0o644)
	if _, err := captureStdout(t, func() error { return pagesPublish([]string{dir, "--expires", "never"}) }); err != nil {
		t.Fatal(err)
	}
	if (*body)["expires"] != "never" {
		t.Fatalf("body = %v", *body)
	}
}

func TestPagesPublishWithoutExpiresSendsNone(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"p"}`)
	fp := writeTempMD(t, "y.md", "# Y")
	if _, err := captureStdout(t, func() error { return pagesPublish([]string{fp}) }); err != nil {
		t.Fatal(err)
	}
	if _, ok := (*body)["expires"]; ok {
		t.Fatalf("expires must be left out so the server applies its rule: %v", *body)
	}
}

func TestPagesUnpublish(t *testing.T) {
	p, body := recordServer(t, `{"removed":"wizard/2026-11-12-x.html","links":1}`)
	out, err := captureStdout(t, func() error { return pagesUnpublish([]string{"https://pages.viktorbarzin.me/2026-11-12-x.html"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/unpublish" || (*body)["page"] != "https://pages.viktorbarzin.me/2026-11-12-x.html" {
		t.Fatalf("path %q body %v", *p, *body)
	}
	if !strings.Contains(out, "removed wizard/2026-11-12-x.html and 1 public link") {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesShareExpires(t *testing.T) {
	_, body := recordServer(t, `{"url":"https://pages.viktorbarzin.me/p/t/","expires":"2026-12-12"}`)
	out, err := captureStdout(t, func() error { return pagesShare([]string{"x.html", "--expires", "30d"}) })
	if err != nil {
		t.Fatal(err)
	}
	if (*body)["expires"] != "30d" || !strings.Contains(out, "expires: 2026-12-12") {
		t.Fatalf("body %v out %q", *body, out)
	}
}

func TestPagesUnpublishRegistered(t *testing.T) {
	for _, c := range pagesCommands() {
		if strings.Join(c.Path, " ") == "pages unpublish" && c.Tier == TierWrite {
			return
		}
	}
	t.Fatal("pages unpublish not registered as write")
}

// captureStderr swaps os.Stderr while fn runs and returns what it printed.
func captureStderr(t *testing.T, fn func()) string {
	t.Helper()
	old := os.Stderr
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stderr = w
	outC := make(chan string, 1)
	go func() {
		b, _ := io.ReadAll(r)
		outC <- string(b)
	}()
	fn()
	w.Close()
	os.Stderr = old
	return <-outC
}

// --owner-secret (2026-12-14): a Bundle carries a file's text that the pages
// shell gives only to the account that published it.
func ownerSecretDir(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "locked")
	os.MkdirAll(dir, 0o755)
	os.WriteFile(filepath.Join(dir, "index.html"), []byte("<title>L</title>"), 0o644)
	return dir
}

func TestPagesPublishDirSendsTheOwnerSecret(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"wizard/2026-12-14-locked"}`)
	secret := filepath.Join(t.TempDir(), "key.txt")
	os.WriteFile(secret, []byte("open sesame ü\n"), 0o600)
	if _, err := captureStdout(t, func() error {
		return pagesPublish([]string{ownerSecretDir(t), "--owner-secret", secret, "--public"})
	}); err != nil {
		t.Fatal(err)
	}
	if (*body)["owner_secret"] != "open sesame ü\n" || (*body)["public"] != true {
		t.Fatalf("body = %v", *body)
	}
	for _, f := range (*body)["files"].([]any) {
		if f.(map[string]any)["path"] != "index.html" {
			t.Fatalf("the secret file must not ride along as a Bundle file: %v", f)
		}
	}
}

func TestPagesPublishDirWithoutTheFlagSendsNoOwnerSecret(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"wizard/2026-12-14-locked"}`)
	if _, err := captureStdout(t, func() error { return pagesPublish([]string{ownerSecretDir(t)}) }); err != nil {
		t.Fatal(err)
	}
	if _, ok := (*body)["owner_secret"]; ok {
		t.Fatalf("body = %v", *body)
	}
}

func TestPagesPublishOwnerSecretIsRefusedLocally(t *testing.T) {
	tmp := t.TempDir()
	big := filepath.Join(tmp, "big.txt")
	os.WriteFile(big, []byte(strings.Repeat("a", 16*1024+1)), 0o600)
	exact := filepath.Join(tmp, "exact.txt")
	os.WriteFile(exact, []byte(strings.Repeat("a", 16*1024)), 0o600)
	binary := filepath.Join(tmp, "bin.txt")
	os.WriteFile(binary, []byte{0xff, 0xfe}, 0o600)
	empty := filepath.Join(tmp, "empty.txt")
	os.WriteFile(empty, nil, 0o600)
	page := writeTempMD(t, "page.html", "<title>P</title>")
	doc := writeTempMD(t, "doc.md", "# D")
	cases := map[string][]string{
		"over 16 KiB":  {ownerSecretDir(t), "--owner-secret", big},
		"not UTF-8":    {ownerSecretDir(t), "--owner-secret", binary},
		"empty":        {ownerSecretDir(t), "--owner-secret", empty},
		"no value":     {ownerSecretDir(t), "--owner-secret"},
		"missing file": {ownerSecretDir(t), "--owner-secret", filepath.Join(tmp, "nope")},
		"html page":    {page, "--owner-secret", exact},
		"md page":      {doc, "--owner-secret", exact},
	}
	for name, args := range cases {
		p, _ := recordServer(t, `{"url":"u"}`)
		if err := pagesPublish(args); err == nil {
			t.Errorf("%s: no error", name)
		}
		if *p != "" {
			t.Errorf("%s: sent %s anyway", name, *p)
		}
	}
	_, body := recordServer(t, `{"url":"u"}`)
	if _, err := captureStdout(t, func() error {
		return pagesPublish([]string{ownerSecretDir(t), "--owner-secret", exact})
	}); err != nil {
		t.Fatalf("exactly 16 KiB: %v", err)
	}
	if len((*body)["owner_secret"].(string)) != 16*1024 {
		t.Fatal("16 KiB secret not sent")
	}
}

// --state (2026-12-16): a Bundle's public links keep a small saved value, read
// and written by the page through the shell; pages state shows or clears it.
func TestPagesPublishDirSendsState(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"wizard/2026-12-16-reader"}`)
	if _, err := captureStdout(t, func() error {
		return pagesPublish([]string{ownerSecretDir(t), "--state", "--public"})
	}); err != nil {
		t.Fatal(err)
	}
	if (*body)["state"] != true || (*body)["public"] != true {
		t.Fatalf("body = %v", *body)
	}
}

func TestPagesPublishWithoutStateSendsNone(t *testing.T) {
	_, body := recordServer(t, `{"url":"u","path":"wizard/2026-12-16-reader"}`)
	if _, err := captureStdout(t, func() error { return pagesPublish([]string{ownerSecretDir(t)}) }); err != nil {
		t.Fatal(err)
	}
	if _, ok := (*body)["state"]; ok {
		t.Fatalf("body = %v", *body)
	}
}

func TestPagesPublishStateIsRefusedForOneFile(t *testing.T) {
	for _, fp := range []string{writeTempMD(t, "page.html", "<title>P</title>"), writeTempMD(t, "doc.md", "# D")} {
		p, _ := recordServer(t, `{"url":"u"}`)
		if err := pagesPublish([]string{fp, "--state"}); err == nil {
			t.Errorf("%s: no error", fp)
		}
		if *p != "" {
			t.Errorf("%s: sent %s anyway", fp, *p)
		}
	}
}

func TestPagesStatePrintsTheValue(t *testing.T) {
	p, body := recordServer(t, `{"page":"wizard/2026-12-16-reader","state":true,"links":[{"url":"https://pages.viktorbarzin.me/p/aa/","value":"page 12"}]}`)
	out, err := captureStdout(t, func() error { return pagesState([]string{"reader"}) })
	if err != nil {
		t.Fatal(err)
	}
	if *p != "/state" || (*body)["page"] != "reader" || (*body)["clear"] != false || (*body)["shared"] != false {
		t.Fatalf("path = %q body = %v", *p, *body)
	}
	if out != "page 12\n" {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesStateClears(t *testing.T) {
	_, body := recordServer(t, `{"page":"shared/2026-12-16-reader","state":true,"links":[{"url":"https://pages.viktorbarzin.me/p/aa/","value":null}]}`)
	out, err := captureStdout(t, func() error { return pagesState([]string{"reader", "--clear", "--shared"}) })
	if err != nil {
		t.Fatal(err)
	}
	if (*body)["clear"] != true || (*body)["shared"] != true {
		t.Fatalf("body = %v", *body)
	}
	if !strings.Contains(out, "cleared") || !strings.Contains(out, "shared/2026-12-16-reader") {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesStateNothingSavedPrintsNothing(t *testing.T) {
	recordServer(t, `{"page":"wizard/2026-12-16-reader","state":true,"links":[{"url":"https://pages.viktorbarzin.me/p/aa/","value":null}]}`)
	out, err := captureStdout(t, func() error { return pagesState([]string{"reader"}) })
	if err != nil || out != "" {
		t.Fatalf("out = %q err = %v", out, err)
	}
}

func TestPagesStateWithSeveralLinksNamesEach(t *testing.T) {
	recordServer(t, `{"page":"wizard/r","state":true,"links":[{"url":"https://x/p/aa/","value":"one"},{"url":"https://x/p/bb/","value":null}]}`)
	out, err := captureStdout(t, func() error { return pagesState([]string{"r"}) })
	if err != nil {
		t.Fatal(err)
	}
	if out != "https://x/p/aa/\tone\nhttps://x/p/bb/\t\n" {
		t.Fatalf("out = %q", out)
	}
}

func TestPagesStateNeedsAPage(t *testing.T) {
	p, _ := recordServer(t, `{}`)
	if err := pagesState(nil); err == nil || *p != "" {
		t.Fatalf("err = %v, sent %q", err, *p)
	}
}
