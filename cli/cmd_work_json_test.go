package main

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"testing"
)

// A Workflow script cannot run a shell command, so a build pool lands through
// one small agent that runs `homelab work land --json` and hands back what it
// printed. The script branches on that result and spawns a fixer only for a
// conflict or a failed check, so the outcome must be machine-readable and the
// only thing on stdout.

// landJSON runs `work land --json` in dir with CI watched by ciErr, and returns
// the parsed stdout, the raw stdout and the exit code main would use.
func landJSON(t *testing.T, dir string, ciErr error, extra ...string) (landResult, string, int) {
	t.Helper()
	t.Chdir(dir)
	t.Setenv("HOMELAB_LAND_LOCK_DIR", t.TempDir())
	prevWatch := landCIWatch
	landCIWatch = func(args []string) error { return ciErr }
	defer func() { landCIWatch = prevWatch }()

	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	prevOut := os.Stdout
	os.Stdout = w
	runErr := workLand(append([]string{"--json"}, extra...))
	w.Close()
	os.Stdout = prevOut
	raw, _ := io.ReadAll(r)
	out := strings.TrimSpace(string(raw))

	var res landResult
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatalf("stdout must be exactly one JSON object, got %q: %v", out, err)
	}
	return res, out, exitCodeOf(runErr)
}

func TestLandJSONCleanLand(t *testing.T) {
	r := newLandRig(t)
	r.mineCommits(t, "mine.txt", "mine\n")
	res, _, code := landJSON(t, r.mine, nil, "--verify-cmd", "true")
	if res.Outcome != "landed" || !res.Landed || code != 0 {
		t.Fatalf("want landed/exit 0, got %+v exit %d", res, code)
	}
	if res.SHA != r.remoteMaster(t) {
		t.Fatalf("sha %q is not the new master %q", res.SHA, r.remoteMaster(t))
	}
}

func TestLandJSONConflictNamesFilesAndPushesNothing(t *testing.T) {
	r := newLandRig(t)
	r.mineCommits(t, "shared.txt", "one\nTWO (mine)\nthree\n")
	r.theirsLands(t, "shared.txt", "one\nTWO (theirs)\nthree\n")
	before := r.remoteMaster(t)
	res, _, code := landJSON(t, r.mine, nil, "--verify-cmd", "true")
	if res.Outcome != "conflict" || res.Landed || code != exitLandConflict {
		t.Fatalf("want conflict/exit %d, got %+v exit %d", exitLandConflict, res, code)
	}
	if len(res.Conflicts) != 1 || res.Conflicts[0] != "shared.txt" {
		t.Fatalf("conflicts should name shared.txt, got %v", res.Conflicts)
	}
	if res.Worktree == "" {
		t.Fatal("a fixer needs the worktree path to resolve the conflict in")
	}
	if r.remoteMaster(t) != before {
		t.Fatal("nothing may be pushed after a conflict")
	}
}

func TestLandJSONVerifyFailed(t *testing.T) {
	r := newLandRig(t)
	r.mineCommits(t, "mine.txt", "mine\n")
	before := r.remoteMaster(t)
	res, out, code := landJSON(t, r.mine, nil, "--verify-cmd", "echo verify-noise; exit 1")
	if res.Outcome != "verify-failed" || res.Landed || code != exitLandVerifyFailed {
		t.Fatalf("want verify-failed/exit %d, got %+v exit %d", exitLandVerifyFailed, res, code)
	}
	if strings.Contains(out, "verify-noise") {
		t.Fatal("the verify command's output belongs on stderr, not in the JSON stdout")
	}
	if r.remoteMaster(t) != before {
		t.Fatal("a failed verify must not push")
	}
}

func TestLandJSONCIRedIsLandedButFailed(t *testing.T) {
	r := newLandRig(t)
	r.mineCommits(t, "mine.txt", "mine\n")
	res, _, code := landJSON(t, r.mine, errors.New("pipeline #7 failure"), "--verify-cmd", "true")
	if res.Outcome != "ci-failed" || !res.Landed || code != exitLandCIFailed {
		t.Fatalf("want ci-failed, landed, exit %d, got %+v exit %d", exitLandCIFailed, res, code)
	}
}

func TestLandJSONCIStillRunningIsPending(t *testing.T) {
	r := newLandRig(t)
	r.mineCommits(t, "mine.txt", "mine\n")
	res, _, code := landJSON(t, r.mine, errCIStillRunning, "--verify-cmd", "true", "--timeout", "1m")
	if res.Outcome != "ci-pending" || !res.Landed || code != exitLandCIPending {
		t.Fatalf("want ci-pending, landed, exit %d, got %+v exit %d", exitLandCIPending, res, code)
	}
}
