package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func portOf(t *testing.T, ts *httptest.Server) int {
	t.Helper()
	u, err := url.Parse(ts.URL)
	if err != nil {
		t.Fatalf("parse %s: %v", ts.URL, err)
	}
	p, err := strconv.Atoi(u.Port())
	if err != nil {
		t.Fatalf("port %s: %v", u.Port(), err)
	}
	return p
}

func TestIsDocumentNav(t *testing.T) {
	cases := []struct {
		name    string
		method  string
		headers map[string]string
		want    bool
	}{
		{"GET sec-fetch-dest document", "GET", map[string]string{"Sec-Fetch-Dest": "document"}, true},
		{"GET accept html (no sec-fetch)", "GET", map[string]string{"Accept": "text/html,application/xhtml+xml"}, true},
		{"GET xhr empty dest beats accept", "GET", map[string]string{"Sec-Fetch-Dest": "empty", "Accept": "text/html"}, false},
		{"GET json", "GET", map[string]string{"Accept": "application/json"}, false},
		{"POST html", "POST", map[string]string{"Accept": "text/html"}, false},
		{"GET no headers", "GET", map[string]string{}, false},
		{"mode.sign-in-in-pane: GET sec-fetch-dest iframe", "GET", map[string]string{"Sec-Fetch-Dest": "iframe"}, true},
		{"mode.sign-in-in-pane: GET sec-fetch-dest image", "GET", map[string]string{"Sec-Fetch-Dest": "image"}, false},
		{"mode.sign-in-in-pane: GET sec-fetch-dest script", "GET", map[string]string{"Sec-Fetch-Dest": "script"}, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r, _ := http.NewRequest(c.method, "/", nil)
			for k, v := range c.headers {
				r.Header.Set(k, v)
			}
			if got := isDocumentNav(r); got != c.want {
				t.Errorf("isDocumentNav = %v, want %v", got, c.want)
			}
		})
	}
}

func sessionServer(status int, body string) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/auth/session" {
			http.NotFound(w, r)
			return
		}
		w.WriteHeader(status)
		_, _ = w.Write([]byte(body))
	}))
}

func TestSessionValid(t *testing.T) {
	ck := &http.Cookie{Name: cookieName, Value: "x"}

	t.Run("authenticated true -> valid", func(t *testing.T) {
		ts := sessionServer(200, `{"authenticated":true}`)
		defer ts.Close()
		if !sessionValid(entry{Port: portOf(t, ts)}, ck) {
			t.Fatal("want valid (true) for authenticated:true")
		}
	})
	t.Run("authenticated false -> invalid", func(t *testing.T) {
		ts := sessionServer(200, `{"authenticated":false}`)
		defer ts.Close()
		if sessionValid(entry{Port: portOf(t, ts)}, ck) {
			t.Fatal("want invalid (false) for authenticated:false")
		}
	})
	t.Run("500 -> fail-open valid", func(t *testing.T) {
		ts := sessionServer(500, `boom`)
		defer ts.Close()
		if !sessionValid(entry{Port: portOf(t, ts)}, ck) {
			t.Fatal("want fail-open true on 500")
		}
	})
	t.Run("malformed json -> fail-open valid", func(t *testing.T) {
		ts := sessionServer(200, `not json`)
		defer ts.Close()
		if !sessionValid(entry{Port: portOf(t, ts)}, ck) {
			t.Fatal("want fail-open true on unparseable body")
		}
	})
	t.Run("unreachable -> fail-open valid", func(t *testing.T) {
		ts := sessionServer(200, `{"authenticated":false}`)
		p := portOf(t, ts)
		ts.Close() // nothing listening now
		if !sessionValid(entry{Port: p}, ck) {
			t.Fatal("want fail-open true on connection refused")
		}
	})
}

// fakeInstance serves the three endpoints the dispatcher touches: the session
// check, the bootstrap exchange, and a catch-all standing in for the proxied app.
func fakeInstance(authenticated bool, bootstrapCalled *bool) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/auth/session":
			if authenticated {
				_, _ = w.Write([]byte(`{"authenticated":true}`))
			} else {
				_, _ = w.Write([]byte(`{"authenticated":false}`))
			}
		case "/api/auth/bootstrap":
			if bootstrapCalled != nil {
				*bootstrapCalled = true
			}
			http.SetCookie(w, &http.Cookie{Name: cookieName, Value: "fresh", Path: "/"})
			_, _ = w.Write([]byte(`{"authenticated":true}`))
		case "/api/auth/browser-session":
			http.NotFound(w, r) // models a 0.0.24 instance: the 0.0.25 endpoint is absent
		default:
			_, _ = w.Write([]byte("APP"))
		}
	}))
}

