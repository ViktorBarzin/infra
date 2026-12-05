package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/url"
	"strconv"
	"strings"
)

// releaseSpec describes one app `homelab deploy <app>` can build and put live
// from the devvm, doing by hand what the app's GitHub Actions workflows do.
// Only tv exists today; the fields say what a second app would need.
type releaseSpec struct {
	App            string
	GitURL         string
	LocalClone     string // under $HOME; used only to speed up the clone
	Image          string // server image, tagged :<sha8> (and :latest at master's tip)
	TVRepo         string // TV app artifact, tagged :<versionCode>
	GitHubRepo     string // the GitHub mirror, under ViktorBarzin
	TVWorkflow     string // its workflow that builds and publishes the TV app
	WoodpeckerRepo int    // the GitHub mirror's Woodpecker repo the deploys run on
	Site           string // public base URL answering /api/version and /api/app/latest
	Namespace      string
	EdgeDeployment string // the Deployment whose image says the rollout reached viewers
	VaultPath      string // ghcr_username, ghcr_token, woodpecker_token
	Signer         string // SHA-256 of the key every television accepts updates from
	VersionFloor   int
	TVPackage      string // the TV app's applicationId, sent as ?package= on the update endpoints
	// The tv repo's path filters, copied from .woodpecker/build.yml: the
	// build.yml step's exclude list and the android.yml step's include list.
	// The image is chosen by EXCLUSION, so a directory nobody listed still
	// deploys.
	ServerIgnore []string
	TVPaths      []string
}

func tvRelease() releaseSpec {
	return releaseSpec{
		App:            "tv",
		GitURL:         "https://forgejo.viktorbarzin.me/viktor/tv.git",
		LocalClone:     "code/tv",
		Image:          "ghcr.io/viktorbarzin/tv",
		TVRepo:         "ghcr.io/viktorbarzin/tv-android",
		GitHubRepo:     "tv",
		TVWorkflow:     "android.yml",
		WoodpeckerRepo: 10,
		Site:           "https://tv.viktorbarzin.me",
		Namespace:      "tv",
		EdgeDeployment: "tv-edge",
		VaultPath:      "secret/ci/tv-release",
		Signer:         "7638449ed0971a8b1b634b3eff4d762b3f12aa203536dd62dba16b8495f036f7",
		VersionFloor:   30000,
		TVPackage:      "me.viktorbarzin.tv",
		ServerIgnore: []string{"docs/**", "**.md", "android/**", ".woodpecker/publish-tv.yml",
			".github/workflows/android.yml", "tracker/**", ".github/workflows/tracker.yml",
			"server/**", "contract/**"},
		TVPaths: []string{"android/**", ".woodpecker/publish-tv.yml", ".github/workflows/android.yml",
			"scripts/ci-version.sh"},
	}
}

var releaseSpecs = map[string]func() releaseSpec{"tv": tvRelease}

// The OCI artifact types of the TV app build and its R8 mapping, matching
// .github/workflows/android.yml in the tv repo.
const (
	tvArtifactType = "application/vnd.viktorbarzin.tv.build"
	tvMappingType  = "application/vnd.viktorbarzin.tv.mapping"
)

// errNotFound marks an HTTP 404 from the site.
var errNotFound = errors.New("not found")

func isNotFound(err error) bool { return errors.Is(err, errNotFound) }

// appLatestPath and apkPath name the TV app the server should answer for. The
// server answers for one applicationId at a time, and with no ?package= it
// answers for the retired me.viktorbarzin.f1tv app.
func (s releaseSpec) appLatestPath() string {
	return "/api/app/latest?package=" + url.QueryEscape(s.TVPackage)
}

func (s releaseSpec) apkPath() string {
	return "/api/app/tv.apk?package=" + url.QueryEscape(s.TVPackage)
}

// renamedApps maps a former app name to its current one, so an old note or
// memory that says `homelab deploy f1-stream` gets pointed at the new verb.
var renamedApps = map[string]string{"f1-stream": "tv"}

// matchWorkflowPath implements the three pattern shapes the workflows use:
// "dir/**", "**.ext" and an exact path.
func matchWorkflowPath(pattern, path string) bool {
	switch {
	case strings.HasPrefix(pattern, "**"):
		return strings.HasSuffix(path, strings.TrimPrefix(pattern, "**"))
	case strings.HasSuffix(pattern, "/**"):
		return strings.HasPrefix(path, strings.TrimSuffix(pattern, "**"))
	default:
		return path == pattern
	}
}

