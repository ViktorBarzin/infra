package error_page_plugin

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

// testTemplate holds every token once, in places a test can find them.
const testTemplate = `<title>{{title}}</title>` +
	`<h1><span class="dot {{dot}}"></span>{{headline}}</h1>` +
	`<p class="about">{{site_description}}</p>` +
	`<p class="lead">{{body}}</p>` +
	`<div data-status-list="{{status_list}}"></div>` +
	`<small data-code="{{status_code}}" data-at="{{rendered_at}}"></small>`

// testCauses has the words of spec.md words.per-cause.
const testCauses = `[
 {"key":"outage","status":503,"headline":"{{site}} can't be reached right now","body":"Try again in a few minutes. Pages you opened before may still load from a saved copy.","dot":"red","status_list":true},
 {"key":"500","status":500,"headline":"{{site}} hit an error","body":"Something went wrong inside {{site}} while loading this page. Try again in a minute.","dot":"red","status_list":true},
 {"key":"502","status":502,"headline":"{{site}} isn't answering","body":"{{site}} isn't responding right now. Try again in a few minutes.","dot":"red","status_list":true},
 {"key":"503","status":503,"headline":"{{site}} is busy or starting","body":"{{site}} can't take this request right now. Try again in a minute.","dot":"amber","status_list":true},
 {"key":"504","status":504,"headline":"{{site}} took too long to answer","body":"The page didn't load in time. Try again in a minute.","dot":"red","status_list":true},
 {"key":"403","status":403,"headline":"{{site}} isn't available from your network","body":"It opens only from home or over the VPN.","dot":"grey","status_list":false},
 {"key":"404","status":404,"headline":"No site at {{host}}","body":"Check the address.","dot":"grey","status_list":false}
]`

const testSites = `{
 "tv.example": {"name":"TV","description":"TV channels, with a Formula 1 section"},
 "frigate.example": {"name":"Frigate","description":"NVR & object detection","networkOnly":true},
 "quiet.example": {"name":"","description":"ignored without a name","networkOnly":true}
}`

func swapConfig() *Config {
	c := CreateConfig()
	c.Template = testTemplate
	c.Causes = testCauses
	c.Sites = testSites
	return c
}

func build(t *testing.T, cfg *Config, next http.Handler) http.Handler {
	t.Helper()
	h, err := New(context.Background(), next, cfg, "test")
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return h
}

// navigate is the request a browser sends when it loads a page.
func navigate(method, host string) *http.Request {
	req := httptest.NewRequest(method, "http://"+host+"/path", nil)
	req.Host = host
	req.Header.Set("Sec-Fetch-Mode", "navigate")
	req.Header.Set("Accept", "text/html,application/xhtml+xml,*/*;q=0.8")
	return req
}

// app answers like a backend: its own headers, the status, then the body in
// two writes.
func app(status int, body string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Type", "application/json")
		h.Set("Content-Encoding", "gzip")
		h.Set("Content-Length", strconv.Itoa(len(body)))
		h.Set("Content-Security-Policy", "default-src 'none'")
		h.Set("ETag", `"v1"`)
		h.Set("Last-Modified", "Mon, 01 Jan 2024 00:00:00 GMT")
		h.Set("Set-Cookie", "session=1")
		h.Set("Content-Disposition", "attachment; filename=report.pdf")
		h.Set("Content-Security-Policy-Report-Only", "default-src 'none'")
		h.Set("Access-Control-Allow-Origin", "https://other.example")
		h.Set("X-App", "kept")
		w.WriteHeader(status)
		half := len(body) / 2
		_, _ = w.Write([]byte(body[:half]))
		_, _ = w.Write([]byte(body[half:]))
	})
}

// serve runs req through a plugin built from cfg in front of next, with an
// outer writer that already carries X-Homelab-Origin, as origin-stamp's does.
func serve(t *testing.T, cfg *Config, next http.Handler, req *http.Request) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	rec.Header().Set("X-Homelab-Origin", "cluster")
	build(t, cfg, next).ServeHTTP(rec, req)
	return rec
}