func setTable(port int) {
	mu.Lock()
	table = map[string]entry{"vbarzin": {OsUser: "wizard", Port: port, Host: "t3"}}
	mu.Unlock()
}

// asOwner makes r a request Traefik would forward for wizard's own host: the
// Host it was sent to, the lobby proxy secret, and Authentik's username.
func asOwner(r *http.Request) {
	r.Host = "t3.viktorbarzin.me"
	r.Header.Set(secretHeader, testSecret)
	r.Header.Set("X-authentik-username", "vbarzin@gmail.com")
}

func TestHandlerRepairsOnInvalidCookieDocNav(t *testing.T) {
	called := false
	ts := fakeInstance(false, &called)
	defer ts.Close()
	setTable(portOf(t, ts))

	orig := mintToken
	mintToken = func(string) ([]byte, error) { return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "document")
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "stale"})
	w := httptest.NewRecorder()

	handler(w, r)

	if w.Code != http.StatusFound {
		t.Fatalf("stale cookie on doc-nav should re-pair (302), got %d body=%q", w.Code, w.Body.String())
	}
	if !called {
		t.Fatal("expected bootstrap to be called during re-pair")
	}
	cookies := w.Result().Cookies()
	if len(cookies) == 0 || cookies[0].Value != "fresh" {
		t.Fatalf("expected fresh t3_session relayed, got %+v", cookies)
	}
}

// mode.sign-in-in-pane: the lobby frames T3 in an iframe, so a lapsed T3
// session is first seen on an iframe navigation. It must re-pair as a
// top-level navigation does, not fall through to T3's own pairing page.
func TestHandlerRepairsOnInvalidCookieIframeNav(t *testing.T) {
	called := false
	ts := fakeInstance(false, &called)
	defer ts.Close()
	setTable(portOf(t, ts))

	orig := mintToken
	mintToken = func(string) ([]byte, error) { return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "iframe")
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "stale"})
	w := httptest.NewRecorder()

	handler(w, r)

	if w.Code != http.StatusFound {
		t.Fatalf("mode.sign-in-in-pane: a stale T3 cookie on an iframe navigation should re-pair (302), got %d body=%q", w.Code, w.Body.String())
	}
	if !called {
		t.Fatal("expected bootstrap to be called during re-pair")
	}
	cookies := w.Result().Cookies()
	if len(cookies) == 0 || cookies[0].Value != "fresh" {
		t.Fatalf("expected fresh t3_session relayed, got %+v", cookies)
	}
}

const deepLink = "/797957f3-ab93-4bfd-a303-75756df3472b/thread-1"

// mode.deep-link: the lobby opens a thread as /<environmentId>/<threadId>.
// When that first request has to pair, the 302 must return the browser to
// the thread it asked for, not to T3's home page.
func TestAutoPairRedirectsToRequestedURI(t *testing.T) {
	orig := mintToken
	mintToken = func(string) ([]byte, error) { return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	for _, tc := range []struct {
		name, method, target, want string
	}{
		{"mode.deep-link: first pairing lands on the requested thread", "GET", deepLink, deepLink},
		{"mode.deep-link: query string survives", "GET", "/a/b?x=1", "/a/b?x=1"},
		{"mode.deep-link: root stays root", "GET", "/", "/"},
		{"mode.deep-link: HEAD keeps the URI", "HEAD", deepLink, deepLink},
		{"mode.deep-link: POST goes to root", "POST", "/api/x", "/"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ts := pairInstance("/api/auth/browser-session", nil)
			defer ts.Close()
			setTable(portOf(t, ts))

			r := httptest.NewRequest(tc.method, tc.target, nil)
			asOwner(r) // no cookie -> autoPair
			w := httptest.NewRecorder()
			handler(w, r)

			if w.Code != http.StatusFound {
				t.Fatalf("want 302, got %d body=%q", w.Code, w.Body.String())
			}
			if got := w.Header().Get("Location"); got != tc.want {
				t.Fatalf("Location = %q, want %q", got, tc.want)
			}
		})
	}

	// A path that starts with "//" must not become a protocol-relative
	// Location (an open redirect to another host).
	for _, p := range []string{"//evil.example/x", "/\\evil.example/x"} {
		t.Run("mode.deep-link: no open redirect for "+p, func(t *testing.T) {
			ts := pairInstance("/api/auth/browser-session", nil)
			defer ts.Close()
			setTable(portOf(t, ts))

			r := httptest.NewRequest("GET", "/", nil)
			r.URL.Path = p
			r.URL.RawPath = ""
			asOwner(r)
			w := httptest.NewRecorder()
			handler(w, r)

			loc := w.Header().Get("Location")
			if w.Code != http.StatusFound {
				t.Fatalf("want 302, got %d", w.Code)
			}
			if !strings.HasPrefix(loc, "/") || strings.HasPrefix(loc, "//") || strings.HasPrefix(loc, "/\\") {
				t.Fatalf("Location %q must be a single-slash local path", loc)
			}
			u, err := url.Parse(loc)
			if err != nil || u.Host != "" {
				t.Fatalf("Location %q must carry no host (parsed host %q, err %v)", loc, u.Host, err)
			}
		})
	}
}

