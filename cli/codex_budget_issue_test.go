package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

type cbForgejo struct {
	srv   *httptest.Server
	creds string
	posts atomic.Int32
	body  atomic.Value
}

const cbFakeForgejoToken = "fake-forgejo-token"

func newCBForgejo(t *testing.T) *cbForgejo {
	t.Helper()
	f := &cbForgejo{}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "token "+cbFakeForgejoToken {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/repos/viktor/infra/labels":
			_, _ = w.Write([]byte(`[{"id":3,"name":"change"},{"id":9,"name":"broken"}]`))
		case r.Method == http.MethodPost && r.URL.Path == "/repos/viktor/infra/issues":
			f.posts.Add(1)
			var req codexIssueRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("issue body: %v", err)
			}
			f.body.Store(req)
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"number":312,"id":9999}`))
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(f.srv.Close)
	f.creds = filepath.Join(t.TempDir(), ".git-credentials")
	content := "https://someone:gh-token@github.com\nhttps://wizard:" + cbFakeForgejoToken + "@forgejo.viktorbarzin.me\n"
	if err := os.WriteFile(f.creds, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return f
}

func TestCodexBudget_issue(t *testing.T) {
	t.Run("reading.stop-on-refusal/the Forgejo token comes from the git credentials", func(t *testing.T) {
		f := newCBForgejo(t)
		tok, err := codexForgejoToken(f.creds)
		if err != nil || tok != cbFakeForgejoToken {
			t.Fatalf("token %q err %v", tok, err)
		}
		if _, err := codexForgejoToken(filepath.Join(t.TempDir(), "none")); err == nil {
			t.Fatal("missing credentials gave no error")
		}
	})
	t.Run("reading.stop-on-refusal/one broken issue with how to clear and no token", func(t *testing.T) {
		f := newCBForgejo(t)
		n, err := fileCodexStopIssue(f.srv.Client(), f.srv.URL, cbFakeForgejoToken, codexStop{At: cbT0, By: "emo", Status: 429})
		if err != nil || n != 312 {
			t.Fatalf("issue %d err %v", n, err)
		}
		req := f.body.Load().(codexIssueRequest)
		if len(req.Labels) != 1 || req.Labels[0] != 9 {
			t.Fatalf("labels %v, want [9]", req.Labels)
		}
		for _, want := range []string{"429", "emo", "homelab codex budget --clear-stop", "2026-12-12T10:00:00Z"} {
			if !strings.Contains(req.Title+req.Body, want) {
				t.Fatalf("issue lacks %q: %s\n%s", want, req.Title, req.Body)
			}
		}
		if strings.Contains(req.Body, cbFakeForgejoToken) {
			t.Fatal("issue body holds the token")
		}
	})
	t.Run("reading.stop-on-refusal/a 429 issue says to wait an hour before clearing", func(t *testing.T) {
		f := newCBForgejo(t)
		if _, err := fileCodexStopIssue(f.srv.Client(), f.srv.URL, cbFakeForgejoToken, codexStop{At: cbT0, By: "emo", Status: 429}); err != nil {
			t.Fatal(err)
		}
		body := f.body.Load().(codexIssueRequest).Body
		wait := strings.Index(body, "wait at least an hour")
		clear := strings.Index(body, "homelab codex budget --clear-stop")
		if wait < 0 || clear < 0 || wait > clear {
			t.Fatalf("429 issue must say to wait at least an hour before the clear command:\n%s", body)
		}
	})
	t.Run("reading.stop-on-refusal/a 401 issue names a revoked sign-in, not an expired one", func(t *testing.T) {
		f := newCBForgejo(t)
		if _, err := fileCodexStopIssue(f.srv.Client(), f.srv.URL, cbFakeForgejoToken, codexStop{At: cbT0, By: "wizard", Status: 401}); err != nil {
			t.Fatal(err)
		}
		body := f.body.Load().(codexIssueRequest).Body
		if strings.Contains(body, "expired") {
			t.Fatalf("401 issue blames an expired sign-in, but expired ones send no request:\n%s", body)
		}
		for _, want := range []string{"no longer valid", "Owner", "last_refresh"} {
			if !strings.Contains(body, want) {
				t.Fatalf("401 issue lacks %q:\n%s", want, body)
			}
		}
	})
}