func assertSwapped(t *testing.T, rec *httptest.ResponseRecorder, status int, headline string) {
	t.Helper()
	if rec.Code != status {
		t.Fatalf("status = %d, want %d", rec.Code, status)
	}
	if !strings.Contains(rec.Body.String(), "<h1>") || !strings.Contains(rec.Body.String(), headline) {
		t.Fatalf("body is not the error page with %q: %q", headline, rec.Body.String())
	}
}

// assertUnchanged checks the answer is exactly what app(status, body) sent.
func assertUnchanged(t *testing.T, rec *httptest.ResponseRecorder, status int, body string) {
	t.Helper()
	if rec.Code != status || rec.Body.String() != body {
		t.Fatalf("got %d %q, want the app's %d %q", rec.Code, rec.Body.String(), status, body)
	}
	h := rec.Header()
	for k, v := range map[string]string{
		"Content-Type": "application/json", "Content-Encoding": "gzip", "ETag": `"v1"`,
		"Set-Cookie": "session=1", "Access-Control-Allow-Origin": "https://other.example",
		"Content-Security-Policy": "default-src 'none'", "Content-Length": strconv.Itoa(len(body)),
	} {
		if got := h.Get(k); got != v {
			t.Fatalf("header %s = %q, want the app's %q", k, got, v)
		}
	}
}

const appBody = `{"error":"upstream went away"}`

func TestPageLoadDetection(t *testing.T) {
	withHeaders := func(method string, hdr map[string]string) *http.Request {
		req := httptest.NewRequest(method, "http://tv.example/", nil)
		for k, v := range hdr {
			req.Header.Set(k, v)
		}
		return req
	}
	cases := []struct {
		name string
		req  *http.Request
		swap bool
	}{
		{"swap.page-loads-only: GET with Sec-Fetch-Mode navigate is a page load",
			withHeaders("GET", map[string]string{"Sec-Fetch-Mode": "navigate", "Accept": "*/*"}), true},
		{"swap.page-loads-only: Sec-Fetch-Mode is matched case-insensitively",
			withHeaders("GET", map[string]string{"Sec-Fetch-Mode": " Navigate "}), true},
		{"swap.page-loads-only: HEAD with Sec-Fetch-Mode navigate is a page load",
			withHeaders("HEAD", map[string]string{"Sec-Fetch-Mode": "navigate"}), true},
		{"swap.page-loads-only: no Sec-Fetch-Mode and Accept naming text/html is a page load",
			withHeaders("GET", map[string]string{"Accept": "Text/HTML;q=0.9"}), true},
		{"swap.page-loads-only: fetch() with Sec-Fetch-Mode cors is not a page load",
			withHeaders("GET", map[string]string{"Sec-Fetch-Mode": "cors", "Accept": "text/html"}), false},
		{"swap.page-loads-only: Sec-Fetch-Mode no-cors is not a page load",
			withHeaders("GET", map[string]string{"Sec-Fetch-Mode": "no-cors", "Accept": "text/html"}), false},
		{"swap.page-loads-only: no Sec-Fetch-Mode and a JSON Accept is not a page load",
			withHeaders("GET", map[string]string{"Accept": "application/json"}), false},
		{"swap.page-loads-only: no Sec-Fetch-Mode and no Accept is not a page load",
			withHeaders("GET", nil), false},
		{"swap.page-loads-only: a POST navigation is not a page load",
			withHeaders("POST", map[string]string{"Sec-Fetch-Mode": "navigate", "Accept": "text/html"}), false},
		{"swap.page-loads-only: a WebSocket upgrade is not a page load",
			withHeaders("GET", map[string]string{"Sec-Fetch-Mode": "navigate", "Upgrade": "websocket", "Connection": "Upgrade"}), false},
		{"swap.page-loads-only: Connection upgrade alone is not a page load",
			withHeaders("GET", map[string]string{"Accept": "text/html", "Connection": "keep-alive, Upgrade"}), false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var wrapped bool
			orig := httptest.NewRecorder()
			next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				wrapped = w != http.ResponseWriter(orig)
				app(502, appBody).ServeHTTP(w, r)
			})
			build(t, swapConfig(), next).ServeHTTP(orig, tc.req)
			if wrapped != tc.swap {
				t.Fatalf("writer wrapped = %v, want %v", wrapped, tc.swap)
			}
			if tc.swap && tc.req.Method == http.MethodHead {
				if orig.Code != 502 || orig.Body.Len() != 0 || orig.Header().Get("Content-Type") != "text/html; charset=utf-8" {
					t.Fatalf("HEAD: %d %q %v", orig.Code, orig.Body.String(), orig.Header())
				}
				return
			}
			if tc.swap {
				assertSwapped(t, orig, 502, "TV isn&#39;t answering")
				return
			}
			assertUnchanged(t, orig, 502, appBody)
		})
	}
}

