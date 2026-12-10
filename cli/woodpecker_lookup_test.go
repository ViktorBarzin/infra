package main

import (
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// fakeWoodpecker answers /api/repos/lookup/<full> from known (full name -> id),
// with an empty-bodied 404 for anything else, which is what the real API does.
func fakeWoodpecker(t *testing.T, known map[string]int, hits *int32) *wpClient {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(hits, 1)
		full := strings.TrimPrefix(r.URL.Path, "/api/repos/lookup/")
		id, ok := known[full]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Write([]byte(`{"id":` + strconv.Itoa(id) + `}`))
	}))
	t.Cleanup(srv.Close)
	return &wpClient{base: srv.URL, token: "t", http: srv.Client(), retry: time.Millisecond}
}

// infra#285: a tv clone's origin says viktor/tv, but Woodpecker only holds the
// GitHub-forge registration ViktorBarzin/tv. The lookup must find it.
func TestLookupRepoFallsBackToGitHubMirror(t *testing.T) {
	var hits int32
	c := fakeWoodpecker(t, map[string]int{"ViktorBarzin/tv": 10}, &hits)
	id, used, err := c.lookupRepo("viktor", "tv")
	if err != nil {
		t.Fatalf("lookupRepo: %v", err)
	}
	if id != 10 || used != "ViktorBarzin/tv" {
		t.Fatalf("got id=%d used=%q, want 10 ViktorBarzin/tv", id, used)
	}
	if hits != 2 {
		t.Fatalf("want exactly 2 lookups (no 404 retries), got %d", hits)
	}
}

// A Forgejo registration that exists is used as-is (infra itself is viktor/infra = 82).
func TestLookupRepoPrefersTheNameAsGiven(t *testing.T) {
	var hits int32
	c := fakeWoodpecker(t, map[string]int{"viktor/infra": 82, "ViktorBarzin/infra": 1}, &hits)
	id, used, err := c.lookupRepo("viktor", "infra")
	if err != nil || id != 82 || used != "viktor/infra" {
		t.Fatalf("got %d %q %v, want 82 viktor/infra", id, used, err)
	}
}

// A repo Woodpecker does not know fails fast, naming what it tried, instead of
// retrying a 404 labelled "(empty/5xx, retrying)".
func TestLookupRepoUnknownFailsFastWithNames(t *testing.T) {
	var hits int32
	c := fakeWoodpecker(t, map[string]int{}, &hits)
	_, _, err := c.lookupRepo("viktor", "book-search")
	if err == nil {
		t.Fatal("want an error for an unregistered repo")
	}
	msg := err.Error()
	for _, want := range []string{"viktor/book-search", "ViktorBarzin/book-search", "404"} {
		if !strings.Contains(msg, want) {
			t.Errorf("error %q should name %q", msg, want)
		}
	}
	if strings.Contains(msg, "retrying") {
		t.Errorf("error %q still claims a retry", msg)
	}
	if hits != 2 {
		t.Fatalf("want 2 lookups, got %d", hits)
	}
}

// An owner other than viktor gets no fallback guess.
func TestLookupRepoNoFallbackForOtherOwners(t *testing.T) {
	var hits int32
	c := fakeWoodpecker(t, map[string]int{"ViktorBarzin/x": 3}, &hits)
	if _, _, err := c.lookupRepo("someone", "x"); err == nil {
		t.Fatal("want an error")
	}
	if hits != 1 {
		t.Fatalf("want 1 lookup, got %d", hits)
	}
}

// 5xx and empty 2xx bodies are still retried; a 4xx is not.
func TestGetJSONRetriesOnlyTransient(t *testing.T) {
	var n int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch atomic.AddInt32(&n, 1) {
		case 1:
			w.WriteHeader(http.StatusBadGateway)
		case 2:
			// 200 with an empty body
		default:
			w.Write([]byte(`{"id":7}`))
		}
	}))
	defer srv.Close()
	c := &wpClient{base: srv.URL, token: "t", http: srv.Client(), retry: time.Millisecond}
	var r struct{ ID int }
	if err := c.getJSON("/x", &r); err != nil || r.ID != 7 {
		t.Fatalf("got %v id=%d, want id 7 after two retries", err, r.ID)
	}

	var m int32
	srv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&m, 1)
		w.WriteHeader(http.StatusForbidden)
	}))
	defer srv2.Close()
	c2 := &wpClient{base: srv2.URL, token: "t", http: srv2.Client(), retry: time.Millisecond}
	if err := c2.getJSON("/x", &r); err == nil || m != 1 {
		t.Fatalf("4xx: err=%v after %d calls, want an error after 1", err, m)
	}
}