func matchesAny(patterns []string, path string) bool {
	for _, p := range patterns {
		if matchWorkflowPath(p, path) {
			return true
		}
	}
	return false
}

// classify says which halves a set of changed paths needs, the way GitHub's
// path filters on build.yml and android.yml decide which workflows run.
func (s releaseSpec) classify(paths []string) (server, tv bool) {
	for _, p := range paths {
		if !matchesAny(s.ServerIgnore, p) {
			server = true
		}
		if matchesAny(s.TVPaths, p) && !strings.HasSuffix(p, ".md") {
			tv = true
		}
	}
	return server, tv
}

// releaseVersion is what scripts/ci-version.sh computes for a commit.
type releaseVersion struct {
	Code  int    // TV versionCode, and APP_BUILD in the image
	Name  string // TV versionName
	Image string // APP_VERSION in the image
}

// releaseVersionFor mirrors scripts/ci-version.sh: the code is floor + the
// commit count (a count of 0 reads as 1), the name is the last tag without
// its v plus "+count". svu answers the last tag here because no subject in
// the repo is a conventional commit (measured 2026-09-13).
func releaseVersionFor(floor, count int, lastTag string) releaseVersion {
	if count <= 0 {
		count = 1
	}
	ver := strings.TrimPrefix(strings.TrimSpace(lastTag), "v")
	if ver == "" {
		ver = "0.0.0"
	}
	return releaseVersion{Code: floor + count, Name: fmt.Sprintf("%s+%d", ver, count), Image: ver}
}

type releaseAction int

const (
	actionBuild releaseAction = iota
	actionPublishOnly
	actionSkipLive
	actionSkipUnchanged
	actionSkipNewer
	actionRefuse
	actionNotAsked
)

func (a releaseAction) String() string {
	return [...]string{"build and publish", "publish the existing build", "already live",
		"nothing changed", "live is newer", "refused", "not asked for"}[a]
}

func (a releaseAction) runs() bool { return a == actionBuild || a == actionPublishOnly }

type releaseDecision struct {
	Action releaseAction
	Reason string
}

// liveRelation places the live commit relative to the commit being released.
type liveRelation int

const (
	liveUnknown liveRelation = iota // not answered, or not in master's history
	liveSame
	liveOlder // live is an ancestor of the target
	liveNewer // the target is an ancestor of live
)

type serverFacts struct {
	Auto       bool // neither --server nor --tv: decide from the changed paths
	Live       liveRelation
	LiveCommit string
	Changed    bool // a server path changed between live and the target
	OnRegistry bool // ghcr already has :<sha8>
}

func decideServer(f serverFacts) releaseDecision {
	switch f.Live {
	case liveSame:
		return releaseDecision{actionSkipLive, "the site already runs " + f.LiveCommit}
	case liveNewer:
		if f.Auto {
			return releaseDecision{actionSkipNewer, "the site runs " + f.LiveCommit + ", which is newer"}
		}
		return releaseDecision{actionRefuse, "the site runs " + f.LiveCommit + ", which already contains this commit; deploying it would roll back"}
	case liveOlder:
		if f.Auto && !f.Changed {
			return releaseDecision{actionSkipUnchanged, "nothing that goes into the image changed since " + f.LiveCommit}
		}
	}
	if f.OnRegistry {
		return releaseDecision{actionPublishOnly, "the image is already on ghcr; deploying it"}
	}
	return releaseDecision{actionBuild, "building the image"}
}

type tvFacts struct {
	Auto        bool
	Code        int
	LiveCode    int
	LiveUnknown bool // /api/app/latest did not answer
	// NonePublished: the site answered 404 for this app's package, so nothing
	// is offered yet. The first release of a new applicationId builds.
	NonePublished bool
	Changed       bool     // an app path changed since any of LiveCommits
	ChangeKnown   bool     // LiveCommits is not empty
	LiveCommits   []string // commits in the target's history with the live code's count
	OnRegistry    bool     // ghcr already has :<code>
}