func TestStatuses(t *testing.T) {
	for _, tc := range []struct {
		status   int
		headline string
	}{
		{500, "TV hit an error"},
		{502, "TV isn&#39;t answering"},
		{503, "TV is busy or starting"},
		{504, "TV took too long to answer"},
	} {
		t.Run("swap.statuses: "+strconv.Itoa(tc.status)+" on a page load gets the error page", func(t *testing.T) {
			rec := serve(t, swapConfig(), app(tc.status, appBody), navigate("GET", "tv.example"))
			assertSwapped(t, rec, tc.status, tc.headline)
		})
	}

	t.Run("swap.statuses: 403 on a networkOnly host gets the network-block page", func(t *testing.T) {
		rec := serve(t, swapConfig(), app(403, "Forbidden"), navigate("GET", "frigate.example"))
		assertSwapped(t, rec, 403, "Frigate isn&#39;t available from your network")
	})

	for _, host := range []string{"tv.example", "unlisted.example"} {
		t.Run("swap.statuses: an app's own 403 on "+host+" is unchanged", func(t *testing.T) {
			rec := serve(t, swapConfig(), app(403, "Forbidden"), navigate("GET", host))
			assertUnchanged(t, rec, 403, "Forbidden")
		})
	}

	for _, status := range []int{200, 201, 301, 304, 400, 401, 404, 429, 499, 501, 505, 511} {
		t.Run("swap.statuses: "+strconv.Itoa(status)+" is unchanged", func(t *testing.T) {
			body := appBody
			if status == 304 {
				body = "" // a 304 carries no body
			}
			rec := serve(t, swapConfig(), app(status, body), navigate("GET", "frigate.example"))
			assertUnchanged(t, rec, status, body)
		})
	}

	t.Run("swap.statuses: a body written with no WriteHeader is an implicit 200 and unchanged", func(t *testing.T) {
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte("<html>a"))
			_, _ = w.Write([]byte("b</html>"))
		})
		rec := serve(t, swapConfig(), next, navigate("GET", "tv.example"))
		if rec.Code != 200 || rec.Body.String() != "<html>ab</html>" {
			t.Fatalf("got %d %q", rec.Code, rec.Body.String())
		}
	})

	t.Run("swap.statuses: 103 Early Hints passes through and the final 502 is swapped", func(t *testing.T) {
		var codes []int
		rw := &codeRecorder{ResponseRecorder: httptest.NewRecorder(), codes: &codes}
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Link", "</a.css>; rel=preload")
			w.WriteHeader(http.StatusEarlyHints)
			w.WriteHeader(502)
			_, _ = w.Write([]byte("bad gateway"))
		})
		build(t, swapConfig(), next).ServeHTTP(rw, navigate("GET", "tv.example"))
		if len(codes) != 2 || codes[0] != 103 || codes[1] != 502 {
			t.Fatalf("status lines = %v, want [103 502]", codes)
		}
		if strings.Contains(rw.Body.String(), "bad gateway") || !strings.Contains(rw.Body.String(), "TV isn&#39;t answering") {
			t.Fatalf("body = %q", rw.Body.String())
		}
	})
}

// codeRecorder records every status line sent, including 1xx ones that
// httptest.ResponseRecorder folds away.
type codeRecorder struct {
	*httptest.ResponseRecorder
	codes *[]int
}

