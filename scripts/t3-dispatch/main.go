// t3-dispatch: per-user dispatch + auto-pair for t3code.
// Sits behind Traefik+Authentik (which injects X-authentik-username) and routes
// each user's own T3 host (t3.viktorbarzin.me for wizard, t3-<user> for the
// rest) to that user's `t3 serve` instance, and only for that user. On a user's
// first visit (no t3 session cookie) it mints a pairing token for that user's
// instance and exchanges it for the session cookie, which it injects into the
// browser — so an Authentik login lands straight in the user's workspace.
//
// Traefik reaches this box over the LAN, so the identity header alone proves
// nothing to a caller who reaches the port directly. Every proxied request must
// also carry the lobby proxy secret (X-TL-Proxy-Secret), which Traefik's
// terminal-tl-proxy-secret middleware stamps and which the lobby's own services
// check the same way.
package main

import (
	"bytes"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

type entry struct {
	OsUser string `json:"os_user"`
	Port   int    `json:"port"`
	// Host is the first DNS label of the user's T3 host (roster.yaml t3_host).
	// An entry without one has no web host and is never served.
	Host string `json:"host,omitempty"`
	// Guests are other Authentik users (local parts) admitted to this host
	// besides its owner (roster.yaml t3_guests).
	Guests []string `json:"guests,omitempty"`
}

// admits reports whether Authentik user ak may use the host of owner's entry e.
func admits(owner string, e entry, ak string) bool {
	if ak == "" {
		return false
	}
	if ak == owner {
		return true
	}
	for _, g := range e.Guests {
		if ak == g {
			return true
		}
	}
	return false
}

const (
	cookieName   = "t3_session" // web-mode name before 0.1.0 (apps/server/src/auth/utils.ts)
	listenAddr   = ":3780"
	dispatchFile = "/etc/t3-serve/dispatch.json"
	// secretHeader is the header terminal-lobby's authuser checks too
	// (authuser.SecretHeader).
	secretHeader = "X-TL-Proxy-Secret"
)

// proxySecret is TL_PROXY_SECRET from the unit's EnvironmentFile. main refuses
// to start without it, and checkSecret refuses every request while it is empty.
var proxySecret string

// checkSecret reports whether r carries the lobby proxy secret. Unlike
// authuser, an unset secret refuses everything rather than disabling the check.
func checkSecret(r *http.Request) bool {
	if proxySecret == "" {
		return false
	}
	got := r.Header.Get(secretHeader)
	return subtle.ConstantTimeCompare([]byte(got), []byte(proxySecret)) == 1
}

// hostLabel returns the lowercased first DNS label of a Host header value
// (t3-emo.viktorbarzin.me:443 -> t3-emo), or "" when there is none.
func hostLabel(h string) string {
	if hp, _, err := net.SplitHostPort(h); err == nil {
		h = hp
	}
	if strings.Contains(h, ":") {
		return "" // a bare IPv6 address names no host
	}
	label, _, _ := strings.Cut(strings.ToLower(h), ".")
	return label
}

// hashedCookieRe matches the name t3 0.1.0 issues in web mode on a
// remote-reachable host: t3_session_ + the first 12 hex chars of
// sha256(environment-id) (resolveSessionCookieName in the 0.1.0 server).
var hashedCookieRe = regexp.MustCompile(`^t3_session_[0-9a-f]{12}$`)

// sessionCookie returns the browser's t3 session cookie under either name, so
// one dispatch binary works against 0.0.x (t3_session) and 0.1.0
// (t3_session_<hash>) instances, including across the upgrade. The hashed name
// wins when both are present: a leftover t3_session from before the upgrade
// would otherwise be checked, fail, and force a needless re-pair.
func sessionCookie(r *http.Request) (*http.Cookie, bool) {
	var legacy *http.Cookie
	for _, c := range r.Cookies() {
		if hashedCookieRe.MatchString(c.Name) {
			return c, true
		}
		if c.Name == cookieName && legacy == nil {
			legacy = c
		}
	}
	return legacy, legacy != nil
}

var (
	mu    sync.RWMutex
	table map[string]entry
)

func loadTable() error {
	b, err := os.ReadFile(dispatchFile)
	if err != nil {
		return err
	}
	m := map[string]entry{}
	if err := json.Unmarshal(b, &m); err != nil {
		return err
	}
	mu.Lock()
	table = m
	mu.Unlock()
	return nil
}

// lookupHost returns the Authentik user who owns the host label, and their
// entry.
func lookupHost(label string) (string, entry, bool) {
	if label == "" {
		return "", entry{}, false
	}
	mu.RLock()
	defer mu.RUnlock()
	for ak, e := range table {
		if e.Host == label {
			return ak, e, true
		}
	}
	return "", entry{}, false
}

// mintToken mints a one-time pairing token for osUser via the scoped sudoers
// entry (the dispatch service can invoke nothing else). Indirected through a var
// so tests can stub the privileged exec.
var mintToken = func(osUser string) ([]byte, error) {
	return exec.Command("sudo", "-n", "/usr/local/bin/t3-mint", osUser).Output()
}

var sessionClient = &http.Client{Timeout: 5 * time.Second}

// sessionValid asks the user's instance whether the presented session cookie
// is still valid. Server-side sessions can be wiped/expired independently of the
// 30-day cookie (e.g. an auth-schema rollback drops every session row), leaving
// the browser with a live-looking but dead cookie. Fails OPEN: any error/non-200/
// parse failure returns true so the request still proxies — a re-pair is forced
// only on a definitive authenticated:false.
func sessionValid(e entry, c *http.Cookie) bool {
	req, err := http.NewRequest(http.MethodGet,
		fmt.Sprintf("http://127.0.0.1:%d/api/auth/session", e.Port), nil)
	if err != nil {
		return true
	}
	req.AddCookie(c)
	resp, err := sessionClient.Do(req)
	if err != nil {
		return true
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return true
	}
	var s struct {
		Authenticated bool `json:"authenticated"`
	}
	if json.NewDecoder(resp.Body).Decode(&s) != nil {
		return true
	}
	return s.Authenticated
}

// isDocumentNav reports whether r is a browser document navigation, top-level
// or inside a frame, as opposed to an XHR/fetch/asset/WebSocket sub-request.
// Only such requests are safe to answer with a re-pair 302 — redirecting a
// sub-resource would corrupt the SPA's fetch/WebSocket contract. The lobby's
// T3 mode loads T3 in an iframe (Sec-Fetch-Dest: iframe), and that navigation
// must re-pair like a top-level one (mode.sign-in-in-pane). Trust
// Sec-Fetch-Dest when present; fall back to the Accept header otherwise
// (iPadOS 15 Safari sends no Sec-Fetch-* at all, and its document and iframe
// navigations both ask for text/html).
func isDocumentNav(r *http.Request) bool {
	if r.Method != http.MethodGet {
		return false
	}
	if dest := r.Header.Get("Sec-Fetch-Dest"); dest != "" {
		switch dest {
		case "document", "iframe", "frame":
			return true
		}
		return false
	}
	return strings.Contains(r.Header.Get("Accept"), "text/html")
}

// pairRedirectTarget is where autoPair sends the browser once the session
// cookie is set: back to the URI it asked for, so a lobby deep link
// /<environmentId>/<threadId> opens that thread on the first pairing too
// (mode.deep-link). Only GET and HEAD are replayed; any other method gets "/",
// because a 302 turns it into a GET of a URL that may not exist as a page.
// The path is collapsed to start with exactly one "/": a request path of
// "//host/x" (or "/\host/x", which browsers read the same way) would otherwise
// become a protocol-relative Location, an open redirect to another host.
// ServeMux already cleans "//" in production; this guard keeps the handler
// safe on its own.
func pairRedirectTarget(r *http.Request) string {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		return "/"
	}
	target := "/" + strings.TrimLeft(r.URL.EscapedPath(), "/\\")
	if r.URL.RawQuery != "" {
		target += "?" + r.URL.RawQuery
	}
	return target
}

