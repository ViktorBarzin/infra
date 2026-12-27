package error_page_plugin

import (
	"net/http"
	"os"
	"strconv"
	"strings"
	"testing"
)

// moduleDir is the shared template module, which Terraform passes to the
// Middleware. The plugin cannot read it at runtime (only its own .go files
// ship), so this test proves the files it is given render cleanly.
const moduleDir = "../../../../../modules/error_page/"

func moduleConfig(t *testing.T) *Config {
	t.Helper()
	tpl, err := os.ReadFile(moduleDir + "error_page.html")
	if err != nil {
		t.Fatal(err)
	}
	causes, err := os.ReadFile(moduleDir + "causes.json")
	if err != nil {
		t.Fatal(err)
	}
	c := CreateConfig()
	c.Template = string(tpl)
	c.Causes = string(causes)
	c.Sites = testSites
	return c
}

func TestModuleTemplate(t *testing.T) {
	// words.per-cause, with <Site> = TV (Frigate for the network block), as
	// HTML-escaped in the page.
	for _, tc := range []struct {
		status         int
		host           string
		headline, body string
		dot            string
		statusList     string
	}{
		{500, "tv.example", "TV hit an error", "Something went wrong inside TV while loading this page. Try again in a minute.", "red", "1"},
		{502, "tv.example", "TV isn&#39;t answering", "TV isn&#39;t responding right now. Try again in a few minutes.", "red", "1"},
		{503, "tv.example", "TV is busy or starting", "TV can&#39;t take this request right now. Try again in a minute.", "amber", "1"},
		{504, "tv.example", "TV took too long to answer", "The page didn&#39;t load in time. Try again in a minute.", "red", "1"},
		{403, "frigate.example", "Frigate isn&#39;t available from your network", "It opens only from home or over the VPN.", "grey", ""},
	} {
		t.Run("words.per-cause: the module renders the "+tc.headline+" page", func(t *testing.T) {
			rec := serve(t, moduleConfig(t), app(tc.status, appBody), navigate("GET", tc.host))
			got := rec.Body.String()
			if rec.Code != tc.status {
				t.Fatalf("status = %d", rec.Code)
			}
			for _, want := range []string{
				"<title>" + tc.headline + "</title>",
				tc.headline + "</h1>",
				tc.body,
				`class="pulse ` + tc.dot + `"`,
				`data-status-list="` + tc.statusList + `"`,
				"Error " + strconv.Itoa(tc.status),
			} {
				if !strings.Contains(got, want) {
					t.Errorf("page lacks %q", want)
				}
			}
			if strings.Contains(got, "{{") {
				t.Errorf("a token is left in the page")
			}
		})
	}

	t.Run("swap.unknown-host: the module renders the unknown-host page", func(t *testing.T) {
		c := moduleConfig(t)
		c.Mode = "unknown-host"
		rec := serve(t, c, http.NotFoundHandler(), navigate("GET", "foo.viktorbarzin.me"))
		got := rec.Body.String()
		if rec.Code != 404 || !strings.Contains(got, "No site at foo.viktorbarzin.me</h1>") ||
			!strings.Contains(got, "Check the address.") || strings.Contains(got, "{{") {
			t.Fatalf("%d %s", rec.Code, got)
		}
	})

	t.Run("words.no-homelab-claim: no rendered page says the homelab, server or cluster is down", func(t *testing.T) {
		for _, status := range []int{500, 502, 503, 504} {
			got := strings.ToLower(serve(t, moduleConfig(t), app(status, appBody), navigate("GET", "tv.example")).Body.String())
			for _, word := range []string{"homelab", "server", "cluster"} {
				if strings.Contains(got, word) {
					t.Errorf("%d page says %q", status, word)
				}
			}
		}
	})
}