func (c *codeRecorder) WriteHeader(code int) {
	*c.codes = append(*c.codes, code)
	if code >= 200 {
		c.ResponseRecorder.WriteHeader(code)
	}
}

func TestSwappedAnswer(t *testing.T) {
	t.Run("swap.keeps-status: status kept, page headers set, the app's listed headers dropped", func(t *testing.T) {
		rec := serve(t, swapConfig(), app(503, appBody), navigate("GET", "tv.example"))
		if rec.Code != 503 {
			t.Fatalf("status = %d", rec.Code)
		}
		h := rec.Header()
		if got := h.Get("Content-Type"); got != "text/html; charset=utf-8" {
			t.Errorf("Content-Type = %q", got)
		}
		if got := h.Get("Cache-Control"); got != "no-store" {
			t.Errorf("Cache-Control = %q", got)
		}
		for _, k := range []string{"Content-Encoding", "Content-Security-Policy", "Content-Security-Policy-Report-Only", "Content-Disposition", "ETag", "Last-Modified", "Set-Cookie"} {
			if v, ok := h[k]; ok {
				t.Errorf("%s from the app reached the client: %q", k, v)
			}
		}
		if got := h.Get("Content-Length"); got != strconv.Itoa(rec.Body.Len()) {
			t.Errorf("Content-Length = %q, body is %d bytes", got, rec.Body.Len())
		}
		if got := h.Get("X-Homelab-Origin"); got != "cluster" {
			t.Errorf("X-Homelab-Origin = %q, the outer middleware's header must stay", got)
		}
		if got := h.Get("X-App"); got != "kept" {
			t.Errorf("X-App = %q, headers outside the list must stay", got)
		}
		if strings.Contains(rec.Body.String(), "upstream went away") {
			t.Errorf("the app's body leaked into the page: %q", rec.Body.String())
		}
	})

	t.Run("swap.keeps-status: HEAD gets the status and headers and no body", func(t *testing.T) {
		rec := serve(t, swapConfig(), app(502, appBody), navigate("HEAD", "tv.example"))
		if rec.Code != 502 || rec.Body.Len() != 0 {
			t.Fatalf("got %d with %d body bytes", rec.Code, rec.Body.Len())
		}
		if rec.Header().Get("Content-Type") != "text/html; charset=utf-8" || rec.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("headers = %v", rec.Header())
		}
		get := serve(t, swapConfig(), app(502, appBody), navigate("GET", "tv.example"))
		if rec.Header().Get("Content-Length") != get.Header().Get("Content-Length") {
			t.Fatalf("HEAD Content-Length %q differs from GET %q",
				rec.Header().Get("Content-Length"), get.Header().Get("Content-Length"))
		}
	})

	t.Run("swap.keeps-status: a second WriteHeader from the app is ignored", func(t *testing.T) {
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(502)
			w.WriteHeader(200)
			_, _ = w.Write([]byte("x"))
		})
		rec := serve(t, swapConfig(), next, navigate("GET", "tv.example"))
		assertSwapped(t, rec, 502, "TV isn&#39;t answering")
	})
}