// pairEndpoints are the instance's session-bootstrap paths in preference order.
// t3 renamed /api/auth/bootstrap -> /api/auth/browser-session in 0.0.25; trying the
// new name first and falling back to the old lets ONE dispatch binary pair against
// either version — so the t3 pin can move forward (and survive a rolling-restart
// skew where some instances are already on the new version) without a 502 storm.
var pairEndpoints = []string{"/api/auth/browser-session", "/api/auth/bootstrap"}

// exchangeCredential POSTs the pairing credential to the user's instance, trying
// each pairEndpoint in turn. A 404 means "absent in this t3 version" -> try the
// next; any other status is that endpoint's verdict, returned as-is. It also
// returns WHICH endpoint answered, so the caller can log the browser-session ->
// bootstrap fallback rate (a non-zero rate flags that the running t3 build moved
// the pairing API — the 2026-06-09 contract-drift class). Caller owns resp.Body.
func exchangeCredential(port int, credential string) (*http.Response, string, error) {
	body, _ := json.Marshal(map[string]string{"credential": credential})
	var lastErr error
	for _, ep := range pairEndpoints {
		resp, err := http.Post(fmt.Sprintf("http://127.0.0.1:%d%s", port, ep),
			"application/json", bytes.NewReader(body))
		if err != nil {
			lastErr = err
			continue
		}
		if resp.StatusCode == http.StatusNotFound {
			resp.Body.Close() // endpoint absent in this t3 version — try the next
			continue
		}
		return resp, ep, nil
	}
	if lastErr != nil {
		return nil, "", lastErr
	}
	return nil, "", fmt.Errorf("no pairing endpoint accepted the request (all returned 404)")
}

