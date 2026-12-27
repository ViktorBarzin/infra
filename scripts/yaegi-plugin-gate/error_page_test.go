package main

// Runs error-page-plugin under Yaegi, loaded the way Traefik loads a local
// plugin, with the real template and causes from modules/error_page. It checks
// what the plugin's compiled tests cannot: that the interpreted code swaps the
// same answers, that compiled code still sees Hijack on the wrapped writer,
// that the original writer reaches requests the plugin leaves alone, and what
// New() costs with a full site list, since Traefik builds one instance per
// router.

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/traefik/yaegi/interp"
	"github.com/traefik/yaegi/stdlib"
)

const (
	errorPageDir    = "../../stacks/traefik/modules/traefik/error-page-plugin"
	errorPageImport = "github.com/viktorbarzin/error-page-plugin"
	errorPageModule = "../../modules/error_page/"
)

// errorPageCfg is the Middleware's plugin block, as JSON keys.
type errorPageCfg struct {
	Mode         string   `json:"mode"`
	Template     string   `json:"template"`
	Causes       string   `json:"causes"`
	Sites        string   `json:"sites"`
	IncludeHosts []string `json:"includeHosts,omitempty"`
}

type errorPageSite struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	NetworkOnly bool   `json:"networkOnly"`
}

// errorPageConfig is the Middleware config as Terraform builds it: the module
// files as strings and a site list of about the live size.
func errorPageConfig(t *testing.T, mode string, includeHosts []string) errorPageCfg {
	t.Helper()
	tpl, err := os.ReadFile(errorPageModule + "error_page.html")
	if err != nil {
		t.Fatal(err)
	}
	causes, err := os.ReadFile(errorPageModule + "causes.json")
	if err != nil {
		t.Fatal(err)
	}
	sites := map[string]errorPageSite{
		"tv.example":      {Name: "TV", Description: "TV channels"},
		"frigate.example": {Name: "Frigate", Description: "NVR & object detection", NetworkOnly: true},
	}
	for i := 0; i < 200; i++ {
		sites[fmt.Sprintf("app%03d.example", i)] = errorPageSite{
			Name: fmt.Sprintf("App %d", i), Description: "A site with a description of usual length", NetworkOnly: i%6 == 0,
		}
	}
	siteJSON, err := json.Marshal(sites)
	if err != nil {
		t.Fatal(err)
	}
	return errorPageCfg{
		Mode:         mode,
		Template:     string(tpl),
		Causes:       string(causes),
		Sites:        string(siteJSON),
		IncludeHosts: includeHosts,
	}
}

type errorPagePlugin struct {
	create reflect.Value
	newMW  reflect.Value
}

func loadErrorPage(t *testing.T) errorPagePlugin {
	t.Helper()
	goPath, err := stageGoPath(errorPageDir, errorPageImport)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(goPath) })

	i := interp.New(interp.Options{GoPath: goPath, Env: os.Environ()})
	if err := i.Use(stdlib.Symbols); err != nil {
		t.Fatal(err)
	}
	if _, err := i.Eval(`import "` + errorPageImport + `"`); err != nil {
		t.Fatalf("import under yaegi: %v", err)
	}
	vCreate, err := i.Eval("error_page_plugin.CreateConfig")
	if err != nil {
		t.Fatal(err)
	}
	vNew, err := i.Eval("error_page_plugin.New")
	if err != nil {
		t.Fatal(err)
	}
	return errorPagePlugin{create: vCreate, newMW: vNew}
}

// build overlays cfg onto CreateConfig() and calls New().
func (p errorPagePlugin) build(t *testing.T, cfg errorPageCfg, next http.Handler) (http.Handler, error) {
	t.Helper()
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	c := p.create.Call(nil)[0]
	if err := json.Unmarshal(raw, c.Interface()); err != nil {
		t.Fatal(err)
	}
	out := p.newMW.Call([]reflect.Value{
		reflect.ValueOf(context.Background()), reflect.ValueOf(next), c, reflect.ValueOf("yaegi"),
	})
	if e := out[1].Interface(); e != nil {
		return nil, e.(error)
	}
	return out[0].Interface().(http.Handler), nil
}

func pageLoad(method, host string) *http.Request {
	req := httptest.NewRequest(method, "http://"+host+"/", nil)
	req.Host = host
	req.Header.Set("Sec-Fetch-Mode", "navigate")
	req.Header.Set("Accept", "text/html,*/*;q=0.8")
	return req
}

func failingApp(status int) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Access-Control-Allow-Origin", "https://other.example")
		w.Header().Set("Set-Cookie", "s=1")
		w.WriteHeader(status)
		_, _ = w.Write([]byte(`{"error":"app"}`))
	})
}

