package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// fakeCameraRun records every external call the camera verbs make and answers
// from a table keyed by the program name.
type fakeCameraCall struct {
	stdin string
	name  string
	args  []string
}

func withFakeCameraRun(t *testing.T, answer func(c fakeCameraCall) ([]byte, error)) *[]fakeCameraCall {
	t.Helper()
	var calls []fakeCameraCall
	oldRun, oldSettle, oldHome := cameraRun, cameraMoveSettle, cameraHomeSettle
	cameraRun = func(stdin []byte, name string, args ...string) ([]byte, error) {
		c := fakeCameraCall{stdin: string(stdin), name: name, args: args}
		calls = append(calls, c)
		return answer(c)
	}
	cameraMoveSettle, cameraHomeSettle = 0, 0
	t.Cleanup(func() { cameraRun, cameraMoveSettle, cameraHomeSettle = oldRun, oldSettle, oldHome })
	return &calls
}

func TestCameraVerbsRegistered(t *testing.T) {
	want := map[string]Tier{
		"camera status":    TierRead,
		"camera snapshot":  TierRead,
		"camera move":      TierWrite,
		"camera home":      TierWrite,
		"camera save-home": TierWrite,
	}
	got := map[string]Tier{}
	for _, c := range buildRegistry() {
		if c.Path[0] == "camera" {
			got[c.name()] = c.Tier
		}
	}
	for name, tier := range want {
		if got[name] != tier {
			t.Errorf("%s: tier %q, want %q", name, got[name], tier)
		}
	}
}

func TestParseCameraMove(t *testing.T) {
	cases := []struct {
		args    []string
		cmd     string
		seconds float64
		wantErr bool
	}{
		{[]string{"left"}, "MOVE_LEFT", 1, false},
		{[]string{"RIGHT", "--seconds", "1.5"}, "MOVE_RIGHT", 1.5, false},
		{[]string{"up", "--seconds=0.3"}, "MOVE_UP", 0.3, false},
		{[]string{"down"}, "MOVE_DOWN", 1, false},
		{[]string{"sideways"}, "", 0, true},
		{[]string{}, "", 0, true},
		{[]string{"left", "--seconds", "0"}, "", 0, true},
		{[]string{"left", "--seconds", "9"}, "", 0, true},
		{[]string{"left", "--seconds", "abc"}, "", 0, true},
	}
	for _, c := range cases {
		cmd, secs, err := parseCameraMove(c.args)
		if (err != nil) != c.wantErr {
			t.Errorf("parseCameraMove(%v) err = %v, wantErr %v", c.args, err, c.wantErr)
			continue
		}
		if !c.wantErr && (cmd != c.cmd || secs != c.seconds) {
			t.Errorf("parseCameraMove(%v) = %q %v, want %q %v", c.args, cmd, secs, c.cmd, c.seconds)
		}
	}
}

func TestCameraMoveSendsMoveThenStopThroughFrigate(t *testing.T) {
	calls := withFakeCameraRun(t, func(fakeCameraCall) ([]byte, error) { return []byte("ok\n"), nil })
	if err := cameraMoveCmd([]string{"left", "--seconds", "1.5"}); err != nil {
		t.Fatal(err)
	}
	if len(*calls) != 1 {
		t.Fatalf("got %d calls, want 1", len(*calls))
	}
	c := (*calls)[0]
	joined := c.name + " " + strings.Join(c.args, " ")
	for _, want := range []string{"kubectl", "-n frigate", "exec", "deploy/frigate", "python3", "MOVE_LEFT", "1.5"} {
		if !strings.Contains(joined, want) {
			t.Errorf("move call %q lacks %q", joined, want)
		}
	}
	// The script must send STOP even when the sleep is interrupted.
	if !strings.Contains(joined, "finally") || !strings.Contains(joined, "STOP") {
		t.Errorf("move script does not always send STOP: %q", joined)
	}
}

func TestCameraSnapshotWritesAPrivateJPEG(t *testing.T) {
	jpeg := []byte{0xFF, 0xD8, 0xFF, 0xE0, 'j', 'f', 'i', 'f'}
	withFakeCameraRun(t, func(fakeCameraCall) ([]byte, error) { return jpeg, nil })
	out := filepath.Join(t.TempDir(), "sub", "shot.jpg")
	if err := cameraSnapshotCmd([]string{"--out", out}); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(out)
	if err != nil || !bytes.Equal(got, jpeg) {
		t.Fatalf("snapshot file = %v, %v", got, err)
	}
	st, _ := os.Stat(out)
	if st.Mode().Perm() != 0o600 {
		t.Errorf("snapshot mode %v, want 0600: the room is private", st.Mode().Perm())
	}
}

