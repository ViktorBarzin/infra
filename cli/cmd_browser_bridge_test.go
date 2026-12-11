package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	bbcli "github.com/ViktorBarzin/browser-bridge/cli"
)

// Every verb the browser-bridge CLI package offers is a `homelab browser
// bridge` verb, at the tier its Write flag asks for. A verb added upstream
// shows up here on the next module bump with no edit.
func TestBridgeRegistersEveryUpstreamVerbAtItsTier(t *testing.T) {
	found := map[string]Command{}
	for _, c := range buildRegistry() {
		found[c.name()] = c
	}
	for _, v := range bbcli.Commands() {
		c, ok := found["browser bridge "+v.Name]
		if !ok {
			t.Errorf("verb %q is not registered", v.Name)
			continue
		}
		want := TierRead
		if v.Write {
			want = TierWrite
		}
		if c.Tier != want {
			t.Errorf("%q is tier %q, want %q", v.Name, c.Tier, want)
		}
		if c.Run == nil || c.Summary == "" {
			t.Errorf("%q has no Run or no Summary", v.Name)
		}
	}
	for _, name := range []string{"browser bridge", "browser bridge invite", "browser bridge uninvite"} {
		if _, ok := found[name]; !ok {
			t.Errorf("%q is not registered", name)
		}
	}
	for _, name := range []string{"browser bridge invite", "browser bridge uninvite"} {
		if found[name].Tier != TierWrite {
			t.Errorf("%q must be a write verb", name)
		}
	}
	// `homelab browser` must still list run and bridge side by side.
	for _, sibling := range []string{"browser", "browser run", "browser open", "browser ls"} {
		if _, ok := found[sibling]; !ok {
			t.Errorf("registering bridge lost the existing verb %q", sibling)
		}
	}
	if _, ok := found["browser bridge eval"]; ok {
		t.Error("browser bridge eval is registered; the Chrome Web Store forbids it")
	}
}

func TestBridgeHelpNamesTheHomelabProgramAndServer(t *testing.T) {
	var out bytes.Buffer
	if code := bridgeGroup(nil, &out); code != 0 {
		t.Fatalf("bare help exited %d", code)
	}
	for _, want := range []string{"homelab browser bridge tabs", "homelab browser run", "uninvite", bridgeServer} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("help does not mention %q:\n%s", want, out.String())
		}
	}
}

func TestBridgeGuestNameRules(t *testing.T) {
	for _, ok := range []string{"dave", "dave.k", "a1", "x_y-z"} {
		if err := bridgeGuestName(ok); err != nil {
			t.Errorf("%q refused: %v", ok, err)
		}
	}
	for _, bad := range []string{"", "Dave", "guest-dave", "-dave", "a b", "dave/../x", strings.Repeat("a", 33)} {
		if err := bridgeGuestName(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
}

// fakeProvisioner records what invite and uninvite send.
type fakeProvisioner struct {
	method, path, auth string
	body               map[string]string
	status             int
	reply              string
}

func (f *fakeProvisioner) serve(t *testing.T) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.method, f.path, f.auth = r.Method, r.URL.Path, r.Header.Get("Authorization")
		raw, _ := io.ReadAll(r.Body)
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &f.body); err != nil {
				t.Errorf("body is not JSON: %s", raw)
			}
		}
		w.WriteHeader(f.status)
		_, _ = io.WriteString(w, f.reply)
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestBridgeInviteMintsAGuestTokenAndStoresIt(t *testing.T) {
	f := &fakeProvisioner{status: http.StatusCreated, reply: `{"token":"bbt_secret","osUser":"guest-dave"}`}
	srv := f.serve(t)
	var storedName, storedToken string
	d := bridgeGuestDeps{
		server:         srv.URL,
		http:           srv.Client(),
		provisionToken: func() (string, error) { return "prov", nil },
		storeToken: func(name, token string) error {
			storedName, storedToken = name, token
			return nil
		},
	}
	var out bytes.Buffer
	if err := bridgeInvite(d, "dave", &out); err != nil {
		t.Fatalf("invite: %v", err)
	}
	if f.method != http.MethodPost || f.path != "/v1/provision/tokens" || f.auth != "Bearer prov" {
		t.Errorf("sent %s %s auth %q", f.method, f.path, f.auth)
	}
	if f.body["osUser"] != "guest-dave" || f.body["authentikUser"] != "guest-dave" {
		t.Errorf("body %v, want osUser and authentikUser guest-dave", f.body)
	}
	if storedName != "dave" || storedToken != "bbt_secret" {
		t.Errorf("stored %q=%q", storedName, storedToken)
	}
	for _, want := range []string{
		"install-cli.sh",
		"browser-bridge login --server " + srv.URL + " --token bbt_secret",
		"browser-bridge pair",
		"chromewebstore.google.com",
		"24 hours",
		"homelab browser bridge uninvite dave",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("onboarding text does not mention %q:\n%s", want, out.String())
		}
	}
}

