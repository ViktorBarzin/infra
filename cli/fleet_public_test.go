package main

import (
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// A fake edge (TLS, certificate for example.com) and a fake DoH endpoint
// that sends example.com to it.
func fakeFleetEdge(t *testing.T, status int, wantUA *string) fleetPublicCheck {
	t.Helper()
	edge := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		*wantUA = r.Header.Get("User-Agent")
		if r.Host != "example.com" || r.URL.Path != "/manifest.json" {
			http.NotFound(w, r)
			return
		}
		w.WriteHeader(status)
	}))
	t.Cleanup(edge.Close)
	doh := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("name") != "example.com" {
			_, _ = w.Write([]byte(`{"Status":3}`))
			return
		}
		_, _ = w.Write([]byte(`{"Answer":[{"type":5,"data":"x.cfargotunnel.com."},{"type":1,"data":"127.0.0.1"}]}`))
	}))
	t.Cleanup(doh.Close)
	_, port, _ := net.SplitHostPort(edge.Listener.Addr().String())
	roots := edge.Client().Transport.(*http.Transport).TLSClientConfig.RootCAs
	return fleetPublicCheck{doh: doh.URL, port: port, roots: roots}
}

func TestFleetPublicCheckServesThroughTheResolvedEdge(t *testing.T) {
	var ua string
	c := fakeFleetEdge(t, http.StatusOK, &ua)
	if err := c.serving("example.com"); err != nil {
		t.Fatalf("serving: %v", err)
	}
	if ua != fleetPublicUA {
		t.Errorf("user agent %q, want %q", ua, fleetPublicUA)
	}
}

func TestFleetPublicCheckReportsAnEdgeError(t *testing.T) {
	var ua string
	c := fakeFleetEdge(t, http.StatusNotFound, &ua)
	err := c.serving("example.com")
	if err == nil || !strings.Contains(err.Error(), "answered 404") {
		t.Fatalf("want a 404 error, got %v", err)
	}
}

func TestFleetPublicCheckReportsAMissingRecord(t *testing.T) {
	var ua string
	c := fakeFleetEdge(t, http.StatusOK, &ua)
	err := c.serving("missing.example.com")
	if err == nil || !strings.Contains(err.Error(), "no public A record") {
		t.Fatalf("want no record, got %v", err)
	}
}
