package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// The variable block as stacks/tv/typescript.tf writes it.
const typescriptTF = `# Terraform owns the image tag (ts_image_tag).

variable "ts_image_tag" {
  type    = string
  default = "30bdc65c"
  validation {
    condition     = can(regex("^[0-9a-f]{8,40}$", var.ts_image_tag))
    error_message = "ts_image_tag must be a tv commit."
  }
}

variable "other" {
  type    = string
  default = "30bdc65c"
}
`

func TestServerTagIsReadAndMovedInTheVariableBlockOnly(t *testing.T) {
	tag, err := parseTSImageTag(typescriptTF)
	if err != nil || tag != "30bdc65c" {
		t.Fatalf("parseTSImageTag = %q, %v", tag, err)
	}
	moved, err := setTSImageTag(typescriptTF, "c0e3e26f")
	if err != nil {
		t.Fatal(err)
	}
	want := strings.Replace(typescriptTF, `default = "30bdc65c"`, `default = "c0e3e26f"`, 1)
	if moved != want {
		t.Errorf("setTSImageTag changed more than the ts_image_tag default:\n%s", moved)
	}
	if _, err := setTSImageTag(typescriptTF, "latest"); err == nil {
		t.Errorf("a tag that is not 8 hex characters was accepted")
	}
	if _, err := parseTSImageTag(`variable "other" {}`); err == nil {
		t.Errorf("a file without ts_image_tag parsed")
	}
}

func TestServerPathsFollowTheServerImageFilter(t *testing.T) {
	spec := tvRelease()
	cases := []struct {
		paths []string
		want  bool
	}{
		{[]string{"server/packages/data/schema.sql"}, true},
		{[]string{"contract/proto/tv/v1/channel.proto"}, true},
		{[]string{"web/src/main.tsx"}, true},
		{[]string{".github/workflows/server-image.yml"}, true},
		{[]string{"server/README.md", "docs/adr/x.md"}, false},
		{[]string{"android/app/build.gradle.kts", "AGENTS.md"}, false},
		{nil, false},
	}
	for _, c := range cases {
		if got := spec.changesServer(c.paths); got != c.want {
			t.Errorf("changesServer(%v) = %v, want %v", c.paths, got, c.want)
		}
	}
}

func TestServerDecision(t *testing.T) {
	behind := serverFacts{Live: "aaaaaaaa", LiveKnown: true, LiveBehind: true, TipInBuild: true}
	cases := []struct {
		name string
		f    serverFacts
		want releaseAction
	}{
		{"an image of the target's build is on ghcr", with(behind, func(f *serverFacts) { f.Image = "bbbbbbbbcc" }), actionRelease},
		{"no image yet: master's tip builds it", behind, actionAwaitImage},
		{"no image of an older target, and master's tip is another build", with(behind, func(f *serverFacts) { f.TipInBuild = false }), actionRefuse},
		{"no server path changed", with(behind, func(f *serverFacts) { f.SameBuild = true }), actionSkipLive},
		{"live is newer than master's tip", serverFacts{Live: "a", LiveKnown: true, LiveAhead: true}, actionSkipNewer},
		{"--sha older than live", serverFacts{Live: "a", LiveKnown: true, LiveAhead: true, Explicit: true}, actionRefuse},
		{"live is not on tv master", serverFacts{Live: "a"}, actionRefuse},
		{"live and target diverged", serverFacts{Live: "a", LiveKnown: true}, actionRefuse},
	}
	for _, c := range cases {
		d := decideServer(c.f)
		if d.Action != c.want || d.Reason == "" {
			t.Errorf("%s: %v (%s), want %v", c.name, d.Action, d.Reason, c.want)
		}
	}
	if d := decideServer(with(behind, func(f *serverFacts) { f.Image = "bbbbbbbbcc" })); !strings.Contains(d.Reason, "aaaaaaaa -> bbbbbbbb") {
		t.Errorf("a release names the tag move: %q", d.Reason)
	}
}

func with(f serverFacts, change func(*serverFacts)) serverFacts {
	change(&f)
	return f
}

func TestServerImageIsTheNewestCommitOfTheBuildOnGhcr(t *testing.T) {
	commits := []string{"11111111aaaa", "22222222bbbb", "33333333cccc"}
	tags := map[string]bool{"latest": true, "22222222": true, "33333333": true}
	if got := newestWithImage(commits, tags); got != "22222222bbbb" {
		t.Errorf("newestWithImage = %q", got)
	}
	if got := newestWithImage(commits, map[string]bool{}); got != "" {
		t.Errorf("newestWithImage with no tags = %q", got)
	}
}

