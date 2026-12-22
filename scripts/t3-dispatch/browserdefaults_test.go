package main

import (
	"strings"
	"testing"
	"testing/fstest"
)

// withSeedScripts loads files as the browser defaults for the test's duration.
func withSeedScripts(t *testing.T, files fstest.MapFS) {
	t.Helper()
	scripts, err := loadBrowserDefaults(files)
	if err != nil {
		t.Fatalf("loadBrowserDefaults: %v", err)
	}
	orig := seedScripts
	seedScripts = scripts
	t.Cleanup(func() { seedScripts = orig })
}

func TestHandlerSeedsTheHostOwnersBrowserDefaults(t *testing.T) {
	withSeedScripts(t, fstest.MapFS{
		"browser-defaults/wizard.json": {Data: []byte(`{"t3code:client-settings:v1": {"chatWidth": "full"}}`)},
	})
	page := `<!doctype html><html><head><script type="module" src="/assets/index-AbCd1234.js"></script></head><body>app</body></html>`
	ts := appInstance("text/html; charset=utf-8", "", []byte(page))
	defer ts.Close()

	body := proxyThrough(t, ts, "").Body.String()

	seed := strings.Index(body, "data-t3-browser-defaults")
	if seed < 0 {
		t.Fatalf("no seed script for the host owner:\n%s", body)
	}
	if !strings.Contains(body, `{"t3code:client-settings:v1":{"chatWidth":"full"}}`) {
		t.Errorf("seed script does not carry the owner's settings:\n%s", body)
	}
	if head := strings.Index(body, "</head>"); seed > head {
		t.Errorf("seed script must sit inside <head> (script@%d, </head>@%d)", seed, head)
	}
}

func TestHandlerSeedsNothingForAUserWithoutDefaults(t *testing.T) {
	withSeedScripts(t, fstest.MapFS{
		"browser-defaults/emo.json": {Data: []byte(`{"t3code:client-settings:v1": {"chatWidth": "full"}}`)},
	})
	page := `<!doctype html><html><head></head><body>app</body></html>`
	ts := appInstance("text/html; charset=utf-8", "", []byte(page))
	defer ts.Close()

	body := proxyThrough(t, ts, "").Body.String()

	if strings.Contains(body, "data-t3-browser-defaults") {
		t.Errorf("wizard's host got another user's defaults:\n%s", body)
	}
}

// A malformed defaults file must be caught here, not when t3-dispatch starts.
func TestShippedBrowserDefaultsLoad(t *testing.T) {
	scripts, err := loadBrowserDefaults(browserDefaultsFS)
	if err != nil {
		t.Fatalf("shipped browser defaults: %v", err)
	}
	if scripts["emo"] == "" {
		t.Errorf("no seed script for emo, got users %v", keys(scripts))
	}
}

func TestLoadBrowserDefaultsRefusesAValueThatIsNotAnObject(t *testing.T) {
	_, err := loadBrowserDefaults(fstest.MapFS{
		"browser-defaults/emo.json": {Data: []byte(`{"t3code:client-settings:v1": "full"}`)},
	})
	if err == nil {
		t.Fatal("want an error for a storage key whose value is not an object")
	}
}

func keys(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}