// autoPair mints a one-time pairing token for the user's instance (as that OS
// user, via the scoped sudoers entry) and exchanges it at the instance's pairing
// endpoint, relaying the returned session Set-Cookie to the browser.
// instanceUp reports whether the user's instance answers HTTP at all. A t3 serve
// that is still starting (0.1.0's first start imports the whole state DB, which
// took over half an hour for a 2.85 GB DB on 2026-10-20) does not listen yet.
var instanceUp = func(e entry) bool {
	resp, err := readyClient.Get(fmt.Sprintf("http://127.0.0.1:%d/", e.Port))
	if err != nil {
		return false
	}
	resp.Body.Close()
	return true
}

var readyClient = &http.Client{Timeout: 3 * time.Second}

// minting holds the OS users with a mint in flight. A `t3 auth pairing create`
// against a 0.1.0 instance whose import has not finished starts its own copy
// of the import; on 2026-10-20 repeated attempts spawned ~70 of them and filled
// the devvm disk. One mint per user at a time, and none until the instance is up.
var minting sync.Map

// pairWait is how long a request that finds a pairing in flight for its user
// waits for it before answering 503. The lobby's T3 pane opens a new frame for
// each row a person selects, so a browser with no T3 session yet that selects
// two rows in a second sent two pairings; the second got a 503 page the pane
// showed until something reloaded it (terminal-lobby spec 002-t3-mode).
var pairWait = 10 * time.Second