// mode.deep-link + mode.sign-in-in-pane: a re-pair on an iframe navigation of
// a deep link returns to that deep link.
func TestHandlerRepairRedirectsToRequestedURI(t *testing.T) {
	ts := fakeInstance(false, nil)
	defer ts.Close()
	setTable(portOf(t, ts))

	orig := mintToken
	mintToken = func(string) ([]byte, error) { return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	r := httptest.NewRequest("GET", deepLink, nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "iframe")
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "stale"})
	w := httptest.NewRecorder()

	handler(w, r)

	if w.Code != http.StatusFound {
		t.Fatalf("want 302 re-pair, got %d body=%q", w.Code, w.Body.String())
	}
	if got := w.Header().Get("Location"); got != deepLink {
		t.Fatalf("Location = %q, want %q", got, deepLink)
	}
}

func TestHandlerProxiesOnValidCookie(t *testing.T) {
	ts := fakeInstance(true, nil)
	defer ts.Close()
	setTable(portOf(t, ts))

	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "document")
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "good"})
	w := httptest.NewRecorder()

	handler(w, r)

	if w.Code != http.StatusOK || w.Body.String() != "APP" {
		t.Fatalf("valid cookie should proxy (200 APP), got %d %q", w.Code, w.Body.String())
	}
}

func TestHandlerProxiesXHREvenIfCookieInvalid(t *testing.T) {
	called := false
	ts := fakeInstance(false, &called) // session would say invalid, but XHR must NOT be re-paired
	defer ts.Close()
	setTable(portOf(t, ts))

	r := httptest.NewRequest("GET", "/api/threads", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "empty") // XHR/fetch, not a document nav
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "stale"})
	w := httptest.NewRecorder()

	handler(w, r)

	if called {
		t.Fatal("must NOT re-pair (302) a non-document sub-request — would corrupt the SPA fetch contract")
	}
	if w.Code != http.StatusOK || w.Body.String() != "APP" {
		t.Fatalf("XHR should proxy through, got %d %q", w.Code, w.Body.String())
	}
}

// pairInstance simulates a t3 instance that exposes pairing at exactly one path
// (200 + t3_session) and 404s the other known path — modeling the 0.0.25 rename of
// /api/auth/bootstrap -> /api/auth/browser-session. records which path was hit.
func pairInstance(pairPath string, hit *string) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/auth/browser-session", "/api/auth/bootstrap":
			if r.URL.Path != pairPath {
				http.NotFound(w, r) // endpoint absent in this t3 version
				return
			}
			if hit != nil {
				*hit = r.URL.Path
			}
			http.SetCookie(w, &http.Cookie{Name: cookieName, Value: "fresh", Path: "/"})
			_, _ = w.Write([]byte(`{"authenticated":true}`))
		default:
			http.NotFound(w, r)
		}
	}))
}

// TestAutoPairAcrossVersions: one dispatch binary must pair against BOTH the
// 0.0.24 endpoint (/api/auth/bootstrap) and the 0.0.25 one (/api/auth/browser-session),
// so the pin can move forward (and survive rolling-restart skew) without a 502 storm.
func TestAutoPairAcrossVersions(t *testing.T) {
	orig := mintToken
	mintToken = func(string) ([]byte, error) { return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	for _, tc := range []struct{ name, pairPath string }{
		{"0.0.25 browser-session", "/api/auth/browser-session"},
		{"0.0.24 bootstrap", "/api/auth/bootstrap"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var hit string
			ts := pairInstance(tc.pairPath, &hit)
			defer ts.Close()
			setTable(portOf(t, ts))

			r := httptest.NewRequest("GET", "/", nil)
			asOwner(r) // no cookie -> autoPair
			w := httptest.NewRecorder()
			handler(w, r)

			if w.Code != http.StatusFound {
				t.Fatalf("want 302 re-pair, got %d body=%q", w.Code, w.Body.String())
			}
			if hit != tc.pairPath {
				t.Fatalf("want pairing via %s, hit=%q", tc.pairPath, hit)
			}
			if cs := w.Result().Cookies(); len(cs) == 0 || cs[0].Value != "fresh" {
				t.Fatalf("want fresh t3_session relayed, got %+v", cs)
			}
		})
	}
}

