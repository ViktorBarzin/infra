package main

import (
	"context"
	"sync"
	"testing"
	"time"
)

// ---- fleet status: the slow steps overlap ---------------------------------------
//
// fleet status is polled every few minutes. Each Vault read is a `vault`
// process and each fleet-ops call an SSH connection, so run one after the
// other they set its latency. These tests hold every call at a gate until
// the others it should overlap with arrive; a serial caller reaches the gate
// alone and is reported.

// gate opens when n callers are waiting at it, or after a timeout. It
// reports whether the caller met the others there.
type gate struct {
	mu      sync.Mutex
	n       int
	arrived int
	open    chan struct{}
}

func newGate(n int) *gate { return &gate{n: n, open: make(chan struct{})} }

func (g *gate) wait() bool {
	g.mu.Lock()
	g.arrived++
	if g.arrived == g.n {
		close(g.open)
	}
	g.mu.Unlock()
	select {
	case <-g.open:
		return true
	case <-time.After(2 * time.Second):
		return false
	}
}

// gatedKV holds every Get at the gate.
type gatedKV struct {
	fleetKV
	g      *gate
	mu     sync.Mutex
	serial []string
}

func (k *gatedKV) Get(path string) (map[string]string, int, error) {
	if !k.g.wait() {
		k.mu.Lock()
		k.serial = append(k.serial, path)
		k.mu.Unlock()
	}
	return k.fleetKV.Get(path)
}

func TestFleetStatusReadsTheVaultPathsAtOnce(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	kv := &gatedKV{fleetKV: w.kv, g: newGate(3)} // the site list, _boot and _provisioner
	w.env.kv = kv

	statusRows(t, w, nil)

	if len(kv.serial) != 0 {
		t.Errorf("Vault reads made alone: %q", kv.serial)
	}
}

func TestFleetStatusAsksABoxForStatusAndHistoryAtOnce(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.history = func(string) (string, error) { return `{"cursor":"` + cursorOld + `","events":[]}`, nil }
	g := newGate(2)
	var mu sync.Mutex
	var serial []string
	inner := w.env.ssh
	w.env.ssh = func(ctx context.Context, host, verb, stdin string) (string, error) {
		if !g.wait() {
			mu.Lock()
			serial = append(serial, verb)
			mu.Unlock()
		}
		return inner(ctx, host, verb, stdin)
	}

	rows := statusRows(t, w, nil)

	if len(serial) != 0 {
		t.Errorf("fleet-ops calls made alone: %q", serial)
	}
	if rows[0]["error"] != nil || rows[0]["history_cursor"] != cursorOld || rows[0]["run"] == nil {
		t.Errorf("row = %v", rows[0])
	}
}

func TestFleetStatusStopsTheHistoryCallWhenStatusFails(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.env.ssh = func(ctx context.Context, host, verb, stdin string) (string, error) {
		if verb == "status" {
			return "", errFleetNotFound
		}
		<-ctx.Done() // a history call that would hang to the time limit
		return "", ctx.Err()
	}

	start := time.Now()
	rows := statusRows(t, w, nil)

	if took := time.Since(start); took > fleetStatusTimeout/4 {
		t.Errorf("status took %s: the history call was not stopped", took)
	}
	if rows[0]["error"] == nil {
		t.Errorf("row = %v, want the status error", rows[0])
	}
}
