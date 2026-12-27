package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// The TypeScript server half of `homelab deploy tv`. tv's server-image.yml
// builds ghcr.io/viktorbarzin/tv-server:<sha8> of master's tip when this
// command asks for it through infra's ci-route (since 2026-12-27; before,
// every push that changed server/, contract/ or web/ built one, 115 images
// for 37 releases in December). The five Deployments run the tag
// ts_image_tag names in infra stacks/tv/typescript.tf, so a release is an
// infra change. The command starts the build when the target's build has no
// image yet, waits for the image, lands a commit that moves ts_image_tag,
// lets infra CI apply it (it applies every stack a push to master changes),
// and waits until every Deployment runs the new tag and is ready.
//
// Images are compared by what they are built from, not by commit: a tv
// commit that changed only docs has no image of its own, and it runs the
// image of the newest commit before it with the same server/, contract/ and
// web/ files. That is the target's build; any of its commits with an image
// on ghcr can be released for it.

// serverFacts is what the plan knows about the TypeScript server.
type serverFacts struct {
	Explicit   bool   // --sha named the target
	Live       string // ts_image_tag on infra master
	LiveKnown  bool   // Live is a commit in tv's history
	LiveBehind bool   // Live is an ancestor of the target, or the target itself
	LiveAhead  bool   // the target is an ancestor of Live
	SameBuild  bool   // no server path differs between Live and the target
	Image      string // the newest commit of the target's build with an image on ghcr; "" = none yet
	TipInBuild bool   // master's tip has the target's server files, so a build of the tip is the target's build
}

func decideServer(f serverFacts) releaseDecision {
	if !f.LiveKnown {
		return releaseDecision{actionRefuse, fmt.Sprintf("ts_image_tag %s is not a commit on tv's master, so a newer one cannot be told from an older one", f.Live)}
	}
	if f.SameBuild {
		return releaseDecision{actionSkipLive, fmt.Sprintf("tv-server:%s is live and no server path changed since", f.Live)}
	}
	if f.LiveAhead {
		if f.Explicit {
			return releaseDecision{actionRefuse, fmt.Sprintf("tv-server:%s is live and newer than the target; a release never goes back. Revert the change on tv master instead", f.Live)}
		}
		return releaseDecision{actionSkipNewer, fmt.Sprintf("tv-server:%s is live and newer than the target", f.Live)}
	}
	if !f.LiveBehind {
		return releaseDecision{actionRefuse, fmt.Sprintf("tv-server:%s is live, and it is neither an ancestor nor a descendant of the target", f.Live)}
	}
	if f.Image == "" {
		if !f.TipInBuild {
			return releaseDecision{actionRefuse, fmt.Sprintf("server paths changed since %s and this build has no image on ghcr; server-image.yml builds only master's tip, whose server files differ. Release master's tip instead", f.Live)}
		}
		return releaseDecision{actionAwaitImage, fmt.Sprintf("server paths changed since %s; no image of this build on ghcr yet, so server-image.yml builds master's tip", f.Live)}
	}
	return releaseDecision{actionRelease, fmt.Sprintf("ts_image_tag %s -> %s", f.Live, short8(f.Image))}
}

func short8(sha string) string {
	if len(sha) > 8 {
		return sha[:8]
	}
	return sha
}

// changesServer says whether changed paths make a new server image.
func (s releaseSpec) changesServer(paths []string) bool {
	for _, p := range paths {
		if matchesAny(s.ServerPaths, p) && !strings.HasSuffix(p, ".md") {
			return true
		}
	}
	return false
}

// newestWithImage returns the first of commits (newest first) whose short
// sha is a tag in tags.
func newestWithImage(commits []string, tags map[string]bool) string {
	for _, c := range commits {
		if tags[short8(c)] {
			return c
		}
	}
	return ""
}

// tsImageTag matches the default of variable "ts_image_tag" in typescript.tf.
var tsImageTag = regexp.MustCompile(`(variable "ts_image_tag" \{\s*\n\s*type\s*=\s*string\s*\n\s*default\s*=\s*")([0-9a-f]{8,40})(")`)