// TestExchangeCredentialReportsEndpoint: exchangeCredential must report WHICH
// pairing endpoint accepted the credential, so the dispatch can log it and we
// can alert on the browser-session -> bootstrap fallback rate (a non-zero rate
// means the running t3 build moved/renamed the pairing API — contract drift, the
// 2026-06-09 failure class). fallback = endpoint is not the first-preference one.
func TestExchangeCredentialReportsEndpoint(t *testing.T) {
	for _, tc := range []struct {
		name, pairPath, wantEP string
		wantFallback           bool
	}{
		{"0.0.25 browser-session (primary)", "/api/auth/browser-session", "/api/auth/browser-session", false},
		{"0.0.24 bootstrap (fallback)", "/api/auth/bootstrap", "/api/auth/bootstrap", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var hit string
			ts := pairInstance(tc.pairPath, &hit)
			defer ts.Close()

			resp, ep, err := exchangeCredential(portOf(t, ts), "tok")
			if err != nil {
				t.Fatalf("exchangeCredential: %v", err)
			}
			defer resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("status = %d, want 200", resp.StatusCode)
			}
			if ep != tc.wantEP {
				t.Fatalf("endpoint = %q, want %q", ep, tc.wantEP)
			}
			if gotFallback := ep != pairEndpoints[0]; gotFallback != tc.wantFallback {
				t.Fatalf("fallback = %v, want %v", gotFallback, tc.wantFallback)
			}
		})
	}
}

func TestProbeHealthz(t *testing.T) {
	mux := http.NewServeMux()
	registerProbe(mux)
	ts := httptest.NewServer(mux)
	defer ts.Close()
	resp, err := http.Get(ts.URL + "/probe/healthz")
	if err != nil {
		t.Fatalf("GET /probe/healthz: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Errorf("status = %d, want 200", resp.StatusCode)
	}
}

func TestProbeWSEcho(t *testing.T) {
	mux := http.NewServeMux()
	registerProbe(mux)
	ts := httptest.NewServer(mux)
	defer ts.Close()
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/probe/ws"
	c, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("dial %s: %v", wsURL, err)
	}
	defer c.Close()
	for _, msg := range []string{"ping 1718000000", "ping 1718000010"} {
		if err := c.WriteMessage(websocket.TextMessage, []byte(msg)); err != nil {
			t.Fatalf("write: %v", err)
		}
		_, got, err := c.ReadMessage()
		if err != nil {
			t.Fatalf("read: %v", err)
		}
		if string(got) != msg {
			t.Errorf("echo = %q, want %q", got, msg)
		}
	}
}

func TestIsWebSocket(t *testing.T) {
	cases := []struct {
		up, conn string
		want     bool
	}{
		{"websocket", "Upgrade", true},
		{"websocket", "keep-alive, Upgrade", true},
		{"WebSocket", "upgrade", true},
		{"", "keep-alive", false},
		{"h2c", "Upgrade", false},
		{"websocket", "keep-alive", false},
	}
	for _, c := range cases {
		r, _ := http.NewRequest("GET", "/ws", nil)
		if c.up != "" {
			r.Header.Set("Upgrade", c.up)
		}
		r.Header.Set("Connection", c.conn)
		if got := isWebSocket(r); got != c.want {
			t.Errorf("isWebSocket(up=%q conn=%q)=%v want %v", c.up, c.conn, got, c.want)
		}
	}
}

func TestClassifyClose(t *testing.T) {
	cases := []struct {
		in   error
		want string
	}{
		{nil, "graceful"},
		{errTest("context canceled"), "downstream_closed"},
		{errTest("read tcp 127.0.0.1:60664->127.0.0.1:3773: read: connection reset by peer"), "upstream_closed"},
		{errTest("write: broken pipe"), "upstream_closed"},
		{errTest("unexpected EOF"), "upstream_closed"},
		{errTest("dial tcp 127.0.0.1:3773: connect: connection refused"), "upstream_closed"},
		{errTest("some novel error"), "some novel error"},
	}
	for _, c := range cases {
		if got := classifyClose(c.in); got != c.want {
			t.Errorf("classifyClose(%v)=%q want %q", c.in, got, c.want)
		}
	}
}

type errTest string

func (e errTest) Error() string { return string(e) }