func TestRender(t *testing.T) {
	page := func(t *testing.T, cfg *Config, status int, host string) string {
		t.Helper()
		return serve(t, cfg, app(status, appBody), navigate("GET", host)).Body.String()
	}

	t.Run("site.named: the page shows the site's name and description", func(t *testing.T) {
		got := page(t, swapConfig(), 500, "tv.example")
		for _, want := range []string{
			"<title>TV hit an error</title>",
			"TV hit an error</h1>",
			`<p class="about">TV channels, with a Formula 1 section</p>`,
			`<p class="lead">Something went wrong inside TV while loading this page. Try again in a minute.</p>`,
		} {
			if !strings.Contains(got, want) {
				t.Errorf("page lacks %q:\n%s", want, got)
			}
		}
	})

	t.Run("site.named: host lookup ignores case, a port and a trailing dot", func(t *testing.T) {
		for _, host := range []string{"TV.Example:443", "tv.example.", "tv.example:8443"} {
			if got := page(t, swapConfig(), 500, host); !strings.Contains(got, "TV hit an error") {
				t.Errorf("%s: %s", host, got)
			}
		}
	})

	t.Run("site.fallback: a host missing from the site list gets viktorbarzin.me and no description", func(t *testing.T) {
		got := page(t, swapConfig(), 502, "unlisted.example")
		if !strings.Contains(got, "viktorbarzin.me isn&#39;t answering</h1>") || !strings.Contains(got, `<p class="about"></p>`) {
			t.Fatalf("page = %s", got)
		}
	})

	t.Run("site.fallback: an entry with an empty name gets viktorbarzin.me and no description", func(t *testing.T) {
		got := page(t, swapConfig(), 403, "quiet.example")
		if !strings.Contains(got, "viktorbarzin.me isn&#39;t available") || !strings.Contains(got, `<p class="about"></p>`) {
			t.Fatalf("page = %s", got)
		}
	})

	t.Run("site.named: name and description are HTML-escaped once", func(t *testing.T) {
		cfg := swapConfig()
		cfg.Sites = `{"x.example":{"name":"A<b>&\"'","description":"<script>alert(1)</script> & co"}}`
		got := page(t, cfg, 500, "x.example")
		if !strings.Contains(got, "A&lt;b&gt;&amp;&quot;&#39; hit an error</h1>") {
			t.Errorf("name not escaped: %s", got)
		}
		if !strings.Contains(got, `<p class="about">&lt;script&gt;alert(1)&lt;/script&gt; &amp; co</p>`) {
			t.Errorf("description not escaped: %s", got)
		}
	})

	t.Run("site.named: token text inside a site value is not expanded again", func(t *testing.T) {
		cfg := swapConfig()
		cfg.Sites = `{"x.example":{"name":"{{host}}","description":"{{body}} {{dot}}"}}`
		got := page(t, cfg, 500, "x.example")
		if !strings.Contains(got, "{{host}} hit an error</h1>") || !strings.Contains(got, `<p class="about">{{body}} {{dot}}</p>`) {
			t.Fatalf("page = %s", got)
		}
	})

	t.Run("status.list-on-5xx: 500-504 pages set status_list to 1", func(t *testing.T) {
		for _, s := range []int{500, 502, 503, 504} {
			if got := page(t, swapConfig(), s, "tv.example"); !strings.Contains(got, `data-status-list="1"`) {
				t.Errorf("%d: %s", s, got)
			}
		}
	})

	t.Run("status.list-on-5xx: the 403 page sets status_list empty", func(t *testing.T) {
		if got := page(t, swapConfig(), 403, "frigate.example"); !strings.Contains(got, `data-status-list=""`) {
			t.Fatalf("page = %s", got)
		}
	})

	t.Run("words.per-cause: the dot follows the cause", func(t *testing.T) {
		for status, dot := range map[int]string{500: "red", 502: "red", 503: "amber", 504: "red"} {
			if got := page(t, swapConfig(), status, "tv.example"); !strings.Contains(got, `class="dot `+dot+`"`) {
				t.Errorf("%d: want dot %s in %s", status, dot, got)
			}
		}
		if got := page(t, swapConfig(), 403, "frigate.example"); !strings.Contains(got, `class="dot grey"`) {
			t.Errorf("403: %s", got)
		}
	})

	t.Run("look.code-and-time: the page carries its status code and the UTC time it was made", func(t *testing.T) {
		before := time.Now().UTC().Truncate(time.Second)
		got := page(t, swapConfig(), 504, "tv.example")
		after := time.Now().UTC()
		if !strings.Contains(got, `data-code="504"`) {
			t.Fatalf("no status code: %s", got)
		}
		i := strings.Index(got, `data-at="`)
		if i < 0 {
			t.Fatalf("no time: %s", got)
		}
		stamp := got[i+len(`data-at="`):]
		stamp = stamp[:strings.IndexByte(stamp, '"')]
		at, err := time.Parse(time.RFC3339, stamp)
		if err != nil || !strings.HasSuffix(stamp, "Z") || at.Before(before) || at.After(after) {
			t.Fatalf("rendered_at %q is not an ISO 8601 UTC time between %v and %v (%v)", stamp, before, after, err)
		}
	})

	t.Run("look.one-template: every token in the template is replaced", func(t *testing.T) {
		if got := page(t, swapConfig(), 503, "tv.example"); strings.Contains(got, "{{") {
			t.Fatalf("a token is left: %s", got)
		}
	})
}

