package error_page_plugin

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// sharedName is the name a host with no site entry, or an entry with no name,
// shows (site.fallback).
const sharedName = "viktorbarzin.me"

const (
	causeNetworkBlock = "403"
	causeUnknownHost  = "404"
)

// requiredCauses are the causes this plugin renders. causes.json also holds
// "outage", which only the Worker uses.
var requiredCauses = []string{"500", "502", "503", "504", causeNetworkBlock, causeUnknownHost}

// cause is one entry of modules/error_page/causes.json.
type cause struct {
	Key        string `json:"key"`
	Status     int    `json:"status"`
	Headline   string `json:"headline"`
	Body       string `json:"body"`
	Dot        string `json:"dot"`
	StatusList bool   `json:"status_list"`
}

// site is one entry of the site list built in stacks/cloudflared.
type site struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	NetworkOnly bool   `json:"networkOnly"`
}

func parseCauses(raw string) (map[string]cause, error) {
	if strings.TrimSpace(raw) == "" {
		return nil, errors.New("empty")
	}
	var list []cause
	if err := json.Unmarshal([]byte(raw), &list); err != nil {
		return nil, err
	}
	out := make(map[string]cause, len(list))
	for _, c := range list {
		if _, dup := out[c.Key]; dup {
			return nil, fmt.Errorf("cause %q appears twice", c.Key)
		}
		if strings.TrimSpace(c.Headline) == "" {
			return nil, fmt.Errorf("cause %q has an empty headline", c.Key)
		}
		if c.Dot != "red" && c.Dot != "amber" && c.Dot != "grey" {
			return nil, fmt.Errorf("cause %q has dot %q, want red, amber or grey", c.Key, c.Dot)
		}
		if n, err := strconv.Atoi(c.Key); err == nil && n != c.Status {
			return nil, fmt.Errorf("cause %q has status %d", c.Key, c.Status)
		}
		out[c.Key] = c
	}
	for _, k := range requiredCauses {
		if _, ok := out[k]; !ok {
			return nil, fmt.Errorf("cause %q is missing", k)
		}
	}
	return out, nil
}

func parseSites(raw string) (map[string]site, error) {
	if strings.TrimSpace(raw) == "" {
		return map[string]site{}, nil
	}
	var in map[string]site
	if err := json.Unmarshal([]byte(raw), &in); err != nil {
		return nil, err
	}
	out := make(map[string]site, len(in))
	for host, s := range in {
		out[normalizeHost(host)] = s
	}
	return out, nil
}

// renderer holds one Middleware's template, causes and site list. Pages are
// rendered per request, only for a swapped answer: holding a page per site
// and cause would cost megabytes in each of the hundreds of router instances.
type renderer struct {
	template string
	causes   map[string]cause
	sites    map[string]site
}

type renderedPage struct {
	status int
	html   string
}

func (r *renderer) networkOnly(host string) bool {
	return r.sites[host].NetworkOnly
}

// escaper matches escapeHtml in the Worker (worker_failover.js), so both
// render the same bytes.
var escaper = strings.NewReplacer(
	"&", "&amp;",
	"<", "&lt;",
	">", "&gt;",
	`"`, "&quot;",
	"'", "&#39;",
)

// render fills the template for cause key (shared render algorithm, spec 009).
// Each step replaces in one pass, so token text inside a site name or
// description is never expanded.
func (r *renderer) render(key string, req *http.Request) renderedPage {
	c := r.causes[key]
	raw := requestHost(req)
	s := r.sites[normalizeHost(raw)]
	name := s.Name
	description := s.Description
	if name == "" {
		name = sharedName
		description = ""
	}
	words := strings.NewReplacer("{{site}}", name, "{{host}}", stripPort(raw))
	headline := escaper.Replace(words.Replace(c.Headline))
	statusList := ""
	if c.StatusList {
		statusList = "1"
	}
	page := strings.NewReplacer(
		"{{title}}", headline,
		"{{headline}}", headline,
		"{{body}}", escaper.Replace(words.Replace(c.Body)),
		"{{site_description}}", escaper.Replace(description),
		"{{dot}}", c.Dot,
		"{{status_code}}", strconv.Itoa(c.Status),
		"{{rendered_at}}", time.Now().UTC().Format("2006-01-02T15:04:05Z"),
		"{{status_list}}", statusList,
	).Replace(r.template)
	return renderedPage{status: c.Status, html: page}
}
