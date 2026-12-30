package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"time"
)

// Woodpecker is reached at ci.viktorbarzin.me but routed via the internal Traefik
// LB (mirrors the proven `curl --resolve ci.viktorbarzin.me:443:10.0.20.203`):
// we dial the LB IP while keeping SNI/Host = the hostname so the cert verifies.
const (
	wpHost = "ci.viktorbarzin.me"
	wpLBIP = "10.0.20.203"
)

type wpClient struct {
	base  string
	token string
	http  *http.Client
	retry time.Duration // pause between transient retries; 0 = 2s
}

// wpToken reads WOODPECKER_TOKEN, else the canonical Vault path.
func wpToken() string {
	if t := firstEnv("WOODPECKER_TOKEN", "WP_TOKEN"); t != "" {
		return t
	}
	ensureVaultAddr() // a non-login shell (Pi, agent subprocesses) has no VAULT_ADDR
	out, err := exec.Command("vault", "kv", "get", "-field=woodpecker_api_token", "secret/ci/global").Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func newWPClient() (*wpClient, error) {
	return newWPClientFor(wpToken())
}

// newWPClientFor builds a client for an explicit token.
func newWPClientFor(tok string) (*wpClient, error) {
	if tok == "" {
		return nil, fmt.Errorf("no woodpecker token — set WOODPECKER_TOKEN or `vault login` (reads secret/ci/global)")
	}
	ip := firstEnv("HOMELAB_WP_IP")
	if ip == "" {
		ip = wpLBIP
	}
	dialer := &net.Dialer{Timeout: 8 * time.Second}
	tr := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if strings.HasPrefix(addr, wpHost+":") {
				addr = ip + addr[strings.LastIndex(addr, ":"):]
			}
			return dialer.DialContext(ctx, network, addr)
		},
		TLSClientConfig: trustTLSConfig(),
	}
	return &wpClient{base: "https://" + wpHost, token: tok, http: &http.Client{Timeout: 20 * time.Second, Transport: tr}}, nil
}

// wpHTTPError is a definitive (4xx) answer from Woodpecker. It is returned at
// once, never retried: a 404 on /api/repos/lookup means "no repo by that name",
// and retrying it (once logged as "empty/5xx, retrying") hid that for
// infra#285, where the CLI asked for viktor/tv and Woodpecker only knows
// ViktorBarzin/tv.
type wpHTTPError struct {
	Path   string
	Status int
	Body   string
}

func (e *wpHTTPError) Error() string {
	if e.Body == "" {
		return fmt.Sprintf("woodpecker GET %s -> %d", e.Path, e.Status)
	}
	return fmt.Sprintf("woodpecker GET %s -> %d: %s", e.Path, e.Status, e.Body)
}

func isWPNotFound(err error) bool {
	var he *wpHTTPError
	return errors.As(err, &he) && he.Status == http.StatusNotFound
}

// getJSON GETs path into v, retrying only the transient failures the Woodpecker
// API intermittently gives under load: transport errors, 5xx, and an empty body
// on a 2xx. Any 4xx is definitive and returns at once as a *wpHTTPError.
func (c *wpClient) getJSON(path string, v interface{}) error {
	var lastErr error
	for attempt := 0; attempt < 5; attempt++ {
		if attempt > 0 {
			time.Sleep(c.retryDelay())
		}
		req, _ := http.NewRequest("GET", c.base+path, nil)
		req.Header.Set("Authorization", "Bearer "+c.token)
		resp, err := c.http.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		trimmed := strings.TrimSpace(string(body))
		if resp.StatusCode >= 500 {
			lastErr = fmt.Errorf("woodpecker GET %s -> %d (5xx, retried %d times)", path, resp.StatusCode, attempt+1)
			continue
		}
		if resp.StatusCode >= 300 {
			return &wpHTTPError{Path: path, Status: resp.StatusCode, Body: trimmed}
		}
		if trimmed == "" {
			lastErr = fmt.Errorf("woodpecker GET %s -> %d with an empty body (retried %d times)", path, resp.StatusCode, attempt+1)
			continue
		}
		return json.Unmarshal(body, v)
	}
	return lastErr
}