func TestCameraSnapshotRefusesWhatIsNotAJPEG(t *testing.T) {
	withFakeCameraRun(t, func(fakeCameraCall) ([]byte, error) { return []byte("<html>Camera not found</html>"), nil })
	out := filepath.Join(t.TempDir(), "shot.jpg")
	if err := cameraSnapshotCmd([]string{"--out", out}); err == nil {
		t.Fatal("snapshot accepted an HTML error page as a picture")
	}
	if _, err := os.Stat(out); err == nil {
		t.Error("snapshot wrote a file for a failed fetch")
	}
}

func TestCameraHomeSendsThePasswordOnStdinNotInArgv(t *testing.T) {
	calls := withFakeCameraRun(t, func(c fakeCameraCall) ([]byte, error) {
		if c.name == "vault" {
			return []byte("s3cret-pw\n"), nil
		}
		return []byte(`{"port": 720, "result": "ok"}` + "\n"), nil
	})
	if err := cameraHomeCmd(nil); err != nil {
		t.Fatal(err)
	}
	var kube *fakeCameraCall
	for i, c := range *calls {
		if c.name == "kubectl" {
			kube = &(*calls)[i]
		}
		if strings.Contains(strings.Join(c.args, " "), "s3cret-pw") {
			t.Errorf("%s argv carries the camera password: %v", c.name, c.args)
		}
	}
	if kube == nil {
		t.Fatal("home made no kubectl call")
	}
	if !strings.Contains(kube.stdin, "s3cret-pw") {
		t.Errorf("password not sent on stdin: %q", kube.stdin)
	}
	args := strings.Join(kube.args, " ")
	if !strings.Contains(args, " 31 ") || !strings.Contains(args, " "+strconv.Itoa(cameraCGIPort)) {
		t.Errorf("home should send CGI command 31 to port %d: %q", cameraCGIPort, args)
	}
}

func TestCameraSaveHomeSendsCommand30(t *testing.T) {
	calls := withFakeCameraRun(t, func(c fakeCameraCall) ([]byte, error) {
		if c.name == "vault" {
			return []byte("pw"), nil
		}
		return []byte(`{"port": 720, "result": "ok"}`), nil
	})
	if err := cameraSaveHomeCmd(nil); err != nil {
		t.Fatal(err)
	}
	last := (*calls)[len(*calls)-1]
	if !strings.Contains(strings.Join(last.args, " "), " 30 ") {
		t.Errorf("save-home should send CGI command 30: %v", last.args)
	}
}

func TestParseCameraCGIResult(t *testing.T) {
	if r, err := parseCameraCGIResult([]byte(`{"port": 720, "result": "ok"}`)); err != nil || r.Port != 720 {
		t.Fatalf("ok result = %+v, %v", r, err)
	}
	// The camera answers `var result="ok";` on success; anything else fails.
	if _, err := parseCameraCGIResult([]byte(`{"port": 720, "result": "error: 401"}`)); err == nil {
		t.Error("a non-ok camera answer was accepted")
	}
	if _, err := parseCameraCGIResult([]byte(`{"port": 0, "result": "no control port found"}`)); err == nil {
		t.Error("a failed port search was accepted")
	}
	if _, err := parseCameraCGIResult([]byte("Traceback (most recent call last)")); err == nil {
		t.Error("garbage was accepted")
	}
}

func TestCameraSettleDefaultsAreLongEnough(t *testing.T) {
	// A snapshot taken straight after a move shows the old view; a preset
	// recall took about 8 s on 2026-12-05.
	if cameraMoveSettle < 2*time.Second || cameraHomeSettle < 8*time.Second {
		t.Errorf("settle times %v / %v are too short", cameraMoveSettle, cameraHomeSettle)
	}
}

func TestLookingAroundTheLondonFlatFindsTheCamera(t *testing.T) {
	for _, q := range []string{
		"look around the living room in london",
		"see what is in the london flat",
		"turn the kitchen camera to the left",
		"check if the projector is on in london",
	} {
		hits := matchCapabilities(capabilities(), q)
		if len(hits) == 0 || !strings.Contains(hits[0].Use, "homelab camera") {
			first := "(nothing)"
			if len(hits) > 0 {
				first = hits[0].Use
			}
			t.Errorf("query %q ranked %q first, want `homelab camera`", q, first)
		}
	}
}