func decideTV(f tvFacts) releaseDecision {
	if f.NonePublished {
		if f.OnRegistry {
			return releaseDecision{actionPublishOnly, fmt.Sprintf("nothing is published for this app yet; versionCode %d is already on ghcr, publishing it", f.Code)}
		}
		return releaseDecision{actionBuild, fmt.Sprintf("nothing is published for this app yet; building versionCode %d", f.Code)}
	}
	if f.LiveUnknown {
		return releaseDecision{actionRefuse, "the site did not say which versionCode televisions are offered, so a new code cannot be checked against it"}
	}
	switch {
	case f.Code == f.LiveCode:
		return releaseDecision{actionSkipLive, fmt.Sprintf("televisions are already offered %d", f.LiveCode)}
	case f.Code < f.LiveCode:
		if f.Auto {
			return releaseDecision{actionSkipNewer, fmt.Sprintf("televisions are offered %d, newer than %d", f.LiveCode, f.Code)}
		}
		return releaseDecision{actionRefuse, fmt.Sprintf("televisions are offered %d; versionCode %d is not above it, and a television never takes a lower code", f.LiveCode, f.Code)}
	}
	if f.Auto && f.ChangeKnown && !f.Changed {
		return releaseDecision{actionSkipUnchanged, fmt.Sprintf("nothing in the app changed since %d (%s)", f.LiveCode, shortSHAs(f.LiveCommits))}
	}
	unknown := ""
	if f.Auto && !f.ChangeKnown {
		unknown = fmt.Sprintf("; no commit on master has %d's count, so what changed since it is unknown", f.LiveCode)
	}
	if f.OnRegistry {
		return releaseDecision{actionPublishOnly, fmt.Sprintf("versionCode %d is already on ghcr; publishing it%s", f.Code, unknown)}
	}
	return releaseDecision{actionBuild, fmt.Sprintf("building versionCode %d%s", f.Code, unknown)}
}

func shortSHAs(shas []string) string {
	out := make([]string, len(shas))
	for i, s := range shas {
		if len(s) > 8 {
			s = s[:8]
		}
		out[i] = s
	}
	return strings.Join(out, ", ")
}

// tvBaseCandidates finds the commits a TV build with commit count want could
// have come from: every commit in the target's history whose count is want.
// The count alone does not say which commit it was. `homelab work land`
// merges a branch into master, so a build published from the branch before
// the merge has a count no first-parent commit has, and a first-parent commit
// can share a count with a branch commit. All of them are returned.
//
// firstParents is master's first-parent chain from the target, newest first;
// since(b) lists the target's history minus b's ("" = all of it). A commit
// with count want is never an ancestor of a commit with a lower count, so the
// search starts after the newest first-parent commit below want.
func tvBaseCandidates(firstParents []string, count func(string) (int, error), since func(string) ([]string, error), want int) ([]string, error) {
	boundary := ""
	for _, sha := range firstParents {
		n, err := count(sha)
		if err != nil {
			return nil, err
		}
		if n < want {
			boundary = sha
			break
		}
	}
	shas, err := since(boundary)
	if err != nil {
		return nil, err
	}
	if len(shas) > maxTVBaseSearch {
		return nil, fmt.Errorf("%d commits to search for count %d; more than %d", len(shas), want, maxTVBaseSearch)
	}
	var out []string
	for _, sha := range shas {
		n, err := count(sha)
		if err != nil {
			return nil, err
		}
		if n == want {
			out = append(out, sha)
		}
	}
	return out, nil
}

const maxTVBaseSearch = 500

// tvChangedSinceAny reports whether an app path changed between any of bases
// and the target. When several commits could be the live build's source,
// a change since any of them means the televisions may lack it.
func tvChangedSinceAny(bases []string, changedSince func(string) ([]string, error), isApp func([]string) bool) (bool, error) {
	for _, b := range bases {
		paths, err := changedSince(b)
		if err != nil {
			return false, err
		}
		if isApp(paths) {
			return true, nil
		}
	}
	return false, nil
}

// parseSignerDigest reads the first "certificate SHA-256 digest" apksigner prints.
func parseSignerDigest(out string) string {
	for _, line := range strings.Split(out, "\n") {
		if strings.Contains(line, "certificate SHA-256 digest:") {
			f := strings.Fields(line)
			return f[len(f)-1]
		}
	}
	return ""
}

// parseBadging reads versionCode and whether the APK is debuggable from
// `aapt dump badging`.
func parseBadging(out string) (code int, debuggable bool) {
	for _, line := range strings.Split(out, "\n") {
		if strings.HasPrefix(line, "package:") {
			if i := strings.Index(line, "versionCode='"); i >= 0 {
				rest := line[i+len("versionCode='"):]
				if j := strings.Index(rest, "'"); j >= 0 {
					code, _ = strconv.Atoi(rest[:j])
				}
			}
		}
		if strings.TrimSpace(line) == "application-debuggable" {
			debuggable = true
		}
	}
	return code, debuggable
}

