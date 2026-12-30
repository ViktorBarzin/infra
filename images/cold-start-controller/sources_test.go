package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

// pressureFixture is node_exporter 1.10.2's answer on the Proxmox host to
// /metrics?collect[]=pressure, captured 2026-12-30.
func pressureFixture(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("testdata/node-exporter-1.10.2-pressure.txt")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// nodeExporter serves body to every request and records the collect[]
// filters it was asked for.
func nodeExporter(t *testing.T, body string, delay time.Duration) (*httptest.Server, *[][]string) {
	t.Helper()
	var asked [][]string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.URL.Query()["collect[]"])
		time.Sleep(delay)
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(srv.Close)
	return srv, &asked
}

func readStall(t *testing.T, r *promReader) (float64, error) {
	t.Helper()
	fams, err := r.Read(context.Background())
	if err != nil {
		return 0, err
	}
	v, ok := counterValue(fams, metricStall)
	if !ok {
		t.Fatalf("Read returned no %s and no error", metricStall)
	}
	return v, nil
}

// pace.signal: the host reader asks node_exporter for its pressure collector
// only, and reads the IO stall counter from that answer.
func TestHostReaderAsksForPressureOnly(t *testing.T) {
	srv, asked := nodeExporter(t, pressureFixture(t), 0)
	r, err := newHostReader(srv.URL+"/metrics", srv.Client())
	if err != nil {
		t.Fatal(err)
	}
	v, err := readStall(t, r)
	if err != nil {
		t.Fatal(err)
	}
	if v != 18941.175312 {
		t.Errorf("stall = %v, want 18941.175312 from the fixture", v)
	}
	if len(*asked) != 1 || strings.Join((*asked)[0], ",") != "pressure" {
		t.Errorf("collect[] = %v, want [pressure]", *asked)
	}
}

// A node_exporter that ignores collect[] answers with every collector; the
// counter is still read.
func TestHostReaderFullBody(t *testing.T) {
	full := "# HELP node_load1 1m load average.\n# TYPE node_load1 gauge\nnode_load1 3.5\n" + pressureFixture(t)
	srv, _ := nodeExporter(t, full, 0)
	r, _ := newHostReader(srv.URL+"/metrics", srv.Client())
	if v, err := readStall(t, r); err != nil || v != 18941.175312 {
		t.Errorf("stall = %v, %v; want 18941.175312", v, err)
	}
}

// An answer without the counter is an error naming it, never a zero.
func TestHostReaderMissingCounter(t *testing.T) {
	srv, _ := nodeExporter(t, "# TYPE node_load1 gauge\nnode_load1 3.5\n", 0)
	r, _ := newHostReader(srv.URL+"/metrics", srv.Client())
	_, err := r.Read(context.Background())
	if err == nil || !strings.Contains(err.Error(), metricStall) {
		t.Errorf("err = %v, want one naming %s", err, metricStall)
	}
}

// A node_exporter slower than the client's timeout is an error, not a hang.
func TestHostReaderSlow(t *testing.T) {
	srv, _ := nodeExporter(t, pressureFixture(t), 300*time.Millisecond)
	client := srv.Client()
	client.Timeout = 50 * time.Millisecond
	r, _ := newHostReader(srv.URL+"/metrics", client)
	if _, err := r.Read(context.Background()); err == nil {
		t.Error("slow node_exporter read without error")
	}
}

// A node_exporter without the pressure collector answers 400.
func TestHostReaderCollectorMissing(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, "Couldn't create filtered metrics handler: couldn't create collector: missing collector: pressure", http.StatusBadRequest)
	}))
	defer srv.Close()
	r, _ := newHostReader(srv.URL+"/metrics", srv.Client())
	if _, err := r.Read(context.Background()); err == nil {
		t.Error("400 read without error")
	}
}

func TestNewHostReaderKeepsQuery(t *testing.T) {
	r, err := newHostReader("http://h:9100/metrics?x=1", http.DefaultClient)
	if err != nil {
		t.Fatal(err)
	}
	if r.url != "http://h:9100/metrics?collect%5B%5D=pressure&x=1" {
		t.Errorf("url = %s", r.url)
	}
	if _, err := newHostReader("://bad", http.DefaultClient); err == nil {
		t.Error("bad URL accepted")
	}
}
