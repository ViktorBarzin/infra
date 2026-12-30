package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"testing"
)

// TestMain keeps every test in this package off the live services.
//
// homelab finds its API keys in the environment and in
// ~/.config/agents/keys.env (agentEnv), defaults its URLs to the live hosts,
// and records every dispatched verb to Loki (emitUsage). A test run by a
// developer inherits all of that, so a test that forgot its httptest server
// wrote to the live memory store with the developer's key, and every
// dispatch test pushed a fake usage event under the developer's name. The
// tests therefore run with a scratch HOME, none of the agent keys, telemetry
// off, and an HTTP client that refuses any address but loopback.
func TestMain(m *testing.M) {
	// A test that runs emitUsage starts this binary as the detached usage
	// pusher (usagePushVerb); act as that child, not as the test runner.
	if len(os.Args) > 1 && os.Args[1] == usagePushVerb {
		usagePushMain(os.Args[2:])
		os.Exit(0)
	}
	home, err := os.MkdirTemp("", "homelab-test-home-")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Setenv("HOME", home)
	for name := range agentKeyNames {
		os.Unsetenv(name)
	}
	os.Unsetenv("CLAUDE_MEMORY_API_KEY")
	os.Unsetenv("CLAUDE_MEMORY_API_URL")
	os.Setenv("HOMELAB_TELEMETRY", "0")
	http.DefaultTransport.(*http.Transport).DialContext = loopbackOnlyDial
	code := m.Run()
	os.RemoveAll(home)
	os.Exit(code)
}

// loopbackOnlyDial is http.DefaultTransport's dialer under test: a test
// talks to its own httptest server, never to a host on the network.
func loopbackOnlyDial(ctx context.Context, network, addr string) (net.Conn, error) {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	if ip := net.ParseIP(host); host != "localhost" && (ip == nil || !ip.IsLoopback()) {
		return nil, fmt.Errorf("test dialled %s: tests must use an httptest server, not the network", addr)
	}
	return (&net.Dialer{}).DialContext(ctx, network, addr)
}