func TestErrorPageUnderYaegi(t *testing.T) {
	plugin := loadErrorPage(t)
	mustBuild := func(cfg errorPageCfg, next http.Handler) http.Handler {
		h, err := plugin.build(t, cfg, next)
		if err != nil {
			t.Fatalf("New: %v", err)
		}
		return h
	}
	swap := func(next http.Handler) http.Handler { return mustBuild(errorPageConfig(t, "swap", nil), next) }

	t.Run("look.one-template: every Config json tag equals its field name, as Traefik's decoder needs", func(t *testing.T) {
		// Traefik decodes the Middleware with mapstructure, which ignores json
		// tags and matches field names case-insensitively; this gate decodes
		// with encoding/json. They agree only while each tag names its field.
		typ := plugin.create.Call(nil)[0].Elem().Type()
		if typ.NumField() == 0 {
			t.Fatalf("Config type %v has no fields under yaegi", typ)
		}
		for i := 0; i < typ.NumField(); i++ {
			f := typ.Field(i)
			tag := strings.Split(f.Tag.Get("json"), ",")[0]
			if !strings.EqualFold(tag, f.Name) {
				t.Errorf("field %s has json tag %q; Traefik would not fill it from that key", f.Name, tag)
			}
		}
	})

	for status, headline := range map[int]string{
		500: "TV hit an error",
		502: "TV isn&#39;t answering",
		503: "TV is busy or starting",
		504: "TV took too long to answer",
	} {
		t.Run(fmt.Sprintf("swap.statuses: %d on a page load gets the error page", status), func(t *testing.T) {
			rec := httptest.NewRecorder()
			rec.Header().Set("X-Homelab-Origin", "cluster")
			swap(failingApp(status)).ServeHTTP(rec, pageLoad("GET", "tv.example:443"))
			body := rec.Body.String()
			if rec.Code != status || !strings.Contains(body, headline+"</h1>") || strings.Contains(body, "{{") {
				t.Fatalf("%d %q", rec.Code, body)
			}
			h := rec.Header()
			if h.Get("Content-Type") != "text/html; charset=utf-8" || h.Get("Cache-Control") != "no-store" ||
				h.Get("Set-Cookie") != "" || h.Get("X-Homelab-Origin") != "cluster" {
				t.Fatalf("headers %v", h)
			}
		})
	}

	t.Run("swap.statuses: 403 swaps only on a networkOnly host", func(t *testing.T) {
		rec := httptest.NewRecorder()
		swap(failingApp(403)).ServeHTTP(rec, pageLoad("GET", "frigate.example"))
		if rec.Code != 403 || !strings.Contains(rec.Body.String(), "Frigate isn&#39;t available from your network</h1>") {
			t.Fatalf("networkOnly host: %d %q", rec.Code, rec.Body.String())
		}
		rec = httptest.NewRecorder()
		swap(failingApp(403)).ServeHTTP(rec, pageLoad("GET", "tv.example"))
		if rec.Code != 403 || rec.Body.String() != `{"error":"app"}` {
			t.Fatalf("app's own 403: %d %q", rec.Code, rec.Body.String())
		}
	})

	t.Run("swap.page-loads-only: a fetch() gets the original writer and the app's answer", func(t *testing.T) {
		orig := hijackableRecorder{httptest.NewRecorder()}
		var same bool
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, same = w.(hijackableRecorder)
			failingApp(502).ServeHTTP(w, r)
		})
		req := pageLoad("GET", "tv.example")
		req.Header.Set("Sec-Fetch-Mode", "cors")
		swap(next).ServeHTTP(orig, req)
		if !same || orig.Code != 502 || orig.Body.String() != `{"error":"app"}` ||
			orig.Header().Get("Access-Control-Allow-Origin") != "https://other.example" {
			t.Fatalf("wrapped=%v %d %q %v", !same, orig.Code, orig.Body.String(), orig.Header())
		}
	})

	t.Run("swap.page-loads-only: the wrapped writer keeps Hijacker for compiled code", func(t *testing.T) {
		var hijacker, flusher bool
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, hijacker = w.(http.Hijacker)
			_, flusher = w.(http.Flusher)
			w.WriteHeader(204)
		})
		swap(next).ServeHTTP(hijackableRecorder{httptest.NewRecorder()}, pageLoad("GET", "tv.example"))
		if !hijacker {
			t.Fatal("compiled code cannot see Hijack on the writer the plugin passes on")
		}
		t.Logf("compiled code sees Flusher on the wrapped writer: %v", flusher)
	})

	t.Run("swap.page-loads-only: an unchanged page streams through", func(t *testing.T) {
		rec := httptest.NewRecorder()
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte("<html>a"))
			_, _ = w.Write([]byte("b</html>"))
		})
		swap(next).ServeHTTP(rec, pageLoad("GET", "tv.example"))
		if rec.Code != 200 || rec.Body.String() != "<html>ab</html>" {
			t.Fatalf("%d %q", rec.Code, rec.Body.String())
		}
	})

	t.Run("swap.page-loads-only: a streamed page reaches the client at each write", func(t *testing.T) {
		// Compiled code cannot see Flush on the wrapped writer under Yaegi,
		// so the plugin flushes each write of an answer with no
		// Content-Length itself, as the proxy would.
		rec := httptest.NewRecorder()
		var shellFlushed bool
		next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte("<html>shell"))
			shellFlushed = rec.Flushed && rec.Body.String() == "<html>shell"
			_, _ = w.Write([]byte("<p>late</p></html>"))
		})
		swap(next).ServeHTTP(rec, pageLoad("GET", "tv.example"))
		if !shellFlushed || rec.Body.String() != "<html>shell<p>late</p></html>" {
			t.Fatalf("shell flushed before the rest: %v; body %q", shellFlushed, rec.Body.String())
		}
	})

	t.Run("swap.keeps-status: HEAD gets the status and no body", func(t *testing.T) {
		rec := httptest.NewRecorder()
		swap(failingApp(502)).ServeHTTP(rec, pageLoad("HEAD", "tv.example"))
		if rec.Code != 502 || rec.Body.Len() != 0 || rec.Header().Get("Content-Type") != "text/html; charset=utf-8" {
			t.Fatalf("%d %q %v", rec.Code, rec.Body.String(), rec.Header())
		}
	})

	t.Run("swap.every-host: includeHosts leaves other hosts alone", func(t *testing.T) {
		mw := mustBuild(errorPageConfig(t, "swap", []string{"tv.example"}), failingApp(502))
		for host, swapped := range map[string]bool{"TV.example": true, "app001.example": false} {
			rec := httptest.NewRecorder()
			mw.ServeHTTP(rec, pageLoad("GET", host))
			if got := strings.Contains(rec.Body.String(), "</h1>"); got != swapped || rec.Code != 502 {
				t.Fatalf("%s: swapped=%v, want %v (%d)", host, got, swapped, rec.Code)
			}
		}
	})

	t.Run("swap.unknown-host: 404 page for a page load, text otherwise", func(t *testing.T) {
		called := false
		mw := mustBuild(errorPageConfig(t, "unknown-host", nil), http.HandlerFunc(func(http.ResponseWriter, *http.Request) { called = true }))
		rec := httptest.NewRecorder()
		mw.ServeHTTP(rec, pageLoad("GET", "foo.viktorbarzin.me"))
		if rec.Code != 404 || !strings.Contains(rec.Body.String(), "No site at foo.viktorbarzin.me</h1>") {
			t.Fatalf("page load: %d %q", rec.Code, rec.Body.String())
		}
		rec = httptest.NewRecorder()
		mw.ServeHTTP(rec, httptest.NewRequest("GET", "http://foo.viktorbarzin.me/api", nil))
		if rec.Code != 404 || rec.Body.String() != "404 page not found\n" || called {
			t.Fatalf("other request: %d %q called=%v", rec.Code, rec.Body.String(), called)
		}
	})

	t.Run("words.per-cause: New rejects a bad config instead of failing at request time", func(t *testing.T) {
		for name, edit := range map[string]func(*errorPageCfg){
			"unknown mode":       func(c *errorPageCfg) { c.Mode = "nope" },
			"empty template":     func(c *errorPageCfg) { c.Template = "" },
			"causes not JSON":    func(c *errorPageCfg) { c.Causes = "[{" },
			"causes without 504": func(c *errorPageCfg) { c.Causes = dropCause(t, c.Causes, "504") },
			"sites not JSON":     func(c *errorPageCfg) { c.Sites = "{" },
			"bad includeHosts":   func(c *errorPageCfg) { c.IncludeHosts = []string{"https://x/"} },
		} {
			cfg := errorPageConfig(t, "swap", nil)
			edit(&cfg)
			if _, err := plugin.build(t, cfg, http.NotFoundHandler()); err == nil {
				t.Errorf("%s: New accepted it under yaegi", name)
			}
		}
	})

	t.Run("swap.every-host: New with a 200-host site list stays cheap", func(t *testing.T) {
		// Traefik calls New() once per router for an entrypoint middleware,
		// about 300 times at startup and on each config change.
		cfg := errorPageConfig(t, "swap", nil)
		const n = 20
		start := time.Now()
		for i := 0; i < n; i++ {
			mustBuild(cfg, http.NotFoundHandler())
		}
		per := time.Since(start) / n
		t.Logf("New() under yaegi: %v per instance", per)
		if per > 50*time.Millisecond {
			t.Fatalf("New() took %v per instance under yaegi, budget 50ms", per)
		}
	})
}

// dropCause removes the cause with this key from a causes JSON list.
func dropCause(t *testing.T, causesJSON, key string) string {
	t.Helper()
	var list []json.RawMessage
	if err := json.Unmarshal([]byte(causesJSON), &list); err != nil {
		t.Fatal(err)
	}
	var kept []json.RawMessage
	for _, raw := range list {
		var c struct {
			Key string `json:"key"`
		}
		if err := json.Unmarshal(raw, &c); err != nil {
			t.Fatal(err)
		}
		if c.Key != key {
			kept = append(kept, raw)
		}
	}
	out, err := json.Marshal(kept)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}