func TestServerCommitMessageSaysWhatTheReleaseCarries(t *testing.T) {
	msg := serverCommitMessage("30bdc65c", "c0e3e26f", "d1e2f3a4b5", []string{"c0e3e26f Apply schema.sql at start-up"})
	for _, want := range []string{"Release the TypeScript tv server at c0e3e26f\n\n", "from 30bdc65c to c0e3e26f",
		"tv master d1e2f3a4", "- c0e3e26f Apply schema.sql at start-up"} {
		if !strings.Contains(msg, want) {
			t.Errorf("message lacks %q:\n%s", want, msg)
		}
	}
	many := make([]string, 40)
	for i := range many {
		many[i] = "x"
	}
	if msg := serverCommitMessage("a", "b", "c", many); !strings.Contains(msg, "- and 10 more") {
		t.Errorf("a long list is cut at 30:\n%s", msg)
	}
}

func TestNextLinkReadsTheRegistryPager(t *testing.T) {
	if got := nextLink(`</v2/viktorbarzin/tv-server/tags/list?last=ea37473c&n=5>; rel="next"`); got != "/v2/viktorbarzin/tv-server/tags/list?last=ea37473c&n=5" {
		t.Errorf("nextLink = %q", got)
	}
	if got := nextLink(""); got != "" {
		t.Errorf("nextLink of no header = %q", got)
	}
}

// infraRig is a bare "infra" remote holding stacks/tv/typescript.tf, and a
// working clone standing in for another person who lands on it.
type infraRig struct {
	remote, other string
}

func writeAllT(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	writeT(t, path, body)
}

func newInfraRig(t *testing.T) infraRig {
	t.Helper()
	root := t.TempDir()
	rig := infraRig{remote: filepath.Join(root, "infra.git"), other: filepath.Join(root, "other")}
	gitT(t, root, "init", "--quiet", "--bare", "--initial-branch=master", rig.remote)
	gitT(t, root, "clone", "--quiet", rig.remote, rig.other)
	gitT(t, rig.other, "config", "user.email", "other@example.com")
	gitT(t, rig.other, "config", "user.name", "Other")
	writeAllT(t, filepath.Join(rig.other, "stacks/tv/typescript.tf"), typescriptTF)
	writeT(t, filepath.Join(rig.other, "README.md"), "infra\n")
	gitT(t, rig.other, "add", ".")
	gitT(t, rig.other, "commit", "--quiet", "-m", "start")
	gitT(t, rig.other, "push", "--quiet", "origin", "master")
	return rig
}

func (rig infraRig) clone(t *testing.T) *infraRepo {
	t.Helper()
	infra, err := cloneInfra("file://"+rig.remote, filepath.Join(t.TempDir(), "infra"))
	if err != nil {
		t.Fatal(err)
	}
	gitT(t, infra.dir, "config", "user.email", "me@example.com")
	gitT(t, infra.dir, "config", "user.name", "Me")
	return infra
}

func (rig infraRig) theirsLands(t *testing.T, file, body string) {
	t.Helper()
	gitT(t, rig.other, "pull", "--quiet", "--ff-only")
	writeT(t, filepath.Join(rig.other, file), body)
	gitT(t, rig.other, "add", ".")
	gitT(t, rig.other, "commit", "--quiet", "-m", "theirs")
	gitT(t, rig.other, "push", "--quiet", "origin", "master")
}