func parseTSImageTag(tf string) (string, error) {
	m := tsImageTag.FindStringSubmatch(tf)
	if m == nil {
		return "", fmt.Errorf(`no variable "ts_image_tag" with a type and a hex default`)
	}
	return m[2], nil
}

func setTSImageTag(tf, tag string) (string, error) {
	if !regexp.MustCompile(`^[0-9a-f]{8}$`).MatchString(tag) {
		return "", fmt.Errorf("tag %q is not 8 hex characters", tag)
	}
	if _, err := parseTSImageTag(tf); err != nil {
		return "", err
	}
	return tsImageTag.ReplaceAllString(tf, "${1}"+tag+"${3}"), nil
}

// serverCommitMessage is the infra commit that moves ts_image_tag. The body
// lists the tv commits that changed what the image is built from, so the
// infra log says what each release carried.
func serverCommitMessage(from, to, target string, changes []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "Release the TypeScript tv server at %s\n\n", to)
	fmt.Fprintf(&b, "homelab deploy tv moves ts_image_tag from %s to %s, the newest\n", from, to)
	fmt.Fprintf(&b, "tv-server image for tv master %s. A Run now applies stacks/tv.\n", short8(target))
	if len(changes) > 0 {
		b.WriteString("\nThe tv commits since the last release that changed server/,\ncontract/ or web/:\n\n")
		const max = 30
		for i, c := range changes {
			if i == max {
				fmt.Fprintf(&b, "- and %d more\n", len(changes)-max)
				break
			}
			fmt.Fprintf(&b, "- %s\n", c)
		}
	}
	return b.String()
}

// infraRepo is a shallow, blob-less clone of infra with no checkout: a
// commit is made with plumbing, so no git-crypt file is ever checked out.
type infraRepo struct {
	dir string
	url string
}

