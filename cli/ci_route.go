package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// ci-route (infra stacks/ci-route, docs/architecture/ci-cd.md "ci-route")
// starts a listed app repo's GitHub workflows when Forgejo reports a push, in
// place of the relay pipeline that `ci watch` used to find in Woodpecker. Its
// GET /routes?repo=&sha= says what it did with a commit: which workflows the
// push starts, where each route went and the GitHub run that builds it.
//
// `ci watch` follows that record when ci-route builds the repo (listed, and
// not in its dry run); otherwise it watches the Woodpecker pipeline as before.

const ciRouteDefaultURL = "https://ci-route.viktorbarzin.me"

type ciRouteRun struct {
	ID         int64  `json:"id"`
	URL        string `json:"url"`
	Status     string `json:"status"`
	Conclusion string `json:"conclusion"`
}

type ciRouteRoute struct {
	Workflow string      `json:"workflow"`
	State    string      `json:"state"`
	Result   string      `json:"result"`
	Detail   string      `json:"detail"`
	Run      *ciRouteRun `json:"run"`
}

type ciRouteDecision struct {
	Workflow string `json:"workflow"`
	Start    bool   `json:"start"`
	Reason   string `json:"reason"`
}

type ciRoutePush struct {
	Ignored   string            `json:"ignored"`
	Error     string            `json:"error"`
	Decisions []ciRouteDecision `json:"decisions"`
}

type ciRouteRecord struct {
	DryRun bool           `json:"dry_run"`
	Listed bool           `json:"listed"`
	Pushes []ciRoutePush  `json:"pushes"`
	Routes []ciRouteRoute `json:"routes"`
}

// ciRouteLookup reads ci-route's record of a commit. repo is Forgejo's owner/name.
func ciRouteLookup(repo, sha string) (ciRouteRecord, error) {
	base := firstEnv("HOMELAB_CI_ROUTE_URL")
	if base == "" {
		base = ciRouteDefaultURL
	}
	var rec ciRouteRecord
	q := url.Values{"repo": {repo}, "sha": {sha}}
	resp, err := (&http.Client{Timeout: 20 * time.Second}).Get(base + "/routes?" + q.Encode())
	if err != nil {
		return rec, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return rec, fmt.Errorf("ci-route answered HTTP %d for %s %s", resp.StatusCode, repo, short(sha))
	}
	return rec, json.NewDecoder(resp.Body).Decode(&rec)
}

// ciRouteVerdict reads one look at the record. done is true when nothing more
// will happen to the commit; err is set when it did not build or failed.
func ciRouteVerdict(rec ciRouteRecord) (seen, done bool, summary string, err error) {
	if len(rec.Pushes) == 0 && len(rec.Routes) == 0 {
		return false, false, "", nil
	}
	for _, p := range rec.Pushes {
		switch p.Ignored {
		case "":
		case "skip-ci", "deleted":
			if len(rec.Routes) == 0 {
				return true, true, "ci-route: the commit is marked [skip ci]; nothing builds", nil
			}
		default:
			return true, true, "", fmt.Errorf("ci-route built nothing for this push: %s %s", p.Ignored, p.Error)
		}
	}
	if len(rec.Routes) == 0 {
		var why []string
		for _, p := range rec.Pushes {
			for _, d := range p.Decisions {
				why = append(why, d.Workflow+" skips ("+d.Reason+")")
			}
		}
		if len(why) == 0 {
			return true, false, "", nil // the push is still being read
		}
		return true, true, "ci-route: no workflow starts for this commit: " + strings.Join(why, ", "), nil
	}
	var lines []string
	for _, r := range rec.Routes {
		switch {
		case r.State != "done" && r.State != "failed":
			return true, false, "", nil
		case r.State == "failed" || r.Result == "not-routed":
			return true, true, "", fmt.Errorf("ci-route did not start %s: %s %s", r.Workflow, r.Result, r.Detail)
		case r.Run == nil:
			return true, false, "", nil // dispatched; GitHub lists the run some seconds late
		case r.Run.Status != "completed":
			return true, false, "", nil
		case r.Run.Conclusion != "success":
			return true, true, "", fmt.Errorf("GitHub run of %s ended %s: %s", r.Workflow, r.Run.Conclusion, r.Run.URL)
		}
		lines = append(lines, fmt.Sprintf("%s success %s", r.Workflow, r.Run.URL))
	}
	return true, true, strings.Join(lines, "\n"), nil
}

// ciRouteWatch follows ci-route's record of a commit until its GitHub runs
// finish. handled is false when ci-route does not build this repo yet (not
// listed, or still a dry run beside the relays), so the caller watches
// Woodpecker instead.
func ciRouteWatch(repo, sha string, policy ciWaitPolicy) (handled bool, err error) {
	rec, err := ciRouteLookup(repo, sha)
	if err != nil || !rec.Listed || rec.DryRun {
		return false, nil
	}
	start := time.Now()
	seen, last := false, ""
	for {
		s, done, summary, verr := ciRouteVerdict(rec)
		seen = seen || s
		state := describeCIRoute(rec)
		if state != last {
			fmt.Fprintf(os.Stderr, "homelab: ci-route: %s\n", state)
			last = state
		}
		if done {
			if summary != "" {
				fmt.Println(summary)
			}
			return true, verr
		}
		switch policy.decide(seen, time.Since(start)) {
		case ciGiveUpNoPipeline:
			return true, fmt.Errorf("%w: ci-route has no record of %s after %s; Forgejo may not have delivered the push, and ci-route's backstop builds it within 20 minutes", errNoCIPipeline, short(sha), policy.appearGrace)
		case ciGiveUpTimeout:
			return true, fmt.Errorf("gave up after the requested --timeout %s; the build of %s was still running, not failing", policy.runTimeout, short(sha))
		}
		time.Sleep(15 * time.Second)
		if next, lerr := ciRouteLookup(repo, sha); lerr == nil {
			rec = next
		}
	}
}

func describeCIRoute(rec ciRouteRecord) string {
	if len(rec.Routes) == 0 {
		if len(rec.Pushes) == 0 {
			return "waiting for the push"
		}
		return "reading the push"
	}
	var parts []string
	for _, r := range rec.Routes {
		s := r.Workflow + " " + r.State
		if r.Result != "" {
			s += " " + r.Result
		}
		if r.Run != nil {
			s += " run " + r.Run.Status
		}
		parts = append(parts, s)
	}
	return strings.Join(parts, "; ")
}

// forgejoRepoName is the Forgejo owner/name a --repo flag or the cwd remote names.
func forgejoRepoName(repoFlag string) (string, error) {
	var owner, name string
	var err error
	if repoFlag != "" {
		owner, name, err = parseRepoFlag(repoFlag)
	} else {
		owner, name, err = repoOwnerName()
	}
	if err != nil {
		return "", err
	}
	return owner + "/" + name, nil
}
