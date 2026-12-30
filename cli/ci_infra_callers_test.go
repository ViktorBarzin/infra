package main

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// infraCallerClone makes the cwd a clone of a scratch infra whose remote is
// gone, so any fetch fails, and puts a kubectl on PATH whose apply marker is
// the clone's HEAD. A caller that answers here did not fetch.
func infraCallerClone(t *testing.T) string {
	t.Helper()
	src, run := scratchRepo(t)
	commitFile(t, src, run, "README.md", "root")
	head := commitFile(t, src, run, "stacks/a/main.tf", "applied")
	dir := t.TempDir()
	for _, args := range [][]string{
		{"clone", "-q", "-o", "forgejo", src, dir},
		{"-C", dir, "remote", "set-url", "forgejo", filepath.Join(t.TempDir(), "viktor", "infra.git")},
	} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	bin := t.TempDir()
	data := fmt.Sprintf(`{"sha":%q,"pending":"","pipeline":"1","updated":"now"}`, head)
	script := fmt.Sprintf("#!/bin/sh\ncase \"$*\" in *--raw*) echo '{\"data\":%s}';; *) echo '%s';; esac\n", data, data)
	if err := os.WriteFile(filepath.Join(bin, "kubectl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Chdir(dir)
	return head
}

func TestCIStatusAnswersALocalCommitWithoutFetching(t *testing.T) {
	infraCallerClone(t)
	if err := infraCIStatus(""); err != nil {
		t.Fatalf("ci status on a commit the clone has must not need the remote: %v", err)
	}
}

func TestCIWatchAnswersALocalCommitWithoutFetching(t *testing.T) {
	infraCallerClone(t)
	if err := ciWatch(nil); err != nil {
		t.Fatalf("ci watch on a commit the clone has must not need the remote: %v", err)
	}
}

// work land --now and the release server judge a Run now through
// infraRunNowAndJudge: it still fetches master before judging.
func TestRunNowStillFetchesInfraFirst(t *testing.T) {
	head := infraCallerClone(t)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			fmt.Fprint(w, `{"number": 5}`)
			return
		}
		fmt.Fprint(w, `[]`)
	}))
	t.Cleanup(srv.Close)
	c := &wpClient{base: srv.URL, token: "t", http: srv.Client()}
	err := infraRunNowAndJudge(c, head, head+"^", io.Discard)
	if err == nil || !strings.Contains(err.Error(), "git fetch") {
		t.Fatalf("a Run now must fetch infra master first, got %v", err)
	}
}

// checkTfApplyRace reads master's tip from FETCH_HEAD through openInfraGit,
// which still fetches on open.
func TestTfApplyRaceCheckStillFetchesInfraFirst(t *testing.T) {
	infraCallerClone(t)
	if _, _, err := openInfraGit(); err == nil || !strings.Contains(err.Error(), "git fetch") {
		t.Fatalf("openInfraGit must fetch on open, got %v", err)
	}
}