func (i *infraRepo) run(env []string, args ...string) (string, string, error) {
	cmd := exec.Command("git", append([]string{"-C", i.dir}, args...)...)
	cmd.Env = append(append(os.Environ(), "GIT_TERMINAL_PROMPT=0"), env...)
	var stdout, stderr strings.Builder
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	if err != nil {
		err = fmt.Errorf("git %s: %v %s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return strings.TrimSpace(stdout.String()), stderr.String(), err
}

func cloneInfra(url, dir string) (*infraRepo, error) {
	cmd := exec.Command("git", "clone", "--quiet", "--depth", "1", "--filter=blob:none", "--no-checkout", url, dir)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	if out, err := cmd.CombinedOutput(); err != nil {
		return nil, fmt.Errorf("git clone %s: %v %s", url, err, strings.TrimSpace(string(out)))
	}
	return &infraRepo{dir: dir, url: url}, nil
}

func (i *infraRepo) fetch() error {
	_, _, err := i.run(nil, "fetch", "--quiet", "--depth", "1", "origin", "+refs/heads/master:refs/remotes/origin/master")
	return err
}

func (i *infraRepo) file(path string) (string, error) {
	cmd := exec.Command("git", "-C", i.dir, "show", "origin/master:"+path)
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("reading %s on infra master: %w", path, err)
	}
	return string(out), nil
}

// commitFile writes a commit on origin/master that changes path to content.
func (i *infraRepo) commitFile(path, content, message string) (string, error) {
	blobFile := filepath.Join(i.dir, ".git", "homelab-release-blob")
	if err := os.WriteFile(blobFile, []byte(content), 0o644); err != nil {
		return "", err
	}
	blob, _, err := i.run(nil, "hash-object", "-w", blobFile)
	if err != nil {
		return "", err
	}
	index := []string{"GIT_INDEX_FILE=" + filepath.Join(i.dir, ".git", "homelab-release-index")}
	if _, _, err := i.run(index, "read-tree", "origin/master"); err != nil {
		return "", err
	}
	if _, _, err := i.run(index, "update-index", "--cacheinfo", "100644,"+blob+","+path); err != nil {
		return "", err
	}
	tree, _, err := i.run(index, "write-tree", "--missing-ok")
	if err != nil {
		return "", err
	}
	msgFile := filepath.Join(i.dir, ".git", "homelab-release-message")
	if err := os.WriteFile(msgFile, []byte(message), 0o644); err != nil {
		return "", err
	}
	commit, _, err := i.run(nil, "commit-tree", tree, "-p", "origin/master", "-F", msgFile)
	return commit, err
}

var errInfraMoved = errors.New("infra master moved")

func (i *infraRepo) push(commit string) error {
	_, stderr, err := i.run(nil, "push", "--quiet", "origin", commit+":refs/heads/master")
	if err != nil && isNonFastForward(stderr) {
		return errInfraMoved
	}
	return err
}

// landTagBump lands one commit on infra master that moves ts_image_tag in
// file from `from` to `to`. When master moves under it, it fetches and makes
// the commit again, up to three times. When the tag on master is no longer
// `from`, someone else released, and it stops without pushing.
func landTagBump(infra *infraRepo, file, from, to, message string, out io.Writer) (string, error) {
	for try := 1; try <= 3; try++ {
		if try > 1 {
			fmt.Fprintln(out, "homelab: infra master moved; fetching it and making the commit again")
			if err := infra.fetch(); err != nil {
				return "", err
			}
		}
		text, err := infra.file(file)
		if err != nil {
			return "", err
		}
		now, err := parseTSImageTag(text)
		if err != nil {
			return "", fmt.Errorf("%s on infra master: %w", file, err)
		}
		if now != from {
			return "", fmt.Errorf("ts_image_tag on infra master is %s now, not %s as planned; someone else released. Run homelab deploy tv again", now, from)
		}
		updated, err := setTSImageTag(text, to)
		if err != nil {
			return "", err
		}
		commit, err := infra.commitFile(file, updated, message)
		if err != nil {
			return "", err
		}
		err = infra.push(commit)
		if err == nil {
			return commit, nil
		}
		if !errors.Is(err, errInfraMoved) {
			return "", err
		}
	}
	return "", fmt.Errorf("infra master kept moving through 3 tries; nothing landed. Run homelab deploy tv again")
}

// infraRemote is the URL to clone and push infra with: the caller's own
// clone's remote when they have one, so the push uses their credentials.
func (s releaseSpec) infraRemote() string {
	home, err := os.UserHomeDir()
	if err == nil {
		for _, rel := range s.InfraLocalClones {
			dir := filepath.Join(home, rel)
			if _, err := os.Stat(filepath.Join(dir, s.InfraTagFile)); err != nil {
				continue
			}
			if name := preferRemote(remotesOrEmpty(dir)); name != "" {
				if u, err := exec.Command("git", "-C", dir, "remote", "get-url", name).Output(); err == nil {
					return strings.TrimSpace(string(u))
				}
			}
		}
	}
	return s.InfraURL
}

// tags lists every tag of image (ghcr pages the list).
func (r *registryClient) tags(image string) (map[string]bool, error) {
	repo := repoPath(image)
	tok, err := r.bearer(repo)
	if err != nil {
		return nil, err
	}
	out := map[string]bool{}
	next := "/v2/" + repo + "/tags/list?n=1000"
	for page := 0; next != "" && page < 50; page++ {
		req, _ := http.NewRequest("GET", r.base+next, nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		resp, err := r.http.Do(req)
		if err != nil {
			return nil, err
		}
		var v struct {
			Tags []string `json:"tags"`
		}
		err = json.NewDecoder(resp.Body).Decode(&v)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return nil, fmt.Errorf("registry GET %s tags -> HTTP %d", image, resp.StatusCode)
		}
		if err != nil {
			return nil, fmt.Errorf("registry %s tags: %w", image, err)
		}
		for _, t := range v.Tags {
			out[t] = true
		}
		next = nextLink(resp.Header.Get("Link"))
	}
	return out, nil
}

// nextLink reads `</v2/...>; rel="next"` from a Link header.
func nextLink(h string) string {
	if !strings.Contains(h, `rel="next"`) {
		return ""
	}
	start, end := strings.Index(h, "<"), strings.Index(h, ">")
	if start < 0 || end <= start {
		return ""
	}
	return h[start+1 : end]
}

func (r *releaseRun) isAncestor(a, b string) bool {
	_, err := r.git("merge-base", "--is-ancestor", a, b)
	return err == nil
}

func (r *releaseRun) changedBetween(a, b string) ([]string, error) {
	out, err := r.git("diff", "--name-only", a, b)
	if err != nil || out == "" {
		return nil, err
	}
	return strings.Split(out, "\n"), nil
}

// serverBuildCommits lists the commits after live, newest first, that have
// the target's server files: the ones whose image is the target's build.
func (r *releaseRun) serverBuildCommits(live string) ([]string, error) {
	out, err := r.git("rev-list", "--topo-order", "--max-count=500", r.target, "^"+live)
	if err != nil || out == "" {
		return nil, err
	}
	var same []string
	for _, c := range strings.Split(out, "\n") {
		paths, err := r.changedBetween(c, r.target)
		if err != nil {
			return nil, err
		}
		if !r.spec.changesServer(paths) {
			same = append(same, c)
		}
	}
	return same, nil
}

func (r *releaseRun) planServer() error {
	infra, err := cloneInfra(r.spec.infraRemote(), filepath.Join(r.work, "infra"))
	if err != nil {
		return err
	}
	r.infra = infra
	text, err := infra.file(r.spec.InfraTagFile)
	if err != nil {
		return err
	}
	live, err := parseTSImageTag(text)
	if err != nil {
		return fmt.Errorf("%s on infra master: %w", r.spec.InfraTagFile, err)
	}
	r.serverLive = live
	f := serverFacts{Explicit: r.opts.SHA != "", Live: live}
	_, err = r.git("rev-parse", "--verify", "--quiet", live+"^{commit}")
	f.LiveKnown = err == nil
	if f.LiveKnown {
		f.LiveBehind = r.isAncestor(live, r.target)
		f.LiveAhead = r.isAncestor(r.target, live)
		paths, err := r.changedBetween(live, r.target)
		if err != nil {
			return err
		}
		f.SameBuild = !r.spec.changesServer(paths)
		if !f.SameBuild && f.LiveBehind {
			if r.serverBuild, err = r.serverBuildCommits(live); err != nil {
				return err
			}
			tags, err := r.reg.tags(r.spec.ServerImage)
			if err != nil {
				return err
			}
			f.Image = newestWithImage(r.serverBuild, tags)
			for _, c := range r.serverBuild {
				f.TipInBuild = f.TipInBuild || c == r.masterTip
			}
		}
	}
	r.server = decideServer(f)
	if r.server.Action.runs() && r.spec.GPUDeployment != "" {
		seat, err := gpuPreflight(r.spec.Namespace, r.spec.GPUDeployment)
		switch {
		case err != nil:
			r.say("server: could not check the GPU seat (%v); going on, and a short node leaves %s's surge pod Pending", err, r.spec.GPUDeployment)
		case seat.Action == actionRefuse:
			r.server = seat
		default:
			r.say("server: %s", seat.Reason)
		}
	}
	r.say("server %s:%s: %s (%s)", r.spec.ServerImage, live, r.server.Action, r.server.Reason)
	if r.server.Action == actionAwaitImage {
		r.say("server: starts server-image.yml through ci-route, then waits for an image of any of %s", shortSHAs(r.serverBuild))
	}
	r.serverImage = short8(f.Image)
	return nil
}

// The build may queue for the homelab runner past the minutes gate.
const serverImageWait = 45 * time.Minute

// serverRouteVars asks ci-route to start server-image.yml at master's tip, on
// GitHub's runners under the minutes gate and on the homelab's past it.
func serverRouteVars(s releaseSpec) map[string]string {
	return map[string]string{
		"PIPELINE":       "ci-route",
		"ROUTE_REPO":     s.GitHubRepo,
		"ROUTE_WORKFLOW": "server-image.yml",
		"ROUTE_REF":      "master",
		"ROUTE_FORCE":    "",
	}
}

// requestServerImage starts the image build through ci-route and returns
// once the route dispatched it. A route that finds a run already building
// master's tip dispatches nothing and succeeds too.
func (r *releaseRun) requestServerImage() error {
	n, err := r.wp.startManualPipeline(infraWoodpeckerRepo, serverRouteVars(r.spec))
	if err != nil {
		return fmt.Errorf("could not start ci-route for server-image.yml: %w", err)
	}
	r.say("asked ci-route to build %s at master's tip: infra pipeline %d", r.spec.ServerImage, n)
	p, err := r.wp.waitPipeline(infraWoodpeckerRepo, n, 8*time.Minute, r.out)
	if err != nil {
		return fmt.Errorf("ci-route pipeline %d did not finish: %w", n, err)
	}
	if p.Status != "success" {
		return fmt.Errorf("ci-route did not start server-image.yml: infra pipeline %d ended %s (https://ci.viktorbarzin.me/repos/%d/pipeline/%d)",
			n, p.Status, infraWoodpeckerRepo, n)
	}
	return nil
}

// awaitServerImage waits for an image of the target's build on ghcr.
func (r *releaseRun) awaitServerImage() error {
	deadline := time.Now().Add(serverImageWait)
	r.say("waiting up to %s for %s to push an image of %s (server-image.yml)", serverImageWait, r.spec.ServerImage, r.sha8)
	for {
		tags, err := r.reg.tags(r.spec.ServerImage)
		if err == nil {
			if c := newestWithImage(r.serverBuild, tags); c != "" {
				r.serverImage = short8(c)
				r.say("%s:%s is on ghcr", r.spec.ServerImage, r.serverImage)
				return nil
			}
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("no %s image of %s after %s (last error %v); see `gh run list -R ViktorBarzin/%s --workflow server-image.yml`",
				r.spec.ServerImage, r.sha8, serverImageWait, err, r.spec.GitHubRepo)
		}
		time.Sleep(30 * time.Second)
	}
}

const serverRolloutWait = 30 * time.Minute

func (r *releaseRun) releaseServer() error {
	if r.server.Action == actionAwaitImage {
		if err := r.requestServerImage(); err != nil {
			return err
		}
		if err := r.awaitServerImage(); err != nil {
			return err
		}
	}
	changes, _ := r.git("log", "--no-merges", "--format=%h %s", r.serverLive+".."+r.serverImage, "--",
		"server", "contract", "web", ".github/workflows/server-image.yml")
	var lines []string
	if changes != "" {
		lines = strings.Split(changes, "\n")
	}
	msg := serverCommitMessage(r.serverLive, r.serverImage, r.target, lines)

	unlock, err := acquireLandLock(landLockKey(r.infra.url), currentUser()+" homelab deploy "+r.spec.App, 60*time.Minute, 5*time.Second)
	if err != nil {
		return err
	}
	commit, err := landTagBump(r.infra, r.spec.InfraTagFile, r.serverLive, r.serverImage, msg, r.out)
	unlock()
	if err != nil {
		return err
	}
	r.say("landed infra %s: ts_image_tag %s -> %s; a Run now applies stacks/tv", short8(commit), r.serverLive, r.serverImage)
	if err := infraRunNowAndJudge(r.wp, commit, commit+"^", r.out); err != nil {
		return fmt.Errorf("%w\ninfra %s landed; the hourly Scheduled run applies it, `homelab ci run` starts another Run now, and `homelab tf apply tv` applies it by hand",
			err, short8(commit))
	}

	deadline := time.Now().Add(serverRolloutWait)
	for _, d := range r.spec.ServerDeployments {
		left := time.Until(deadline)
		if left <= 0 {
			left = time.Minute
		}
		if err := waitDeployImage(r.spec.Namespace, d, r.serverImage, left); err != nil {
			return fmt.Errorf("%w\ninfra %s is applied; `kubectl -n %s describe deploy %s` shows why the rollout stalled",
				err, short8(commit), r.spec.Namespace, d)
		}
	}
	r.say("tv-server:%s is live and ready on %s", r.serverImage, strings.Join(r.spec.ServerDeployments, ", "))
	return nil
}