// parseOutputMetadata reads the versionCode and APK file name Gradle wrote
// to output-metadata.json, the file the publish pipeline also reads.
func parseOutputMetadata(b []byte) (int, string, error) {
	var m struct {
		Elements []struct {
			VersionCode int    `json:"versionCode"`
			OutputFile  string `json:"outputFile"`
		} `json:"elements"`
	}
	if err := json.Unmarshal(b, &m); err != nil {
		return 0, "", err
	}
	if len(m.Elements) == 0 {
		return 0, "", fmt.Errorf("output-metadata.json lists no APK")
	}
	return m.Elements[0].VersionCode, m.Elements[0].OutputFile, nil
}

type releaseOpts struct {
	App    string
	Server bool
	TV     bool
	SHA    string
	Check  bool
	Local  bool // build the TV app on the devvm, not on GitHub
}

func (o releaseOpts) auto() bool { return !o.Server && !o.TV }

const releaseUsage = "usage: homelab deploy <app> [--server] [--tv] [--sha SHA] [--local] [--check]   (apps: tv)"

func parseReleaseArgs(args []string) (releaseOpts, error) {
	var o releaseOpts
	var rest []string
	// The app may come before or after the flags.
	for i := 0; i < len(args); i++ {
		a := args[i]
		if (a == "--sha" || a == "-sha") && i+1 < len(args) {
			rest = append(rest, a, args[i+1])
			i++
			continue
		}
		if !strings.HasPrefix(a, "-") && o.App == "" {
			o.App = a
			continue
		}
		rest = append(rest, a)
	}
	fs := flag.NewFlagSet("deploy", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.BoolVar(&o.Server, "server", false, "")
	fs.BoolVar(&o.TV, "tv", false, "")
	fs.StringVar(&o.SHA, "sha", "", "")
	fs.BoolVar(&o.Check, "check", false, "")
	fs.BoolVar(&o.Local, "local", false, "")
	if err := fs.Parse(rest); err != nil {
		return o, fmt.Errorf("%v\n%s", err, releaseUsage)
	}
	if fs.NArg() > 0 {
		return o, fmt.Errorf("unexpected %q\n%s", fs.Arg(0), releaseUsage)
	}
	if o.App == "" {
		return o, fmt.Errorf("%s", releaseUsage)
	}
	if _, ok := releaseSpecs[o.App]; !ok {
		if now, renamed := renamedApps[o.App]; renamed {
			return o, fmt.Errorf("%q is called %q now: run homelab deploy %s\n%s", o.App, now, now, releaseUsage)
		}
		return o, fmt.Errorf("no release recipe for %q\n%s", o.App, releaseUsage)
	}
	return o, nil
}

// tvAnswer is one read of /api/app/latest. Each read lands on one Edge pod,
// and the pods read the release directory over NFS independently: on
// 2026-10-31 one pod's listing stayed on 31521 for over 15 minutes after
// 31529 was published, so one read says nothing about the other pods.
type tvAnswer struct {
	Code int
	SHA  string
}

type tvConfirm int

const (
	tvPending tvConfirm = iota
	tvConfirmed
	tvSuperseded
)

// highestTVAnswer is the code televisions can be offered now: the newest any
// pod serves, which is the safe side for refusing a code that is not above it.
func highestTVAnswer(answers []tvAnswer) tvAnswer {
	var best tvAnswer
	for _, a := range answers {
		if a.Code > best.Code {
			best = a
		}
	}
	return best
}

// judgeTVAnswers says whether every read offers the published build (or a
// newer one), and when not, why.
func judgeTVAnswers(answers []tvAnswer, code int, expect string) (tvConfirm, string) {
	if len(answers) == 0 {
		return tvPending, "no answer from /api/app/latest"
	}
	stale, newer := 0, 0
	staleCode := 0
	for _, a := range answers {
		switch {
		case a.Code < code:
			stale++
			staleCode = a.Code
		case a.Code > code:
			newer++
		case expect != "" && a.SHA != "" && a.SHA != expect:
			return tvPending, fmt.Sprintf("/api/app/latest describes sha256 %s for %d, published %s", a.SHA, code, expect)
		}
	}
	if stale > 0 {
		return tvPending, fmt.Sprintf("%d of %d answers from /api/app/latest still offer %d (an Edge pod may be reading a stale release listing)",
			stale, len(answers), staleCode)
	}
	if newer > 0 {
		return tvSuperseded, ""
	}
	return tvConfirmed, ""
}
