package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"
)

// ci-route (infra stacks/ci-route, docs/architecture/ci-cd.md "ci-route")
// starts a listed app repo's GitHub workflows when Forgejo reports a push. Its
// GET /routes?repo=&sha= says what it did with a commit: which workflows the
// push starts, where each route went and the GitHub run that builds it.
//
// `ci watch` follows that record when ci-route builds the repo (listed, and
// not in its dry run); otherwise it watches the Woodpecker pipeline as before.
// Its POST /route starts a workflow at a ref's tip on request: `homelab deploy
// tv` asks it for tv's android.yml and server-image.yml.

const ciRouteDefaultURL = "https://ci-route.viktorbarzin.me"

// ciRouteURL is the service's address; HOMELAB_CI_ROUTE_URL overrides it.
func ciRouteURL() string {
	if base := firstEnv("HOMELAB_CI_ROUTE_URL"); base != "" {
		return base
	}
	return ciRouteDefaultURL
}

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
	var rec ciRouteRecord
	q := url.Values{"repo": {repo}, "sha": {sha}}
	resp, err := (&http.Client{Timeout: 20 * time.Second}).Get(ciRouteURL() + "/routes?" + q.Encode())
	if err != nil {
		return rec, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return rec, fmt.Errorf("ci-route answered HTTP %d for %s %s", resp.StatusCode, repo, short(sha))
	}
	return rec, json.NewDecoder(resp.Body).Decode(&rec)
}

// ciRouteAsk is the body of POST /route.
type ciRouteAsk struct {
	Repo     string `json:"repo"`     // GitHub owner/name
	Workflow string `json:"workflow"` // a file in .github/workflows
	Ref      string `json:"ref"`      // the branch whose tip builds
	Force    string `json:"force"`    // "", "homelab", "hosted" or "hosted-only"
}

// ciRouteWait bounds POST /route. ci-route answers when the route is done,
// or after 15 minutes with the route still queued behind another of the same
// repo, workflow, ref and force.
const ciRouteWait = 16 * time.Minute

// ciRouteToken is the bearer POST /route needs: HOMELAB_CI_ROUTE_TOKEN, else
// Vault secret/ci-route/api api_token.
func ciRouteToken() (string, error) {
	if t := firstEnv("HOMELAB_CI_ROUTE_TOKEN"); t != "" {
		return t, nil
	}
	ensureVaultAddr()
	cmd := exec.Command("vault", "kv", "get", "-field=api_token", "secret/ci-route/api")
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if t := strings.TrimSpace(string(out)); err == nil && t != "" {
		return t, nil
	}
	msg, _, _ := strings.Cut(strings.TrimSpace(stderr.String()), "\n")
	return "", fmt.Errorf("cannot read Vault secret/ci-route/api api_token (%s); run `vault login -method=oidc`, or ask an admin for read on it", msg)
}

// ciRouteRequest asks ci-route to start a workflow at the ref's tip and
// returns its route once ci-route has routed it. err is set when no build
// started; it carries the route's result and ci-route's detail.
func ciRouteRequest(ask ciRouteAsk) (ciRouteRoute, error) {
	var rt ciRouteRoute
	token, err := ciRouteToken()
	if err != nil {
		return rt, err
	}
	body, err := json.Marshal(ask)
	if err != nil {
		return rt, err
	}
	req, err := http.NewRequest(http.MethodPost, ciRouteURL()+"/route", bytes.NewReader(body))
	if err != nil {
		return rt, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := (&http.Client{Timeout: ciRouteWait}).Do(req)
	if err != nil {
		return rt, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 300))
		return rt, fmt.Errorf("ci-route answered HTTP %d to POST /route for %s: %s", resp.StatusCode, ask.Workflow, strings.TrimSpace(string(msg)))
	}
	if err := json.NewDecoder(resp.Body).Decode(&rt); err != nil {
		return rt, fmt.Errorf("ci-route's answer to POST /route for %s: %w", ask.Workflow, err)
	}
	switch rt.Result {
	case "hosted", "homelab", "already-building":
		return rt, nil
	}
	return rt, fmt.Errorf("ci-route did not start %s: %s", ask.Workflow, rt.outcome())
}

// outcome is a route's result for a person: the result, or the state while
// it has none, then ci-route's detail and the GitHub run once known.
func (r ciRouteRoute) outcome() string {
	s := r.Result
	if s == "" {
		s = r.State
	}
	if r.Detail != "" {
		s += ": " + r.Detail
	}
	if r.Run != nil && r.Run.URL != "" {
		s += " " + r.Run.URL
	}
	return s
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

// ciRoutePoll is the pause between two reads of ci-route's record.
var ciRoutePoll = 15 * time.Second

// ciRouteWatch follows ci-route's record of a commit until its GitHub runs
// finish. handled is false when ci-route does not build this repo yet (not
// listed, or ci-route is in its dry run), so the caller watches Woodpecker
// instead.
func ciRouteWatch(repo, sha string, policy ciWaitPolicy) (handled bool, err error) {
	rec, err := ciRouteLookup(repo, sha)
	if err != nil || !rec.Listed || rec.DryRun {
		return false, nil
	}
	start := time.Now()
	seen, last := false, ""
	failed := 0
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
			return true, fmt.Errorf("%w: gave up after the requested --timeout %s; the build of %s was still running, not failing", errCIStillRunning, policy.runTimeout, short(sha))
		}
		time.Sleep(ciRoutePoll)
		next, lerr := ciRouteLookup(repo, sha)
		if lerr != nil {
			// Unbounded, this loop never ended once ci-route stopped answering.
			failed++
			fmt.Fprintf(os.Stderr, "homelab: ci-route did not answer (%d of %d): %v\n", failed, ciMaxFailedPolls, lerr)
			if failed >= ciMaxFailedPolls {
				return true, fmt.Errorf("%w: ci-route did not answer %d polls in a row, last: %v; the build of %s may still be running, not failing",
					errCIUnreachable, failed, lerr, short(sha))
			}
			continue
		}
		failed = 0
		rec = next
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