func TestClientIP(t *testing.T) {
	r, _ := http.NewRequest("GET", "/ws", nil)
	r.RemoteAddr = "10.0.0.5:1234"
	if got := clientIP(r); got != "10.0.0.5:1234" {
		t.Errorf("clientIP no-xff = %q", got)
	}
	r.Header.Set("X-Forwarded-For", "1.2.3.4, 10.10.1.1")
	if got := clientIP(r); got != "1.2.3.4, 10.10.1.1" {
		t.Errorf("clientIP xff = %q", got)
	}
}

// --- PWA install layer (manifest + head-tag injection) ---

func TestManifestEndpoint(t *testing.T) {
	mux := http.NewServeMux()
	registerPWA(mux)
	ts := httptest.NewServer(mux)
	defer ts.Close()

	resp, err := http.Get(ts.URL + "/manifest.webmanifest")
	if err != nil {
		t.Fatalf("GET /manifest.webmanifest: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "application/manifest+json" {
		t.Errorf("content-type = %q, want application/manifest+json", ct)
	}
	var m struct {
		Display  string `json:"display"`
		StartURL string `json:"start_url"`
		Icons    []struct {
			Src string `json:"src"`
		} `json:"icons"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&m); err != nil {
		t.Fatalf("manifest not valid JSON: %v", err)
	}
	if m.Display != "standalone" {
		t.Errorf("display = %q, want standalone (the point of installing)", m.Display)
	}
	if m.StartURL != "/" {
		t.Errorf("start_url = %q, want /", m.StartURL)
	}
	if len(m.Icons) == 0 || m.Icons[0].Src == "" {
		t.Errorf("manifest needs at least one icon, got %+v", m.Icons)
	}
}

// appInstance serves /api/auth/session (always valid) plus a catch-all with the
// given content-type/encoding/body — the upstream half of the injection tests.
func appInstance(ct, enc string, body []byte) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/auth/session" {
			_, _ = w.Write([]byte(`{"authenticated":true}`))
			return
		}
		if enc != "" {
			w.Header().Set("Content-Encoding", enc)
		}
		w.Header().Set("Content-Type", ct)
		_, _ = w.Write(body)
	}))
}

// proxyThrough sends a valid-cookie document navigation through handler against
// ts and returns the recorded response.
func proxyThrough(t *testing.T, ts *httptest.Server, acceptEncoding string) *httptest.ResponseRecorder {
	t.Helper()
	setTable(portOf(t, ts))
	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "document")
	if acceptEncoding != "" {
		r.Header.Set("Accept-Encoding", acceptEncoding)
	}
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "good"})
	w := httptest.NewRecorder()
	handler(w, r)
	return w
}

func TestHandlerInjectsPWATagsIntoHTML(t *testing.T) {
	page := `<!doctype html><html><head><title>t3</title></head><body>app</body></html>`
	ts := appInstance("text/html; charset=utf-8", "", []byte(page))
	defer ts.Close()

	w := proxyThrough(t, ts, "")
	body := w.Body.String()

	if w.Code != http.StatusOK {
		t.Fatalf("status = %d body=%q", w.Code, body)
	}
	for _, want := range []string{`rel="manifest"`, "apple-mobile-web-app-capable"} {
		if !strings.Contains(body, want) {
			t.Errorf("proxied HTML missing %q:\n%s", want, body)
		}
	}
	// Status bar must be "default" (opaque, app laid out BELOW it). With
	// "black-translucent" the standalone app draws from the physical top of the
	// screen, and t3's floating workspace controls (--workspace-controls-top:0px,
	// sidebar toggle included) land under the iPhone status bar — invisible and
	// untappable (found on-device 2026-07-10). Upstream only safe-area-pads
	// left/right/bottom, so the top overlay is not survivable.
	if !strings.Contains(body, `name="apple-mobile-web-app-status-bar-style" content="default"`) {
		t.Errorf("status-bar-style must be default, got:\n%s", body)
	}
	// Manifest fetches run in anonymous CORS mode by spec — no cookies — so
	// behind the Authentik forward-auth edge a bare link 302s to SSO and the
	// browser kills the cross-origin redirect with a CORS error (seen in every
	// console, 2026-07-10). use-credentials makes the browser attach the
	// same-origin session cookie, letting the fetch pass the edge like any
	// other authenticated asset.
	if !strings.Contains(body, `rel="manifest" href="/manifest.webmanifest" crossorigin="use-credentials"`) {
		t.Errorf("manifest link must carry crossorigin=\"use-credentials\", got:\n%s", body)
	}
	if strings.Contains(body, "black-translucent") {
		t.Errorf("black-translucent hides t3's top controls under the status bar:\n%s", body)
	}
	head := strings.Index(body, "</head>")
	link := strings.Index(body, `rel="manifest"`)
	if head < 0 || link < 0 || link > head {
		t.Errorf("manifest link must sit inside <head> (link@%d, </head>@%d)", link, head)
	}
	if cl := w.Header().Get("Content-Length"); cl != strconv.Itoa(len(body)) {
		t.Errorf("Content-Length = %s, want %d (stale length corrupts the response)", cl, len(body))
	}
}

func TestHandlerLeavesNonHTMLUntouched(t *testing.T) {
	payload := `{"threads":["</head>"]}` // marker inside JSON must not attract injection
	ts := appInstance("application/json", "", []byte(payload))
	defer ts.Close()

	w := proxyThrough(t, ts, "")
	if got := w.Body.String(); got != payload {
		t.Errorf("JSON body modified: %q -> %q", payload, got)
	}
}

func TestHandlerLeavesEncodedHTMLUntouched(t *testing.T) {
	page := `<!doctype html><html><head></head><body>app</body></html>`
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write([]byte(page))
	_ = zw.Close()
	gz := buf.Bytes()

	ts := appInstance("text/html", "gzip", gz)
	defer ts.Close()

	// Client advertises gzip (as real browsers do), so the transport passes the
	// compressed body + Content-Encoding through to the proxy untouched — the
	// hook must not garble a body it cannot parse.
	w := proxyThrough(t, ts, "gzip")
	if !bytes.Equal(w.Body.Bytes(), gz) {
		t.Errorf("compressed body must pass through byte-identical (len %d -> %d)", len(gz), w.Body.Len())
	}
}

func TestHandlerLeavesHeadlessHTMLUntouched(t *testing.T) {
	page := "no head element here"
	ts := appInstance("text/html", "", []byte(page))
	defer ts.Close()

	w := proxyThrough(t, ts, "")
	if got := w.Body.String(); got != page {
		t.Errorf("headless HTML modified: %q -> %q", page, got)
	}
}

// hashedCookie is the session cookie name t3 0.1.0 issues in web mode on a
// remote-reachable host: t3_session_ + the first 12 hex chars of
// sha256(environment-id). Before 0.1.0 it was plain t3_session.
const hashedCookie = "t3_session_f8ce9cd41c1b"

func TestSessionCookie(t *testing.T) {
	for _, tc := range []struct {
		name  string
		names []string
		want  string // "" = no session cookie
	}{
		{"legacy name (0.0.x)", []string{"t3_session"}, "t3_session"},
		{"hashed name (0.1.0)", []string{hashedCookie}, hashedCookie},
		{"both present: hashed wins", []string{"t3_session", hashedCookie}, hashedCookie},
		{"both present, hashed first", []string{hashedCookie, "t3_session"}, hashedCookie},
		{"none", nil, ""},
		{"unrelated cookie", []string{"authentik_session"}, ""},
		{"loopback-style port_hash name", []string{"t3_session_3773_f8ce9cd41c1b"}, ""},
		{"too-short suffix", []string{"t3_session_f8ce"}, ""},
		{"non-hex suffix", []string{"t3_session_zzzzzzzzzzzz"}, ""},
		{"prefix only", []string{"t3_sessionx"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := httptest.NewRequest("GET", "/", nil)
			for _, n := range tc.names {
				r.AddCookie(&http.Cookie{Name: n, Value: "v-" + n})
			}
			c, ok := sessionCookie(r)
			if tc.want == "" {
				if ok {
					t.Fatalf("want no session cookie, got %q", c.Name)
				}
				return
			}
			if !ok || c.Name != tc.want || c.Value != "v-"+tc.want {
				t.Fatalf("want %q, got ok=%v %+v", tc.want, ok, c)
			}
		})
	}
}

// hashedInstance models a 0.1.0 serve: it issues and accepts only the hashed
// cookie, and records which cookie names the session check received.
func hashedInstance(sessionCookies *[]string) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/auth/session":
			_, err := r.Cookie(hashedCookie)
			if sessionCookies != nil {
				for _, c := range r.Cookies() {
					*sessionCookies = append(*sessionCookies, c.Name)
				}
			}
			_, _ = w.Write([]byte(`{"authenticated":` + strconv.FormatBool(err == nil) + `}`))
		case "/api/auth/browser-session":
			http.SetCookie(w, &http.Cookie{Name: hashedCookie, Value: "fresh", Path: "/"})
			_, _ = w.Write([]byte(`{"authenticated":true}`))
		default:
			_, _ = w.Write([]byte("APP"))
		}
	}))
}

// A browser holding the 0.1.0 cookie must be proxied, not sent round the
// pairing loop again (the dispatch used to look only for t3_session, so it
// would re-pair on every request).
func TestHandlerProxiesOnHashedCookie(t *testing.T) {
	var got []string
	ts := hashedInstance(&got)
	defer ts.Close()
	setTable(portOf(t, ts))
	orig := mintToken
	mintToken = func(string) ([]byte, error) { t.Fatal("must not mint for a valid hashed cookie"); return nil, nil }
	defer func() { mintToken = orig }()

	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "document")
	r.AddCookie(&http.Cookie{Name: hashedCookie, Value: "good"})
	w := httptest.NewRecorder()
	handler(w, r)

	if w.Code != http.StatusOK || w.Body.String() != "APP" {
		t.Fatalf("hashed cookie should proxy (200 APP), got %d %q", w.Code, w.Body.String())
	}
	if len(got) != 1 || got[0] != hashedCookie {
		t.Fatalf("session check should carry the hashed cookie, got %v", got)
	}
}

// After an upgrade the browser still holds the old t3_session next to nothing
// else; 0.1.0 does not recognise it, so a document nav re-pairs and relays the
// new hashed cookie.
func TestHandlerRepairsLegacyCookieAgainstHashedInstance(t *testing.T) {
	ts := hashedInstance(nil)
	defer ts.Close()
	setTable(portOf(t, ts))
	orig := mintToken
	mintToken = func(string) ([]byte, error) { return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", "document")
	r.AddCookie(&http.Cookie{Name: "t3_session", Value: "old"})
	w := httptest.NewRecorder()
	handler(w, r)

	if w.Code != http.StatusFound {
		t.Fatalf("legacy cookie on a 0.1.0 instance should re-pair (302), got %d", w.Code)
	}
	if cs := w.Result().Cookies(); len(cs) == 0 || cs[0].Name != hashedCookie || cs[0].Value != "fresh" {
		t.Fatalf("want fresh %s relayed, got %+v", hashedCookie, cs)
	}
}

// On 0.1.0 every `t3 auth pairing create` starts its own copy of the first-start
// state import while the instance is still importing. On 2026-10-20 repeated
// pairing attempts against a starting instance spawned ~70 of them and filled
// the devvm disk. The dispatch must not mint until the instance answers.
func TestAutoPairWaitsForInstance(t *testing.T) {
	ts := httptest.NewServer(http.NotFoundHandler())
	p := portOf(t, ts)
	ts.Close() // nothing listening: the instance is still starting
	setTable(p)
	minted := 0
	orig := mintToken
	mintToken = func(string) ([]byte, error) { minted++; return []byte(`{"credential":"tok"}`), nil }
	defer func() { mintToken = orig }()

	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	w := httptest.NewRecorder()
	handler(w, r)

	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("want 503 while the instance is down, got %d", w.Code)
	}
	if w.Header().Get("Retry-After") == "" {
		t.Fatal("want a Retry-After header")
	}
	if minted != 0 {
		t.Fatalf("must not mint against a down instance, minted %d", minted)
	}
}

// Only one mint per user at a time: a second request while one is in flight
// gets 503 instead of starting another t3 CLI.
func TestAutoPairOneMintPerUser(t *testing.T) {
	ts := pairInstance("/api/auth/browser-session", nil)
	defer ts.Close()
	setTable(portOf(t, ts))
	release := make(chan struct{})
	started := make(chan struct{}, 2)
	var mu2 sync.Mutex
	minted := 0
	orig := mintToken
	mintToken = func(string) ([]byte, error) {
		mu2.Lock()
		minted++
		mu2.Unlock()
		started <- struct{}{}
		<-release
		return []byte(`{"credential":"tok"}`), nil
	}
	defer func() { mintToken = orig }()

	first := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		r := httptest.NewRequest("GET", "/", nil)
		asOwner(r)
		handler(first, r)
		close(done)
	}()
	<-started

	// A second frame opened while the first pairs waits for that pairing,
	// then goes back to its own page, where the new cookie lets it in. It
	// used to get a 503 page, which a lobby pane shows until something
	// reloads it (terminal-lobby spec 002-t3-mode, mode.sign-in-in-pane).
	r := httptest.NewRequest("GET", "/env-1/thread-b?x=1", nil)
	asOwner(r)
	second := httptest.NewRecorder()
	secondDone := make(chan struct{})
	go func() {
		handler(second, r)
		close(secondDone)
	}()
	select {
	case <-secondDone:
		t.Fatalf("second concurrent pair answered %d before the first pairing ended", second.Code)
	case <-time.After(300 * time.Millisecond):
	}

	close(release)
	<-done
	<-secondDone
	if first.Code != http.StatusFound {
		t.Fatalf("first pair should complete with 302, got %d", first.Code)
	}
	if second.Code != http.StatusFound || second.Header().Get("Location") != "/env-1/thread-b?x=1" {
		t.Fatalf("second pair: want 302 to its own page, got %d %q", second.Code, second.Header().Get("Location"))
	}
	mu2.Lock()
	defer mu2.Unlock()
	if minted != 1 {
		t.Fatalf("want exactly one mint, got %d", minted)
	}
}

func TestAutoPairBusyTooLongIs503(t *testing.T) {
	ts := pairInstance("/api/auth/browser-session", nil)
	defer ts.Close()
	setTable(portOf(t, ts))
	origWait := pairWait
	pairWait = 50 * time.Millisecond
	defer func() { pairWait = origWait }()
	minting.Store("wizard", struct{}{})
	defer minting.Delete("wizard")
	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	w := httptest.NewRecorder()
	handler(w, r)
	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("a pairing that outlasts the wait should still answer 503, got %d", w.Code)
	}
}

// --- T3 pane: main sidebar folded (terminal-lobby specs/002-t3-mode, mode.t3-sidebar-folded) ---

// proxyAs sends a valid-cookie navigation with the given Sec-Fetch-Dest.
func proxyAs(t *testing.T, ts *httptest.Server, dest string) *httptest.ResponseRecorder {
	t.Helper()
	setTable(portOf(t, ts))
	r := httptest.NewRequest("GET", "/", nil)
	asOwner(r)
	r.Header.Set("Sec-Fetch-Dest", dest)
	r.AddCookie(&http.Cookie{Name: cookieName, Value: "good"})
	w := httptest.NewRecorder()
	handler(w, r)
	return w
}

func TestModeT3SidebarFolded_FramedPageGetsFoldScript(t *testing.T) {
	page := `<!doctype html><html><head><title>t3</title></head><body>app</body></html>`
	ts := appInstance("text/html; charset=utf-8", "", []byte(page))
	defer ts.Close()

	w := proxyAs(t, ts, "iframe")
	body := w.Body.String()
	script := strings.Index(body, `data-t3-pane-fold`)
	head := strings.Index(body, "</head>")
	if script < 0 || head < 0 || script > head {
		t.Fatalf("framed page needs the fold script inside <head> (script@%d, </head>@%d):\n%s", script, head, body)
	}
	if !strings.Contains(body, `rel="manifest"`) {
		t.Errorf("the PWA tags must still be injected beside the fold script:\n%s", body)
	}
	// The script must act only inside a frame: a cached copy of this page
	// served top-level must leave T3 at its own address as it is.
	if !strings.Contains(body, "window.top===window") {
		t.Errorf("fold script must do nothing outside a frame:\n%s", body)
	}
	if cl := w.Header().Get("Content-Length"); cl != strconv.Itoa(len(body)) {
		t.Errorf("Content-Length = %s, want %d", cl, len(body))
	}
	if !strings.Contains(w.Header().Get("Vary"), "Sec-Fetch-Dest") {
		t.Errorf("Vary = %q, want Sec-Fetch-Dest so a cache keeps the two pages apart", w.Header().Get("Vary"))
	}
}

func TestModeT3SidebarFolded_TopLevelPageUnchanged(t *testing.T) {
	page := `<!doctype html><html><head><title>t3</title></head><body>app</body></html>`
	ts := appInstance("text/html; charset=utf-8", "", []byte(page))
	defer ts.Close()

	w := proxyAs(t, ts, "document")
	body := w.Body.String()
	if strings.Contains(body, `data-t3-pane-fold`) {
		t.Errorf("T3 at its own address must keep its own sidebar default:\n%s", body)
	}
	if !strings.Contains(w.Header().Get("Vary"), "Sec-Fetch-Dest") {
		t.Errorf("Vary = %q, want Sec-Fetch-Dest on the top-level page too", w.Header().Get("Vary"))
	}
}

func TestModeT3SidebarFolded_NonHTMLFramedUntouched(t *testing.T) {
	payload := `{"x":"</head>"}`
	ts := appInstance("application/json", "", []byte(payload))
	defer ts.Close()

	w := proxyAs(t, ts, "iframe")
	if got := w.Body.String(); got != payload {
		t.Errorf("JSON body modified: %q -> %q", payload, got)
	}
}
