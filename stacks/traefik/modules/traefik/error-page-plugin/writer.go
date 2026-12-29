package error_page_plugin

import (
	"bufio"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
)

// Headers an app's answer loses when the Error page replaces it. They describe
// the app's body or would act on the page (CSP would block its inline style
// and script). Every other header stays, including X-Homelab-Origin, which
// origin-stamp sets outside this plugin.
var droppedHeaders = []string{
	"Content-Disposition",
	"Content-Encoding",
	"Content-Length",
	"Content-Security-Policy",
	"Content-Security-Policy-Report-Only",
	"ETag",
	"Last-Modified",
	"Set-Cookie",
}

const (
	stateUndecided   = iota // no final status line yet
	statePassthrough        // the app's answer streams through unchanged
	stateSwapped            // the Error page went out; the app's body is discarded
)

// swapWriter wraps the writer of a page load. It decides at the final status
// line: a swapped status gets the Error page at once, anything else streams
// through with no buffering.
type swapWriter struct {
	rw          http.ResponseWriter
	req         *http.Request
	page        *renderer
	networkOnly bool
	state       int
	// flushEach is set for a passed-through answer the proxy would flush at
	// every write (see streamed).
	flushEach bool
}

func (w *swapWriter) Header() http.Header {
	return w.rw.Header()
}

func (w *swapWriter) WriteHeader(code int) {
	if w.state != stateUndecided {
		return
	}
	// 1xx informational answers (103 Early Hints) go out and the final status
	// is still to come. 101 is final.
	if code >= 100 && code < 200 && code != http.StatusSwitchingProtocols {
		w.rw.WriteHeader(code)
		return
	}
	key := swapCause(code, w.networkOnly)
	if key == "" {
		w.state = statePassthrough
		w.flushEach = streamed(w.rw.Header())
		w.rw.WriteHeader(code)
		return
	}
	w.state = stateSwapped
	writePage(w.rw, w.req, w.page.render(key, w.req))
}

func (w *swapWriter) Write(b []byte) (int, error) {
	if w.state == stateUndecided {
		w.WriteHeader(http.StatusOK)
	}
	if w.state == stateSwapped {
		return len(b), nil
	}
	n, err := w.rw.Write(b)
	if err == nil && w.flushEach {
		if f, ok := w.rw.(http.Flusher); ok {
			f.Flush()
		}
	}
	return n, err
}

// streamed reports whether the proxy flushes this answer at every write:
// httputil.ReverseProxy does so for an answer with no Content-Length and for
// text/event-stream (its flushInterval returns -1).
//
// Under Yaegi that Flush never reaches this wrapper. Yaegi v0.16.3, which
// Traefik v3.8.2 embeds, hands compiled code a composed wrapper for
// ResponseWriter plus Hijacker only (stdlib/wrapper-composed.go,
// _netHTTPResponseWriterHijacker), so the proxy's and compress's
// w.(http.Flusher) fails and a streamed page, such as server-rendered HTML
// that sends its shell before a slow loader, would sit in buffers until the
// answer ends. Flushing here for the same answers restores that timing.
// Remove this when the Yaegi that Traefik embeds adds a Flusher wrapper: the
// gate's TestErrorPageUnderYaegi logs "compiled code sees Flusher".
func streamed(h http.Header) bool {
	if h.Get("Content-Length") == "" {
		return true
	}
	ct := strings.ToLower(strings.TrimSpace(h.Get("Content-Type")))
	return strings.HasPrefix(ct, "text/event-stream")
}

// Flush passes on for an unchanged answer. Under Yaegi, compiled code does not
// see this method on the wrapper (README, "Yaegi notes"); Write flushes
// streamed answers itself for that reason (see streamed). Flush is here for
// compiled callers and the unit tests.
func (w *swapWriter) Flush() {
	if w.state == stateUndecided {
		w.WriteHeader(http.StatusOK)
	}
	if f, ok := w.rw.(http.Flusher); ok {
		f.Flush()
	}
}

// Hijack hands the connection on. A WebSocket upgrade is never wrapped, but a
// page load that an app upgrades anyway must still work.
func (w *swapWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	hj, ok := w.rw.(http.Hijacker)
	if !ok {
		return nil, nil, fmt.Errorf("error-page: %T does not implement http.Hijacker", w.rw)
	}
	conn, brw, err := hj.Hijack()
	if err == nil {
		w.state = statePassthrough
	}
	return conn, brw, err
}

// swapCause returns the cause key for a status the plugin swaps on a page
// load, or "" for a status it leaves alone (swap.statuses). 501 Not
// Implemented is the app's own answer to a method it does not support, not a
// failure of the site, and causes.json has no words for it, so it passes.
// Every key returned here is in requiredCauses, which New checks.
func swapCause(code int, networkOnly bool) string {
	if code == 500 || code == 502 || code == 503 || code == 504 {
		return strconv.Itoa(code)
	}
	if code == http.StatusForbidden && networkOnly {
		return causeNetworkBlock
	}
	return ""
}

// writePage sends a rendered Error page with its status. HEAD gets the
// headers only.
func writePage(rw http.ResponseWriter, req *http.Request, p renderedPage) {
	h := rw.Header()
	for _, k := range droppedHeaders {
		h.Del(k)
	}
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Length", strconv.Itoa(len(p.html)))
	rw.WriteHeader(p.status)
	if req.Method != http.MethodHead {
		_, _ = rw.Write([]byte(p.html))
	}
}
