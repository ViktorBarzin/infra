package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func probe(h http.HandlerFunc) int {
	w := httptest.NewRecorder()
	h(w, httptest.NewRequest(http.MethodGet, "/", nil))
	return w.Code
}

// The pod is Ready only after its first tick, and live until 5 min pass
// without one. Before the first tick it is live: Init waits for the API
// server after a boot.
func TestHealthProbes(t *testing.T) {
	now := t0
	h := &health{now: func() time.Time { return now }}
	if probe(h.ready) != http.StatusServiceUnavailable || probe(h.live) != http.StatusOK {
		t.Fatal("before the first tick: want not Ready and live")
	}
	h.ticked()
	if probe(h.ready) != http.StatusOK || probe(h.live) != http.StatusOK {
		t.Fatal("after a tick: want Ready and live")
	}
	now = now.Add(5*time.Minute + time.Second)
	if probe(h.live) != http.StatusServiceUnavailable {
		t.Fatal("5 min without a tick: want not live")
	}
}