// The server answers the token once. If Vault refuses it, the guest still has
// to get it, so invite prints it and says the copy is missing.
func TestBridgeInvitePrintsTheTokenWhenVaultRefuses(t *testing.T) {
	f := &fakeProvisioner{status: http.StatusCreated, reply: `{"token":"bbt_secret"}`}
	srv := f.serve(t)
	d := bridgeGuestDeps{
		server: srv.URL, http: srv.Client(),
		provisionToken: func() (string, error) { return "prov", nil },
		storeToken:     func(string, string) error { return errors.New("permission denied") },
	}
	var out bytes.Buffer
	err := bridgeInvite(d, "dave", &out)
	if err == nil || !strings.Contains(err.Error(), "secret/browser-bridge/guests/dave") {
		t.Fatalf("want an error naming the Vault path, got %v", err)
	}
	if !strings.Contains(out.String(), "bbt_secret") {
		t.Errorf("the token was lost:\n%s", out.String())
	}
}

func TestBridgeInviteStopsOnAServerError(t *testing.T) {
	f := &fakeProvisioner{status: http.StatusUnauthorized, reply: `{"error":{"code":"unauthorized","message":"bad bearer"}}`}
	srv := f.serve(t)
	stored := false
	d := bridgeGuestDeps{
		server: srv.URL, http: srv.Client(),
		provisionToken: func() (string, error) { return "prov", nil },
		storeToken:     func(string, string) error { stored = true; return nil },
	}
	err := bridgeInvite(d, "dave", io.Discard)
	if err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("want a 401 error, got %v", err)
	}
	if stored {
		t.Error("stored a token after a failed mint")
	}
}

func TestBridgeUninviteRemovesTheGuest(t *testing.T) {
	f := &fakeProvisioner{status: http.StatusOK, reply: `{"ok":true,"browsersRevoked":2}`}
	srv := f.serve(t)
	d := bridgeGuestDeps{
		server: srv.URL, http: srv.Client(),
		provisionToken: func() (string, error) { return "prov", nil },
	}
	var out bytes.Buffer
	if err := bridgeUninvite(d, "dave", &out); err != nil {
		t.Fatalf("uninvite: %v", err)
	}
	if f.method != http.MethodDelete || f.path != "/v1/provision/guests/guest-dave" || f.auth != "Bearer prov" {
		t.Errorf("sent %s %s auth %q", f.method, f.path, f.auth)
	}
	if !strings.Contains(out.String(), "2 browsers") {
		t.Errorf("output does not report the revoked browsers:\n%s", out.String())
	}
}

// homelab how must route "act as me on a site I am logged into" here, and must
// NOT take the anti-bot questions off `homelab browser run`.
func TestBridgeCapabilityRouting(t *testing.T) {
	cases := []struct {
		task string
		want string
	}{
		{"act as me on a site I am logged into", "browser bridge"},
		{"use my own browser session", "browser bridge"},
		{"drive the tab I already have open", "browser bridge"},
		{"read the form I half filled in", "browser bridge"},
		{"look at the tabs open on my screen", "browser bridge"},
		{"my chrome extension is not connecting", "browser bridge"},
		{"cloudflare is blocking the headless browser", "browser run"},
		{"the site flags automation and the submit silently fails", "browser run"},
	}
	for _, c := range cases {
		t.Run(c.task, func(t *testing.T) {
			hits := matchCapabilities(capabilities(), c.task)
			if len(hits) == 0 {
				t.Fatalf("no capability matched %q", c.task)
			}
			if !strings.Contains(hits[0].Use, c.want) {
				t.Fatalf("top hit for %q is %q (%s), want one naming %q",
					c.task, hits[0].Intent, hits[0].Use, c.want)
			}
		})
	}
}

func TestBridgeCapabilityIsFindableByItsWords(t *testing.T) {
	var row *capability
	for i, c := range capabilities() {
		if strings.Contains(c.Use, "browser bridge") {
			row = &capabilities()[i]
			break
		}
	}
	if row == nil {
		t.Fatal("no capability row names homelab browser bridge")
	}
	for _, syn := range []string{"tabs", "logged in", "my chrome", "extension", "already open"} {
		found := false
		for _, s := range row.Synonyms {
			if s == syn {
				found = true
			}
		}
		if !found {
			t.Errorf("the bridge capability is not findable by %q", syn)
		}
	}
	if row.Instead == "" {
		t.Error("the row names no built-in it has to beat")
	}
}