// waitForMint reports whether the user's mint in flight ended within d.
func waitForMint(user string, d time.Duration) bool {
	deadline := time.Now().Add(d)
	for {
		if _, busy := minting.Load(user); !busy {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func autoPair(e entry, w http.ResponseWriter, r *http.Request) {
	if !instanceUp(e) {
		log.Printf("pair for %s deferred: instance on port %d not answering yet", e.OsUser, e.Port)
		w.Header().Set("Retry-After", "15")
		http.Error(w, "t3 is starting (the first start after an update can take several minutes); retry shortly", http.StatusServiceUnavailable)
		return
	}
	if _, busy := minting.LoadOrStore(e.OsUser, struct{}{}); busy {
		// Back to the page asked for once the other pairing ends: its cookie
		// lets this browser in, or the next load pairs on its own.
		if waitForMint(e.OsUser, pairWait) {
			http.Redirect(w, r, pairRedirectTarget(r), http.StatusFound)
			return
		}
		w.Header().Set("Retry-After", "5")
		http.Error(w, "pairing already in progress; retry shortly", http.StatusServiceUnavailable)
		return
	}
	defer minting.Delete(e.OsUser)
	// t3-mint (root, via scoped sudoers) validates the OS user is in
	// /etc/ttyd-user-map, then mints as that user. The dispatch service itself
	// runs unprivileged and can invoke nothing else.
	out, err := mintToken(e.OsUser)
	if err != nil {
		log.Printf("mint for %s failed: %v", e.OsUser, err)
		http.Error(w, "pairing mint failed", http.StatusInternalServerError)
		return
	}
	var pc struct {
		Credential string `json:"credential"` // CLI returns the token under "credential"
	}
	if err := json.Unmarshal(out, &pc); err != nil || pc.Credential == "" {
		http.Error(w, "unparseable pairing output", http.StatusInternalServerError)
		return
	}
	resp, ep, err := exchangeCredential(e.Port, pc.Credential)
	if err != nil {
		log.Printf("pairing exchange for %s failed: %v", e.OsUser, err)
		http.Error(w, "bootstrap request failed", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		log.Printf("pairing for %s returned %d (endpoint=%s)", e.OsUser, resp.StatusCode, ep)
		http.Error(w, "bootstrap rejected", http.StatusBadGateway)
		return
	}
	for _, c := range resp.Cookies() {
		http.SetCookie(w, c) // relays the session cookie, either name (HttpOnly; Path=/; SameSite=Lax)
	}
	// Success line is the steady-state signal: endpoint= which pairing path won,
	// fallback=true iff we fell back off the first-preference endpoint (running
	// t3 build moved the pairing API). t3-probe / Loki alert on the fallback rate.
	log.Printf("paired user=%s endpoint=%s fallback=%t", e.OsUser, ep, ep != pairEndpoints[0])
	http.Redirect(w, r, pairRedirectTarget(r), http.StatusFound)
}

func handler(w http.ResponseWriter, r *http.Request) {
	if !checkSecret(r) {
		http.Error(w, "request did not come through the proxy", http.StatusForbidden)
		return
	}
	// The user's own t3 serve never needs the secret, and must not see it.
	r.Header.Del(secretHeader)
	ak := r.Header.Get("X-authentik-username")
	// Authentik injects the full email (e.g. vbarzin@gmail.com); /etc/ttyd-user-map
	// (and thus dispatch.json) keys on the local part. Strip @domain, matching the
	// terminal stack's tmux-attach.sh (`${auth_user%%@*}`).
	if i := strings.IndexByte(ak, '@'); i >= 0 {
		ak = ak[:i]
	}
	owner, e, ok := lookupHost(hostLabel(r.Host))
	if !ok {
		http.Error(w, "no t3 instance on this host", http.StatusForbidden)
		return
	}
	// Authentik admits only the host's owner and guests already; this is the
	// second check the design asks for, so a binding mistake there does not
	// hand one user's T3 to another.
	if !admits(owner, e, ak) {
		log.Printf("refused user=%q on host=%s (owner %s)", ak, e.Host, owner)
		http.Error(w, "this T3 host belongs to another user", http.StatusForbidden)
		return
	}
	c, ok := sessionCookie(r)
	if !ok {
		autoPair(e, w, r)
		return
	}
	// A present cookie can still be server-side-invalid (sessions wiped/expired
	// while the 30-day cookie lingers). On a document navigation (top-level or
	// the lobby's iframe), verify it and re-pair if dead — otherwise the instance
	// just renders its pair page. Gated to document navs so we never 302 an
	// XHR/asset/WebSocket sub-request.
	if isDocumentNav(r) && !sessionValid(e, c) {
		autoPair(e, w, r)
		return
	}
	// Steady state: reverse-proxy (incl. WebSocket upgrade) to the user's instance.
	target, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", e.Port))
	proxy := httputil.NewSingleHostReverseProxy(target)

	// WebSocket connection logging: t3 drops manifest as the client's 20s
	// heartbeat watchdog reconnecting, so a flood of short-lived /ws connections
	// IS the symptom. Log each WS open + close (duration + which side hung up) so
	// a drop is attributable from logs alone — graceful closes otherwise leave no
	// trace (the default ReverseProxy only logs on error). cause stays "graceful"
	// unless ErrorHandler fires; ErrorHandler runs within ServeHTTP, so reading
	// cause after ServeHTTP returns needs no synchronisation.
	if isWebSocket(r) {
		start := time.Now()
		ip := clientIP(r)
		cause := "graceful"
		proxy.ErrorHandler = func(rw http.ResponseWriter, _ *http.Request, err error) {
			cause = classifyClose(err)
		}
		log.Printf("ws open user=%s ip=%s", e.OsUser, ip)
		proxy.ServeHTTP(w, r)
		log.Printf("ws close user=%s ip=%s dur_ms=%d cause=%s",
			e.OsUser, ip, time.Since(start).Milliseconds(), cause)
		return
	}
	// t3 serve compresses its page when the request accepts it (gzip or zstd
	// on v0.1.17), and tags go only into a plain page. Without the browser's
	// Accept-Encoding, Go's transport asks for gzip itself and hands
	// ModifyResponse the page decompressed. Only page loads: assets stay
	// compressed.
	if isDocumentNav(r) {
		r.Header.Del("Accept-Encoding")
	}
	// Immutable hashed assets, PWA tags and the owner's browser defaults; see
	// cache.go. The owner's, not the visitor's: a guest sees the owner's layout.
	seed := seedScripts[e.OsUser]
	proxy.ModifyResponse = func(resp *http.Response) error { return modifyResponse(resp, seed) }
	proxy.ServeHTTP(w, r)
}

// isWebSocket reports whether r is a WebSocket upgrade request.
func isWebSocket(r *http.Request) bool {
	return strings.EqualFold(r.Header.Get("Upgrade"), "websocket") &&
		strings.Contains(strings.ToLower(r.Header.Get("Connection")), "upgrade")
}

// clientIP returns the forwarded client chain (X-Forwarded-For, set by
// Traefik/CF) when present, else the immediate peer — for correlating a drop
// to a specific client/edge.
func clientIP(r *http.Request) string {
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		return xff
	}
	return r.RemoteAddr
}

// classifyClose maps a reverse-proxy copy error to which side ended the socket:
// downstream (client/CF/Traefik went away) vs upstream (the user's t3 serve
// closed/reset). Distinguishes a last-mile/client drop from a t3-serve stall.
func classifyClose(err error) string {
	if err == nil {
		return "graceful"
	}
	s := err.Error()
	switch {
	case strings.Contains(s, "context canceled"):
		return "downstream_closed" // client / CF / Traefik tore down
	case strings.Contains(s, "reset by peer"), strings.Contains(s, "broken pipe"),
		strings.Contains(s, "EOF"), strings.Contains(s, "connection refused"):
		return "upstream_closed" // t3 serve closed / unreachable
	default:
		return s
	}
}

func main() {
	proxySecret = os.Getenv("TL_PROXY_SECRET")
	if len(proxySecret) < 32 {
		log.Fatal("TL_PROXY_SECRET is unset or too short; refusing to start (see /etc/t3-dispatch.env)")
	}
	if err := loadTable(); err != nil {
		log.Fatalf("load %s: %v", dispatchFile, err)
	}
	// Browser defaults are a convenience, so a bad file leaves T3 served
	// without them rather than down. TestShippedBrowserDefaultsLoad catches
	// one before it ships.
	scripts, err := loadBrowserDefaults(browserDefaultsFS)
	if err != nil {
		log.Printf("browser defaults: %v; serving without them", err)
	}
	seedScripts = scripts
	go func() {
		for range time.Tick(60 * time.Second) {
			if err := loadTable(); err != nil {
				log.Printf("reload %s: %v", dispatchFile, err)
			}
		}
	}()
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("ok\n")) })
	registerProbe(mux)
	registerPWA(mux)
	mux.HandleFunc("/", handler)
	log.Printf("t3-dispatch listening on %s", listenAddr)
	log.Fatal(http.ListenAndServe(listenAddr, mux))
}
