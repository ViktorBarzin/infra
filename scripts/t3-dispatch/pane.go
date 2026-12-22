// T3 pane: the lobby's T3 mode frames T3 beside the lobby's own session list
// (terminal-lobby specs/002-t3-mode, mode.t3-sidebar-folded), so T3's main
// sidebar repeats that list. T3 always opens with it expanded: it saves the
// state in a sidebar_state cookie but never reads it back (checked
// v0.1.17-nightly.20261218), and it has no setting for it. On a page that
// loads inside a frame, this script presses T3's own sidebar toggle once, so
// the pane opens folded and T3's toggle still unfolds it. T3 at its own
// address gets no script. The selectors are T3's data attributes, not its
// translated label; if a release renames them the script finds nothing and the
// sidebar just stays open.
package main

import (
	"net/http"
	"strings"
)

const paneFoldScript = `<script data-t3-pane-fold>(function(){` +
	`if(window.top===window)return;` +
	`var t0=Date.now();` +
	`function fold(){` +
	`var b=document.querySelector('[data-sidebar-control] [data-slot="sidebar-trigger"]');` +
	`if(!b)return false;` +
	`var w=b.closest('[data-slot="sidebar-wrapper"]');` +
	`if(w&&w.getAttribute('data-sidebar-state')==='expanded')b.click();` +
	`return true}` +
	`var o=new MutationObserver(function(){if(fold()||Date.now()-t0>20000)o.disconnect()});` +
	`o.observe(document.documentElement,{childList:true,subtree:true})` +
	`})()</script>`

// isFramed reports whether the browser asked for this page to load in a frame.
func isFramed(r *http.Request) bool {
	if r == nil {
		return false
	}
	switch r.Header.Get("Sec-Fetch-Dest") {
	case "iframe", "frame":
		return true
	}
	return false
}

// headTagsFor is what goes in front of </head> of a proxied HTML page: the PWA
// tags always, and the fold script when the page loads in a frame. The page
// varies on Sec-Fetch-Dest, so a cache keeps the framed copy apart.
func headTagsFor(resp *http.Response) string {
	if v := resp.Header.Get("Vary"); !strings.Contains(v, "Sec-Fetch-Dest") {
		if v == "" {
			resp.Header.Set("Vary", "Sec-Fetch-Dest")
		} else {
			resp.Header.Set("Vary", v+", Sec-Fetch-Dest")
		}
	}
	if isFramed(resp.Request) {
		return pwaHeadTags + paneFoldScript
	}
	return pwaHeadTags
}
