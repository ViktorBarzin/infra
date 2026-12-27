// Package error_page_plugin is a Traefik middleware plugin that replaces an
// app's 500-504 answer, and the home-network allow-list's 403, with the shared
// Error page, on browser page loads only (spec 009). API calls, fetch(),
// WebSockets and every other request get the app's answer unchanged.
//
// In mode unknown-host it answers every request itself with 404, for the
// catch-all route of hosts that have no router.
//
// It runs under Yaegi inside Traefik, so it uses the standard library only.
// Traefik disables every plugin when one fails to load: run
// scripts/yaegi-plugin-gate against this directory before shipping a change.
package error_page_plugin

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
)

const (
	modeSwap        = "swap"
	modeUnknownHost = "unknown-host"
)

// Config is the plugin configuration (Middleware.spec.plugin.error-page).
//
// Traefik decodes the Middleware into this struct with mapstructure, which
// ignores json tags and matches a key to a field by name, case-insensitively.
// Each field is named after its key so that Traefik and the json tags (used by
// the Yaegi gate) agree. Causes and Sites are JSON strings on purpose, so the
// CRD decoding sees only strings and cannot change nested types.
type Config struct {
	// Mode is "swap" (the default) or "unknown-host".
	Mode string `json:"mode,omitempty" yaml:"mode,omitempty"`
	// Template is modules/error_page/error_page.html.
	Template string `json:"template,omitempty" yaml:"template,omitempty"`
	// Causes is modules/error_page/causes.json, as a string.
	Causes string `json:"causes,omitempty" yaml:"causes,omitempty"`
	// Sites is a JSON object, host to {"name","description","networkOnly"}.
	// Empty means no site entries: every host gets the shared name.
	Sites string `json:"sites,omitempty" yaml:"sites,omitempty"`
	// IncludeHosts, when non-empty, are the only hosts swap mode touches.
	// Exact names or "*.suffix". For the staged rollout only.
	IncludeHosts []string `json:"includeHosts,omitempty" yaml:"includeHosts,omitempty"`
}

// CreateConfig returns the defaults Traefik overlays the Middleware config on.
func CreateConfig() *Config {
	return &Config{Mode: modeSwap}
}

// ErrorPage is the middleware.
type ErrorPage struct {
	next        http.Handler
	unknownHost bool
	include     *hostMatcher
	page        *renderer
}

// New builds the middleware. Every config fault is reported here, so a
// request never meets a missing cause or an unparsed list.
func New(ctx context.Context, next http.Handler, cfg *Config, name string) (http.Handler, error) {
	mode := strings.TrimSpace(cfg.Mode)
	if mode != modeSwap && mode != modeUnknownHost {
		return nil, fmt.Errorf("error-page: mode %q is neither %q nor %q", cfg.Mode, modeSwap, modeUnknownHost)
	}
	if strings.TrimSpace(cfg.Template) == "" {
		return nil, errors.New("error-page: template is empty")
	}
	causes, err := parseCauses(cfg.Causes)
	if err != nil {
		return nil, fmt.Errorf("error-page: causes: %w", err)
	}
	sites, err := parseSites(cfg.Sites)
	if err != nil {
		return nil, fmt.Errorf("error-page: sites: %w", err)
	}
	include, err := newHostMatcher(cfg.IncludeHosts)
	if err != nil {
		return nil, fmt.Errorf("error-page: includeHosts: %w", err)
	}
	if mode == modeUnknownHost && !include.empty() {
		return nil, errors.New("error-page: includeHosts applies to swap mode only; unknown-host mode answers every request")
	}
	return &ErrorPage{
		next:        next,
		unknownHost: mode == modeUnknownHost,
		include:     include,
		page:        &renderer{template: cfg.Template, causes: causes, sites: sites},
	}, nil
}

func (p *ErrorPage) ServeHTTP(rw http.ResponseWriter, req *http.Request) {
	if p.unknownHost {
		p.serveUnknownHost(rw, req)
		return
	}
	if !isPageLoad(req) {
		p.next.ServeHTTP(rw, req)
		return
	}
	host := normalizeHost(requestHost(req))
	if !p.include.empty() && !p.include.match(host) {
		p.next.ServeHTTP(rw, req)
		return
	}
	w := &swapWriter{rw: rw, req: req, page: p.page, networkOnly: p.page.networkOnly(host)}
	p.next.ServeHTTP(w, req)
}

// serveUnknownHost answers 404: the unknown-host Error page for a page load,
// the text Traefik itself sends for anything else.
func (p *ErrorPage) serveUnknownHost(rw http.ResponseWriter, req *http.Request) {
	if isPageLoad(req) {
		writePage(rw, req, p.page.render(causeUnknownHost, req))
		return
	}
	body := "404 page not found\n"
	h := rw.Header()
	h.Set("Content-Type", "text/plain; charset=utf-8")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Length", fmt.Sprint(len(body)))
	rw.WriteHeader(http.StatusNotFound)
	if req.Method != http.MethodHead {
		_, _ = rw.Write([]byte(body))
	}
}

// isPageLoad reports whether req is a browser page load (swap.page-loads-only):
// GET or HEAD, not a WebSocket upgrade, and Sec-Fetch-Mode navigate, or no
// Sec-Fetch-Mode and an Accept that names text/html.
func isPageLoad(req *http.Request) bool {
	if req.Method != http.MethodGet && req.Method != http.MethodHead {
		return false
	}
	if req.Header.Get("Upgrade") != "" {
		return false
	}
	for _, v := range req.Header.Values("Connection") {
		if strings.Contains(strings.ToLower(v), "upgrade") {
			return false
		}
	}
	if modes := req.Header.Values("Sec-Fetch-Mode"); len(modes) > 0 {
		return strings.EqualFold(strings.TrimSpace(modes[0]), "navigate")
	}
	for _, v := range req.Header.Values("Accept") {
		if strings.Contains(strings.ToLower(v), "text/html") {
			return true
		}
	}
	return false
}

// requestHost is the Host the client sent.
func requestHost(req *http.Request) string {
	if req.Host == "" && req.URL != nil {
		return req.URL.Host
	}
	return req.Host
}