func TestUnknownHost(t *testing.T) {
	cfg := func() *Config {
		c := swapConfig()
		c.Mode = "unknown-host"
		return c
	}
	called := false
	next := http.HandlerFunc(func(http.ResponseWriter, *http.Request) { called = true })

	t.Run("swap.unknown-host: a page load gets 404 and the unknown-host page with the host as typed", func(t *testing.T) {
		rec := serve(t, cfg(), next, navigate("GET", "Foo.viktorbarzin.me:443"))
		if called {
			t.Fatal("the next handler ran")
		}
		assertSwapped(t, rec, 404, "No site at Foo.viktorbarzin.me</h1>")
		body := rec.Body.String()
		if !strings.Contains(body, "Check the address.") || !strings.Contains(body, `data-status-list=""`) ||
			!strings.Contains(body, `class="dot grey"`) || !strings.Contains(body, `<p class="about"></p>`) {
			t.Fatalf("page = %s", body)
		}
		if rec.Header().Get("Cache-Control") != "no-store" || rec.Header().Get("Content-Type") != "text/html; charset=utf-8" {
			t.Fatalf("headers = %v", rec.Header())
		}
	})

	t.Run("swap.unknown-host: the typed host is HTML-escaped", func(t *testing.T) {
		req := navigate("GET", "x.example")
		req.Host = `a"<b>.example`
		rec := serve(t, cfg(), next, req)
		if !strings.Contains(rec.Body.String(), "No site at a&quot;&lt;b&gt;.example</h1>") {
			t.Fatalf("page = %s", rec.Body.String())
		}
	})

	t.Run("swap.unknown-host: any other request gets 404 page not found as text", func(t *testing.T) {
		for _, m := range []string{"GET", "POST", "DELETE"} {
			req := httptest.NewRequest(m, "http://foo.viktorbarzin.me/api", nil)
			req.Header.Set("Accept", "application/json")
			rec := serve(t, cfg(), next, req)
			if rec.Code != 404 || rec.Body.String() != "404 page not found\n" ||
				rec.Header().Get("Content-Type") != "text/plain; charset=utf-8" {
				t.Fatalf("%s: %d %q %v", m, rec.Code, rec.Body.String(), rec.Header())
			}
		}
	})

	t.Run("swap.unknown-host: HEAD gets 404 and no body", func(t *testing.T) {
		for _, req := range []*http.Request{navigate("HEAD", "foo.viktorbarzin.me"), httptest.NewRequest("HEAD", "http://foo.viktorbarzin.me/", nil)} {
			rec := serve(t, cfg(), next, req)
			if rec.Code != 404 || rec.Body.Len() != 0 {
				t.Fatalf("got %d with %d body bytes", rec.Code, rec.Body.Len())
			}
		}
	})
	if called {
		t.Fatal("unknown-host mode called the next handler")
	}
}

func TestIncludeHosts(t *testing.T) {
	cfg := swapConfig()
	cfg.IncludeHosts = []string{"tv.example", "frigate.example"}

	t.Run("swap.every-host: a host outside includeHosts is untouched and its writer is not wrapped", func(t *testing.T) {
		orig := httptest.NewRecorder()
		var wrapped bool
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			wrapped = w != http.ResponseWriter(orig)
			app(502, appBody).ServeHTTP(w, r)
		})
		build(t, cfg, next).ServeHTTP(orig, navigate("GET", "other.example"))
		if wrapped {
			t.Fatal("writer wrapped for a host outside includeHosts")
		}
		assertUnchanged(t, orig, 502, appBody)
	})

	t.Run("swap.every-host: a listed host is swapped, with a port and in any case", func(t *testing.T) {
		rec := serve(t, cfg, app(502, appBody), navigate("GET", "TV.example:443"))
		assertSwapped(t, rec, 502, "TV isn&#39;t answering")
	})

	t.Run("swap.every-host: an empty includeHosts covers every host", func(t *testing.T) {
		rec := serve(t, swapConfig(), app(502, appBody), navigate("GET", "anything.example"))
		assertSwapped(t, rec, 502, "viktorbarzin.me isn&#39;t answering")
	})
}

