package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

// TestMain lets the test binary stand in for homelab as the detached usage
// pusher, and keeps every other test from sending records to the real Loki.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == usagePushVerb {
		usagePushMain(os.Args[2:])
		os.Exit(0)
	}
	os.Setenv("HOMELAB_TELEMETRY", "0")
	os.Exit(m.Run())
}

// A Loki that takes the push but answers late must not hold the command, and
// the record must still arrive with labels job/user/verb and no args.
func TestEmitUsageDoesNotWaitForLoki(t *testing.T) {
	got := make(chan []byte, 1)
	loki := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		got <- b
		time.Sleep(2 * time.Second)
	}))
	defer loki.Close()
	t.Setenv("HOMELAB_TELEMETRY", "1")
	t.Setenv("KUBERNETES_SERVICE_HOST", "")
	oldURL, oldIP := usageLokiURL, usageLokiIP
	usageLokiURL, usageLokiIP = loki.URL+"/loki/api/v1/push", "127.0.0.1"
	defer func() { usageLokiURL, usageLokiIP = oldURL, oldIP }()

	start := time.Now()
	emitUsage("metrics query", nil)
	if d := time.Since(start); d > 200*time.Millisecond {
		t.Fatalf("emitUsage took %v; it must not wait for Loki", d)
	}

	select {
	case b := <-got:
		var p lokiPush
		if err := json.Unmarshal(b, &p); err != nil {
			t.Fatalf("push body %q: %v", b, err)
		}
		s := p.Streams[0]
		if s.Stream["job"] != usageJob || s.Stream["verb"] != "metrics query" || s.Stream["user"] == "" || len(s.Stream) != 3 {
			t.Fatalf("labels = %v", s.Stream)
		}
		if line := s.Values[0][1]; !strings.HasPrefix(line, "exit=0 ver=") {
			t.Fatalf("line = %q", line)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no record reached Loki")
	}
}