func (rig infraRig) master(t *testing.T, path string) string {
	t.Helper()
	out, err := exec.Command("git", "-C", rig.remote, "show", "master:"+path).Output()
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func TestTagBumpLandsOneCommitOnInfraMaster(t *testing.T) {
	rig := newInfraRig(t)
	infra := rig.clone(t)
	var out bytes.Buffer
	commit, err := landTagBump(infra, "stacks/tv/typescript.tf", "30bdc65c", "c0e3e26f", "Release it\n\nbody\n", &out)
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := parseTSImageTag(rig.master(t, "stacks/tv/typescript.tf")); got != "c0e3e26f" {
		t.Errorf("infra master has ts_image_tag %q", got)
	}
	head := gitT(t, rig.remote, "rev-parse", "master")
	if head != commit {
		t.Errorf("master is %s, landed %s", head, commit)
	}
	if subject := gitT(t, rig.remote, "log", "-1", "--format=%s %an", "master"); subject != "Release it Me" {
		t.Errorf("landed commit: %q", subject)
	}
	if files := gitT(t, rig.remote, "diff", "--name-only", "master~1", "master"); files != "stacks/tv/typescript.tf" {
		t.Errorf("the commit changed %q", files)
	}
}

func TestTagBumpLandsOnTopOfAnotherLand(t *testing.T) {
	rig := newInfraRig(t)
	infra := rig.clone(t)
	rig.theirsLands(t, "README.md", "infra, changed\n")
	var out bytes.Buffer
	if _, err := landTagBump(infra, "stacks/tv/typescript.tf", "30bdc65c", "c0e3e26f", "Release it\n", &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "infra master moved") {
		t.Errorf("no retry was reported: %q", out.String())
	}
	if rig.master(t, "README.md") != "infra, changed\n" {
		t.Errorf("the other land was lost")
	}
	if got, _ := parseTSImageTag(rig.master(t, "stacks/tv/typescript.tf")); got != "c0e3e26f" {
		t.Errorf("infra master has ts_image_tag %q", got)
	}
}

func TestTagBumpStopsWhenSomeoneElseReleased(t *testing.T) {
	rig := newInfraRig(t)
	infra := rig.clone(t)
	theirs := strings.Replace(typescriptTF, `"30bdc65c"`, `"deadbeef"`, 1)
	rig.theirsLands(t, "stacks/tv/typescript.tf", theirs)
	before := gitT(t, rig.remote, "rev-parse", "master")
	var out bytes.Buffer
	_, err := landTagBump(infra, "stacks/tv/typescript.tf", "30bdc65c", "c0e3e26f", "Release it\n", &out)
	if err == nil || !strings.Contains(err.Error(), "someone else released") {
		t.Fatalf("want a stop naming the other release, got %v", err)
	}
	if after := gitT(t, rig.remote, "rev-parse", "master"); after != before {
		t.Errorf("master moved to %s; nothing should have landed", after)
	}
}

func TestInfraRemoteIsTheCallersOwnClone(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	spec := tvRelease()
	if got := spec.infraRemote(); got != spec.InfraURL {
		t.Errorf("without a clone: %q, want %q", got, spec.InfraURL)
	}
	clone := filepath.Join(home, "code", "infra")
	gitT(t, home, "init", "--quiet", clone)
	gitT(t, clone, "remote", "add", "origin", "ssh://example/viktor/infra.git")
	writeAllT(t, filepath.Join(clone, "stacks/tv/typescript.tf"), typescriptTF)
	if got := spec.infraRemote(); got != "ssh://example/viktor/infra.git" {
		t.Errorf("with a clone: %q", got)
	}
	if err := os.RemoveAll(clone); err != nil {
		t.Fatal(err)
	}
}

// fakeGHCR answers the token and tag-list requests the plan makes.
func fakeGHCR(t *testing.T, tags ...string) *registryClient {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		switch {
		case req.URL.Path == "/token":
			_, _ = w.Write([]byte(`{"token":"t"}`))
		case strings.HasSuffix(req.URL.Path, "/tags/list"):
			b, _ := json.Marshal(map[string][]string{"tags": append([]string{"latest"}, tags...)})
			_, _ = w.Write(b)
		default:
			http.NotFound(w, req)
		}
	}))
	t.Cleanup(srv.Close)
	return &registryClient{base: srv.URL, user: "u", token: "p", http: srv.Client()}
}