type hijackRecorder struct {
	*httptest.ResponseRecorder
	hijacked bool
}

func (h *hijackRecorder) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	h.hijacked = true
	return nil, nil, nil
}

func TestWriterPassThrough(t *testing.T) {
	t.Run("swap.page-loads-only: the wrapped writer passes Hijack on", func(t *testing.T) {
		rw := &hijackRecorder{ResponseRecorder: httptest.NewRecorder()}
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			hj, ok := w.(http.Hijacker)
			if !ok {
				t.Fatal("wrapped writer does not implement http.Hijacker")
			}
			if _, _, err := hj.Hijack(); err != nil {
				t.Fatalf("Hijack: %v", err)
			}
		})
		build(t, swapConfig(), next).ServeHTTP(rw, navigate("GET", "tv.example"))
		if !rw.hijacked {
			t.Fatal("Hijack did not reach the outer writer")
		}
	})

	t.Run("swap.page-loads-only: Flush on an unchanged answer reaches the client", func(t *testing.T) {
		rec := httptest.NewRecorder()
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte("<html>"))
			w.(http.Flusher).Flush()
			if !rec.Flushed || rec.Body.String() != "<html>" {
				t.Errorf("flush did not reach the client: flushed=%v body=%q", rec.Flushed, rec.Body.String())
			}
		})
		build(t, swapConfig(), next).ServeHTTP(rec, navigate("GET", "tv.example"))
	})

	// Under Yaegi the proxy cannot see Flush on the wrapped writer, so the
	// wrapper flushes on its own when the proxy would have: after each write
	// of an answer with no Content-Length, or of an event stream.
	t.Run("swap.page-loads-only: a streamed page is flushed at each write without a Flush call", func(t *testing.T) {
		for name, header := range map[string]map[string]string{
			"no Content-Length": {"Content-Type": "text/html"},
			"event stream":      {"Content-Type": "text/event-stream; charset=utf-8", "Content-Length": "12"},
		} {
			rec := httptest.NewRecorder()
			next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				for k, v := range header {
					w.Header().Set(k, v)
				}
				_, _ = w.Write([]byte("<html>shell"))
				if !rec.Flushed || rec.Body.String() != "<html>shell" {
					t.Errorf("%s: first write not flushed: flushed=%v body=%q", name, rec.Flushed, rec.Body.String())
				}
				_, _ = w.Write([]byte("<p>late</p>"))
			})
			build(t, swapConfig(), next).ServeHTTP(rec, navigate("GET", "tv.example"))
			if rec.Body.String() != "<html>shell<p>late</p>" {
				t.Fatalf("%s: body = %q", name, rec.Body.String())
			}
		}
	})

	t.Run("swap.page-loads-only: a page with a Content-Length is not flushed per write", func(t *testing.T) {
		rec := httptest.NewRecorder()
		build(t, swapConfig(), app(200, "<html>whole page</html>")).ServeHTTP(rec, navigate("GET", "tv.example"))
		if rec.Flushed {
			t.Fatal("a sized answer was flushed per write; the proxy flushes those on its own timer")
		}
	})

	t.Run("swap.keeps-status: a swapped answer is not flushed per write", func(t *testing.T) {
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(502)
			_, _ = w.Write([]byte("partial"))
		})
		rec := serve(t, swapConfig(), next, navigate("GET", "tv.example"))
		if rec.Flushed || rec.Code != 502 {
			t.Fatalf("flushed=%v code=%d", rec.Flushed, rec.Code)
		}
	})

	t.Run("swap.keeps-status: Flush after a swap sends nothing of the app's body", func(t *testing.T) {
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(502)
			_, _ = w.Write([]byte("partial"))
			w.(http.Flusher).Flush()
			_, _ = w.Write([]byte("rest"))
		})
		rec := serve(t, swapConfig(), next, navigate("GET", "tv.example"))
		if strings.Contains(rec.Body.String(), "partial") || strings.Contains(rec.Body.String(), "rest") {
			t.Fatalf("body = %q", rec.Body.String())
		}
	})
}