func (c *wpClient) retryDelay() time.Duration {
	if c.retry > 0 {
		return c.retry
	}
	return 2 * time.Second
}

type wpPipeline struct {
	Number  int    `json:"number"`
	Status  string `json:"status"`
	Event   string `json:"event"`
	Commit  string `json:"commit"`
	Message string `json:"message"`
	Branch  string `json:"branch"`
	// Cron is the cron's name on a cron pipeline; Variables are a manual
	// pipeline's (PIPELINE picks the workflow).
	Cron      string            `json:"cron"`
	Variables map[string]string `json:"variables"`
	Created   int64             `json:"created"` // unix seconds
}

func (c *wpClient) recentPipelines(repoID, n int) ([]wpPipeline, error) {
	var ps []wpPipeline
	err := c.getJSON(fmt.Sprintf("/api/repos/%d/pipelines?per_page=%d", repoID, n), &ps)
	return ps, err
}

// findPipeline returns the pipeline for commit (prefix match), or the latest when
// commit is empty.
func (c *wpClient) findPipeline(repoID int, commit string) (wpPipeline, error) {
	ps, err := c.recentPipelines(repoID, 25)
	if err != nil {
		return wpPipeline{}, err
	}
	if len(ps) == 0 {
		return wpPipeline{}, fmt.Errorf("%w for repo %d", errNoPipelineYet, repoID)
	}
	return pickPipeline(ps, commit)
}

// newestPipeline returns the highest-numbered pipeline. Do NOT substitute
// ps[0]: the API's list order is not reliably newest-first when pipelines run
// concurrently, and on 2026-08-31 that made `ci watch --repo infra` report
// #1324 (another session's FAILING build) while #1330 already existed. A
// confident status report about somebody else's pipeline is worse than an error.
func newestPipeline(ps []wpPipeline) wpPipeline {
	var best wpPipeline
	for _, p := range ps {
		if p.Number > best.Number {
			best = p
		}
	}
	return best
}

// pickPipeline resolves which pipeline a status/watch call means: the one for
// the named commit when there is one, else the newest. A named commit always
// wins over recency — asking about a commit and being told about a newer
// unrelated build is the same class of wrong answer.
func pickPipeline(ps []wpPipeline, commit string) (wpPipeline, error) {
	if commit == "" {
		return newestPipeline(ps), nil
	}
	for _, p := range ps {
		if strings.HasPrefix(p.Commit, commit) {
			return p, nil
		}
	}
	return wpPipeline{}, fmt.Errorf("%w for commit %s in the last %d", errNoPipelineYet, commit[:min(8, len(commit))], len(ps))
}

// githubMirrorOwner is the GitHub account every Forgejo viktor/* repo is
// push-mirrored to. Repos whose builds run on GitHub Actions (ADR-0002) are
// registered in Woodpecker on the GitHub forge under this owner only, so the
// Forgejo name a clone's origin gives (viktor/tv) has no Woodpecker repo.
const githubMirrorOwner = "ViktorBarzin"

// repoID resolves the numeric Woodpecker repo id. repoFlag, when non-empty,
// names a repo other than the cwd one.
func (c *wpClient) repoID(repoFlag ...string) (int, error) {
	var owner, repo string
	var err error
	if len(repoFlag) > 0 && repoFlag[0] != "" {
		owner, repo, err = parseRepoFlag(repoFlag[0])
	} else {
		owner, repo, err = repoOwnerName()
	}
	if err != nil {
		return 0, err
	}
	id, used, err := c.lookupRepo(owner, repo)
	if err != nil {
		return 0, err
	}
	if used != owner+"/"+repo {
		fmt.Fprintf(os.Stderr, "homelab: Woodpecker has no %s/%s; using its GitHub-mirror registration %s (repo %d)\n", owner, repo, used, id)
	}
	return id, nil
}