// A tv history: live's server, a server change (built), a docs change and
// a server README change (neither built). The target's build is the last
// three, and the only image of it is the server change's.
func TestServerPlanPicksTheImageOfTheTargetsBuild(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	tv := t.TempDir()
	gitT(t, tv, "init", "--quiet", "--initial-branch=master")
	gitT(t, tv, "config", "user.email", "t@example.com")
	gitT(t, tv, "config", "user.name", "T")
	commit := func(path, body string) string {
		writeAllT(t, filepath.Join(tv, path), body)
		gitT(t, tv, "add", ".")
		gitT(t, tv, "commit", "--quiet", "-m", path)
		return gitT(t, tv, "rev-parse", "HEAD")
	}
	live := commit("server/main.ts", "one")
	built := commit("server/main.ts", "two")
	docs := commit("docs/x.md", "docs")
	target := commit("server/README.md", "readme")

	rig := newInfraRig(t)
	rig.theirsLands(t, "stacks/tv/typescript.tf", strings.Replace(typescriptTF, "30bdc65c", live[:8], 1))
	spec := tvRelease()
	spec.InfraURL = "file://" + rig.remote
	var out bytes.Buffer
	r := &releaseRun{spec: spec, out: &out, src: tv, work: t.TempDir(), target: target, masterTip: target,
		reg: fakeGHCR(t, live[:8], built[:8])}
	if err := r.planServer(); err != nil {
		t.Fatal(err)
	}
	if r.server.Action != actionRelease || r.serverImage != built[:8] || r.serverLive != live[:8] {
		t.Fatalf("plan: %v (%s), image %q live %q; want release of %s", r.server.Action, r.server.Reason, r.serverImage, r.serverLive, built[:8])
	}
	if want := []string{target, docs, built}; strings.Join(r.serverBuild, ",") != strings.Join(want, ",") {
		t.Errorf("the target's build is %v, want %v", r.serverBuild, want)
	}

	// The same plan before the image exists waits for it.
	r.reg = fakeGHCR(t, live[:8])
	if err := os.RemoveAll(filepath.Join(r.work, "infra")); err != nil {
		t.Fatal(err)
	}
	if err := r.planServer(); err != nil {
		t.Fatal(err)
	}
	if r.server.Action != actionAwaitImage {
		t.Errorf("without an image: %v (%s)", r.server.Action, r.server.Reason)
	}

	// With the target at the docs commit after a release of `built`, there is
	// nothing to release.
	rig.theirsLands(t, "stacks/tv/typescript.tf", strings.Replace(typescriptTF, "30bdc65c", built[:8], 1))
	r.target = docs
	if err := os.RemoveAll(filepath.Join(r.work, "infra")); err != nil {
		t.Fatal(err)
	}
	if err := r.planServer(); err != nil {
		t.Fatal(err)
	}
	if r.server.Action != actionSkipLive {
		t.Errorf("same build live: %v (%s)", r.server.Action, r.server.Reason)
	}
}

// The image is built when a release asks for it (Viktor, 2026-12-27): the
// command starts server-image.yml through ci-route, which builds master's
// tip on GitHub's runners or, past the minutes gate, the homelab's.
func TestServerAsksTheRouterForTheImage(t *testing.T) {
	got := serverRouteVars(tvRelease())
	want := map[string]string{
		"PIPELINE":       "ci-route",
		"ROUTE_REPO":     "tv",
		"ROUTE_WORKFLOW": "server-image.yml",
		"ROUTE_REF":      "master",
		"ROUTE_FORCE":    "",
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("serverRouteVars = %v, want %v", got, want)
	}
}

// fakeRoute answers the POST that starts infra's ci-route pipeline and the
// GET that polls it, ending with status.
func fakeRoute(t *testing.T, status string, posted *map[string]interface{}) *wpClient {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		switch {
		case req.Method == http.MethodPost && req.URL.Path == "/api/repos/1/pipelines":
			_ = json.NewDecoder(req.Body).Decode(posted)
			_, _ = w.Write([]byte(`{"number":8800,"status":"pending"}`))
		case req.Method == http.MethodGet && req.URL.Path == "/api/repos/1/pipelines/8800":
			_, _ = w.Write([]byte(`{"number":8800,"status":"` + status + `"}`))
		default:
			http.NotFound(w, req)
		}
	}))
	t.Cleanup(srv.Close)
	return &wpClient{base: srv.URL, token: "wp", http: srv.Client(), retry: time.Millisecond}
}

func TestServerReleaseStartsTheImageBuildThenWaitsForIt(t *testing.T) {
	var posted map[string]interface{}
	var out bytes.Buffer
	r := &releaseRun{spec: tvRelease(), out: &out, wp: fakeRoute(t, "success", &posted)}
	if err := r.requestServerImage(); err != nil {
		t.Fatalf("requestServerImage: %v\n%s", err, out.String())
	}
	vars, _ := posted["variables"].(map[string]interface{})
	if vars["ROUTE_WORKFLOW"] != "server-image.yml" || vars["ROUTE_REPO"] != "tv" || vars["PIPELINE"] != "ci-route" {
		t.Errorf("posted %v", posted)
	}
	if !strings.Contains(out.String(), "infra pipeline 8800") {
		t.Errorf("the log names the route pipeline: %q", out.String())
	}
}

func TestServerReleaseStopsWhenTheRouteFails(t *testing.T) {
	var posted map[string]interface{}
	var out bytes.Buffer
	r := &releaseRun{spec: tvRelease(), out: &out, wp: fakeRoute(t, "failure", &posted)}
	err := r.requestServerImage()
	if err == nil || !strings.Contains(err.Error(), "8800") {
		t.Errorf("a failed route stops the release, naming its pipeline: %v", err)
	}
}