func TestConfig(t *testing.T) {
	without := func(key string) string {
		// Drops the cause with this key from testCauses.
		var kept []string
		for _, line := range strings.Split(strings.Trim(testCauses, "[]\n "), "\n") {
			line = strings.TrimSuffix(strings.TrimSpace(line), ",")
			if line != "" && !strings.Contains(line, `"key":"`+key+`"`) {
				kept = append(kept, line)
			}
		}
		return "[" + strings.Join(kept, ",") + "]"
	}
	for _, tc := range []struct {
		name string
		edit func(c *Config)
	}{
		{"swap.unknown-host: New rejects an unknown mode", func(c *Config) { c.Mode = "replace" }},
		{"swap.unknown-host: New rejects an empty mode", func(c *Config) { c.Mode = "" }},
		{"look.one-template: New rejects an empty template", func(c *Config) { c.Template = "  " }},
		{"words.per-cause: New rejects empty causes", func(c *Config) { c.Causes = "" }},
		{"words.per-cause: New rejects causes that are not JSON", func(c *Config) { c.Causes = "[{" }},
		{"words.per-cause: New rejects causes missing the 504 cause", func(c *Config) { c.Causes = without("504") }},
		{"words.per-cause: New rejects causes missing the 403 cause", func(c *Config) { c.Causes = without("403") }},
		{"words.per-cause: New rejects causes missing the 404 cause", func(c *Config) { c.Causes = without("404") }},
		{"words.per-cause: New rejects a cause whose status differs from its key", func(c *Config) {
			c.Causes = strings.Replace(testCauses, `"key":"502","status":502`, `"key":"502","status":500`, 1)
		}},
		{"words.per-cause: New rejects an unknown dot colour", func(c *Config) {
			c.Causes = strings.Replace(testCauses, `"dot":"amber"`, `"dot":"blue"`, 1)
		}},
		{"words.per-cause: New rejects a cause with an empty headline", func(c *Config) {
			c.Causes = strings.Replace(testCauses, `"headline":"{{site}} hit an error"`, `"headline":""`, 1)
		}},
		{"words.per-cause: New rejects a duplicated cause key", func(c *Config) {
			c.Causes = strings.Replace(testCauses, `"key":"outage"`, `"key":"500"`, 1)
		}},
		{"site.named: New rejects sites that are not JSON", func(c *Config) { c.Sites = `{"a.example":` }},
		{"site.named: New rejects sites that are a list", func(c *Config) { c.Sites = `[]` }},
		{"swap.every-host: New rejects an includeHosts entry that is not a host", func(c *Config) {
			c.IncludeHosts = []string{"https://tv.example/"}
		}},
		{"swap.unknown-host: New rejects includeHosts in unknown-host mode", func(c *Config) {
			c.Mode = "unknown-host"
			c.IncludeHosts = []string{"tv.example"}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := swapConfig()
			tc.edit(c)
			if _, err := New(context.Background(), http.NotFoundHandler(), c, "test"); err == nil {
				t.Fatal("New accepted the config")
			} else if !strings.HasPrefix(err.Error(), "error-page: ") {
				t.Fatalf("error %q does not name the plugin", err)
			}
		})
	}

	t.Run("site.fallback: empty sites is accepted and every host gets the shared name", func(t *testing.T) {
		c := swapConfig()
		c.Sites = ""
		rec := serve(t, c, app(500, appBody), navigate("GET", "tv.example"))
		assertSwapped(t, rec, 500, "viktorbarzin.me hit an error")
	})

	t.Run("swap.statuses: CreateConfig defaults to swap mode", func(t *testing.T) {
		if got := CreateConfig().Mode; got != "swap" {
			t.Fatalf("default mode = %q", got)
		}
	})
}