// lookupRepo finds owner/repo in Woodpecker, falling back from a Forgejo
// viktor/<name> to the GitHub mirror ViktorBarzin/<name> when the first is not
// registered. It returns the id and the full name that answered. A name
// neither registration knows fails at once, naming every lookup it tried.
func (c *wpClient) lookupRepo(owner, repo string) (int, string, error) {
	candidates := []string{owner + "/" + repo}
	if strings.EqualFold(owner, defaultRepoOwner) {
		candidates = append(candidates, githubMirrorOwner+"/"+repo)
	}
	for _, full := range candidates {
		var r struct {
			ID int `json:"id"`
		}
		err := c.getJSON("/api/repos/lookup/"+full, &r)
		if isWPNotFound(err) {
			continue
		}
		if err != nil {
			return 0, "", err
		}
		if r.ID == 0 {
			continue
		}
		return r.ID, full, nil
	}
	return 0, "", fmt.Errorf("%w %s (lookup -> 404); pass --repo <owner/name> if it is registered under another name, or the repo may build only on GitHub Actions (gh run list --repo %s/%s)",
		errWPNoRepo, strings.Join(candidates, " or "), githubMirrorOwner, repo)
}

// errWPNoRepo means Woodpecker does not know the repo at all, so no pipeline
// of it will ever run.
var errWPNoRepo = errors.New("woodpecker has no repo")

// repoOwnerName derives <owner>/<repo> from the cwd git remote.
// defaultRepoOwner is the Forgejo owner every first-party repo here sits under,
// so `--repo infra` can mean what people obviously intend.
const defaultRepoOwner = "viktor"

// parseRepoFlag reads a --repo value: "owner/name", a bare "name" (owner
// defaulted), or a pasted repo URL. It exists so `ci status`/`ci watch` can
// address a repo other than the one you are standing in — the study counted 37
// turns hand-rolling the Woodpecker API for exactly that, 26 of them against
// infra, because the verb had no way to say which repo.
func parseRepoFlag(v string) (string, string, error) {
	v = strings.TrimSpace(v)
	bad := fmt.Errorf("bad --repo %q: use owner/name, a bare name, or a repo URL", v)
	if v == "" {
		return "", "", bad
	}
	if strings.Contains(v, "://") {
		return parseOwnerRepo(v)
	}
	v = strings.TrimSuffix(v, ".git")
	parts := strings.Split(v, "/")
	switch len(parts) {
	case 1:
		if parts[0] == "" {
			return "", "", bad
		}
		return defaultRepoOwner, parts[0], nil
	case 2:
		if parts[0] == "" || parts[1] == "" {
			return "", "", bad
		}
		return parts[0], parts[1], nil
	default:
		return "", "", bad
	}
}

func repoOwnerName() (string, string, error) {
	cwd, _ := os.Getwd()
	root, err := gitRepoRoot(cwd)
	if err != nil {
		return "", "", fmt.Errorf("not in a git repository: %w", err)
	}
	remote := preferRemote(remotesOrEmpty(root))
	url, err := gitOutput(root, "remote", "get-url", remote)
	if err != nil {
		return "", "", err
	}
	return parseOwnerRepo(url)
}

// parseOwnerRepo extracts owner/repo from an https or ssh git remote URL.
func parseOwnerRepo(url string) (string, string, error) {
	u := strings.TrimSuffix(strings.TrimSpace(url), ".git")
	u = strings.TrimSuffix(u, "/")
	if i := strings.Index(u, "://"); i >= 0 {
		u = u[i+3:]
	}
	u = strings.ReplaceAll(u, ":", "/") // git@host:owner/repo -> git@host/owner/repo
	parts := strings.Split(u, "/")
	if len(parts) < 2 || parts[len(parts)-1] == "" || parts[len(parts)-2] == "" {
		return "", "", fmt.Errorf("cannot parse owner/repo from remote %q", url)
	}
	return parts[len(parts)-2], parts[len(parts)-1], nil
}

func isTerminalStatus(s string) bool {
	switch s {
	case "success", "failure", "error", "killed", "declined", "blocked":
		return true
	}
	return false
}

func isFailureStatus(s string) bool {
	return s == "failure" || s == "error" || s == "killed" || s == "declined"
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}
