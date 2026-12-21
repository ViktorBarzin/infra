package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestViberVia(t *testing.T) {
	for _, in := range []string{"viber", "vb"} {
		if got := canonicalVia(in); got != "viber" {
			t.Errorf("canonicalVia(%q) = %q, want viber", in, got)
		}
	}
	if got := viaLabel("viber"); got != "Viber" {
		t.Errorf("viaLabel(viber) = %q", got)
	}
}

func TestRequireViaViber(t *testing.T) {
	for _, verb := range []string{"read", "contacts"} {
		if err := requireVia(verb, "viber"); err != nil {
			t.Errorf("requireVia(%q, viber) = %v, want nil", verb, err)
		}
	}
	if err := requireVia("send", "viber"); err == nil {
		t.Error("requireVia(send, viber) = nil, want refusal")
	} else if !strings.Contains(err.Error(), "read-only") {
		t.Errorf("send refusal should mention read-only, got %v", err)
	}
}

func TestParseCachedFlag(t *testing.T) {
	o, err := parseMessageArgs("read", []string{"--via", "viber", "--to", "X", "--cached"})
	if err != nil {
		t.Fatal(err)
	}
	if !o.cached {
		t.Error("--cached not parsed")
	}
	o2, _ := parseMessageArgs("read", []string{"--to", "X"})
	if o2.cached {
		t.Error("cached should default false")
	}
}

func TestViberCachePaths(t *testing.T) {
	t.Setenv("VIBER_CACHE_DIR", "/tmp/vibtest")
	if got := viberCacheDir(); got != "/tmp/vibtest" {
		t.Errorf("viberCacheDir = %q", got)
	}
	if got := viberDBPath(); got != filepath.Join("/tmp/vibtest", "viber_export.db") {
		t.Errorf("viberDBPath = %q", got)
	}
}

// TestMessageViberPy runs the reader helper end to end against a fixture DB.
// Skipped where uv is unavailable (e.g. minimal CI images).
func TestMessageViberPy(t *testing.T) {
	uv, err := uvPath()
	if err != nil {
		t.Skip("uv not installed; skipping message_viber_test.py")
	}
	out, err := exec.Command(uv, "run", "--quiet", "--no-project", "--python", "3.12",
		"--", "python", "-I", "message_viber_test.py").CombinedOutput()
	if err != nil {
		t.Fatalf("message_viber_test.py failed: %v\n%s", err, out)
	}
	if !strings.Contains(string(out), "OK") {
		t.Fatalf("reader test did not pass:\n%s", out)
	}
	_ = os.Stdout
}
