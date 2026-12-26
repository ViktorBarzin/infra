package main

import (
	"net"
	"net/http"
	"strings"
	"testing"
)

// host.signin-on-demand: a refused connection to an on-demand account's relay
// signs the user in once, then the call is made again.
func TestViberSigninOnDemand(t *testing.T) {
	newRefusing := func(t *testing.T) (viberTestEnv, string) {
		t.Helper()
		env := newViberTestEnv(t, newFake().on("GET /chats", jsonStub(`[{"id":1,"name":"Viki"}]`)))
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		addr := l.Addr().String()
		l.Close() // nothing listens: the call is refused
		env.c.baseURL = "http://" + addr
		env.c.http = viberHTTPClient()
		return env, addr
	}

	t.Run("host.signin-on-demand/refused call signs in and retries", func(t *testing.T) {
		env, addr := newRefusing(t)
		calls := 0
		env.c.signin = func() error {
			calls++
			l, err := net.Listen("tcp", addr)
			if err != nil {
				return err
			}
			srv := &http.Server{Handler: env.fake}
			go srv.Serve(l)
			t.Cleanup(func() { srv.Close() })
			return nil
		}
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
		if calls != 1 {
			t.Errorf("signin ran %d times, want 1", calls)
		}
		if !strings.Contains(env.stdout.String(), "Viki") {
			t.Errorf("stdout = %q", env.stdout.String())
		}
	})

	t.Run("host.signin-on-demand/a cold Viber after sign-in gets 5 minutes", func(t *testing.T) {
		env, addr := newRefusing(t)
		starting := make([]viberStub, 0, 61)
		for i := 0; i < 60; i++ { // 60 polls of 2 s: 2 minutes of "starting"
			starting = append(starting, statusStub(http.StatusAccepted, ""))
		}
		env.fake.on("GET /chats", append(starting, jsonStub(`[{"id":1,"name":"Viki"}]`))...)
		env.c.signin = func() error {
			l, err := net.Listen("tcp", addr)
			if err != nil {
				return err
			}
			srv := &http.Server{Handler: env.fake}
			go srv.Serve(l)
			t.Cleanup(func() { srv.Close() })
			return nil
		}
		if err := env.c.contacts(""); err != nil {
			t.Fatal(err)
		}
	})

	t.Run("host.signin-on-demand/signs in at most once per call", func(t *testing.T) {
		env, _ := newRefusing(t)
		calls := 0
		env.c.signin = func() error { calls++; return nil } // the relay never comes up
		err := env.c.contacts("")
		if err == nil || !strings.Contains(err.Error(), "cannot reach the Viber relay") {
			t.Errorf("err = %v", err)
		}
		if calls != 1 {
			t.Errorf("signin ran %d times, want 1", calls)
		}
	})

	t.Run("host.auto-signin/an always-signed-in account never signs in", func(t *testing.T) {
		env, _ := newRefusing(t)
		err := env.c.contacts("") // signin is nil, as for wizard
		if err == nil || !strings.Contains(err.Error(), "cannot reach the Viber relay") {
			t.Errorf("err = %v", err)
		}
	})
}
