package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// `camera` lets an agent look around the London living room through the
// kitchen camera (Frigate camera london_kitchen, a VStarcam C7835WIP that pans
// and tilts). Viktor asked on 2026-12-05 for agents to use it to see things
// in the flat and to reframe it when Frigate sees people badly.
//
// The verbs encode what is otherwise re-derived each time:
//   - pan and tilt go through Frigate's websocket on localhost:5000 inside the
//     Frigate pod (port 5000 has no login; the network policy admits nobody
//     else, so kubectl exec is the way in), as MOVE_<dir> then STOP;
//   - the camera ignores ONVIF presets (it answers OK and does not move), so
//     the home view is the camera's own CGI preset 0 on its control port,
//     with the password from Vault sent on stdin, never in argv;
//   - a snapshot straight after a move shows the old view, so the verbs wait.
//
// Details: docs/architecture/london-site.md, "Pan and tilt".

const (
	cameraName      = "london_kitchen"
	cameraHost      = "192.168.8.208"
	cameraNamespace = "frigate"
	cameraTarget    = "deploy/frigate"
	cameraVaultPath = "secret/viktor"
	cameraVaultKey  = "london_kitchen_camera_password"
	// cameraCGIPort is the camera's control port when last seen (get_params.cgi
	// `port`). The camera picks a new random port at every boot (59258, 720,
	// 36673 so far), so the CGI script searches every port when this one does
	// not answer.
	cameraCGIPort       = 36673
	cameraCGIGoHome     = 31
	cameraCGISaveHome   = 30
	cameraMaxMoveSecond = 5.0
	cameraUsageText     = `usage: homelab camera status [--json]
       homelab camera snapshot [--out FILE] [--height N]
       homelab camera move <left|right|up|down> [--seconds S]   (S 0.1-5, default 1; 1.5 s is about a quarter of the frame)
       homelab camera home        go back to the home view (Viktor's view of the counter)
       homelab camera save-home   make the current view the home view
The camera is london_kitchen in the London living room. Snapshots are private: keep them out of git.`
)

// Variables so tests can replace the process runner and skip the waits.
var (
	cameraMoveSettle = 2 * time.Second
	cameraHomeSettle = 8 * time.Second
	cameraRun        = func(stdin []byte, name string, args ...string) ([]byte, error) {
		cmd := exec.Command(name, args...)
		if stdin != nil {
			cmd.Stdin = bytes.NewReader(stdin)
		}
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		out, err := cmd.Output()
		if err != nil {
			return out, fmt.Errorf("%s: %w: %s", name, err, strings.TrimSpace(stderr.String()))
		}
		return out, nil
	}
)

func cameraCommands() []Command {
	return []Command{
		{Path: []string{"camera", "status"}, Tier: TierRead,
			Summary: "London living-room camera: frame rate and pan/tilt support: camera status [--json]", Run: cameraStatusCmd},
		{Path: []string{"camera", "snapshot"}, Tier: TierRead,
			Summary: "save the London living-room camera's current picture: camera snapshot [--out FILE] [--height N]", Run: cameraSnapshotCmd},
		{Path: []string{"camera", "move"}, Tier: TierWrite,
			Summary: "pan or tilt the London living-room camera: camera move <left|right|up|down> [--seconds S]", Run: cameraMoveCmd},
		{Path: []string{"camera", "home"}, Tier: TierWrite,
			Summary: "turn the London living-room camera back to its home view", Run: cameraHomeCmd},
		{Path: []string{"camera", "save-home"}, Tier: TierWrite,
			Summary: "make the London living-room camera's current view its home view", Run: cameraSaveHomeCmd},
	}
}

// cameraExec runs argv inside the Frigate pod.
func cameraExec(stdin []byte, argv ...string) ([]byte, error) {
	args := []string{"-n", cameraNamespace, "exec"}
	if stdin != nil {
		args = append(args, "-i")
	}
	args = append(args, cameraTarget, "--")
	return cameraRun(stdin, "kubectl", append(args, argv...)...)
}

func cameraFrigateGet(path string) ([]byte, error) {
	return cameraExec(nil, "curl", "-sf", "-m", "20", "http://localhost:5000"+path)
}

func cameraStatusCmd(args []string) error {
	if wantsHelp(args) {
		fmt.Println(cameraUsageText)
		return nil
	}
	statsRaw, err := cameraFrigateGet("/api/stats")
	if err != nil {
		return fmt.Errorf("read Frigate stats: %w", err)
	}
	var stats struct {
		Cameras map[string]struct {
			CameraFPS    float64 `json:"camera_fps"`
			DetectionFPS float64 `json:"detection_fps"`
		} `json:"cameras"`
	}
	if err := json.Unmarshal(statsRaw, &stats); err != nil {
		return fmt.Errorf("decode Frigate stats: %w", err)
	}
	cam, ok := stats.Cameras[cameraName]
	if !ok {
		return fmt.Errorf("Frigate has no camera %s", cameraName)
	}
	ptzRaw, err := cameraFrigateGet("/api/" + cameraName + "/ptz/info")
	if err != nil {
		return fmt.Errorf("read pan/tilt info: %w", err)
	}
	var ptz struct {
		Features []string `json:"features"`
	}
	if err := json.Unmarshal(ptzRaw, &ptz); err != nil {
		return fmt.Errorf("decode pan/tilt info: %w", err)
	}
	st := map[string]any{
		"camera":        cameraName,
		"camera_fps":    cam.CameraFPS,
		"detection_fps": cam.DetectionFPS,
		"ptz_features":  ptz.Features,
		"home_view":     fmt.Sprintf("camera CGI preset 0 on port %d", cameraCGIPort),
	}
	if flagPresent(args, "--json") {
		b, _ := json.MarshalIndent(st, "", "  ")
		fmt.Println(string(b))
		return nil
	}
	fmt.Printf("camera         %s\ncamera_fps     %.1f\ndetection_fps  %.1f\nptz_features   %s\nhome_view      %s\n",
		cameraName, cam.CameraFPS, cam.DetectionFPS, strings.Join(ptz.Features, ","), st["home_view"])
	if cam.CameraFPS < 1 {
		fmt.Println("note: the camera sends no frames; it may be unplugged, or its password changed (london-site.md, \"Kitchen camera\")")
	}
	return nil
}

func cameraSnapshotCmd(args []string) error {
	if wantsHelp(args) {
		fmt.Println(cameraUsageText)
		return nil
	}
	path := "/api/" + cameraName + "/latest.jpg"
	if h := flagValue(args, "--height"); h != "" {
		n, err := strconv.Atoi(h)
		if err != nil || n < 90 || n > 2160 {
			return fmt.Errorf("--height must be a number of pixels between 90 and 2160, got %q", h)
		}
		path += "?h=" + strconv.Itoa(n)
	}
	img, err := cameraFrigateGet(path)
	if err != nil {
		return fmt.Errorf("fetch snapshot: %w", err)
	}
	if len(img) < 3 || img[0] != 0xFF || img[1] != 0xD8 {
		return fmt.Errorf("Frigate did not return a JPEG (%d bytes starting %q)", len(img), firstBytes(img, 40))
	}
	out := flagValue(args, "--out")
	if out == "" {
		out = filepath.Join(os.TempDir(), "homelab-camera", cameraName+"-"+time.Now().Format("20060102-150405")+".jpg")
	}
	if err := os.MkdirAll(filepath.Dir(out), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(out, img, 0o600); err != nil {
		return err
	}
	if err := os.Chmod(out, 0o600); err != nil {
		return err
	}
	fmt.Println(out)
	return nil
}

func firstBytes(b []byte, n int) string {
	if len(b) > n {
		b = b[:n]
	}
	return string(b)
}

func flagPresent(args []string, name string) bool {
	for _, a := range args {
		if a == name {
			return true
		}
	}
	return false
}

// parseCameraMove reads `<direction> [--seconds S]` into a Frigate PTZ command.
func parseCameraMove(args []string) (cmd string, seconds float64, err error) {
	if len(args) == 0 || strings.HasPrefix(args[0], "-") {
		return "", 0, fmt.Errorf("missing direction\n%s", cameraUsageText)
	}
	switch d := strings.ToLower(args[0]); d {
	case "left", "right", "up", "down":
		cmd = "MOVE_" + strings.ToUpper(d)
	default:
		return "", 0, fmt.Errorf("direction %q: want left, right, up or down", args[0])
	}
	seconds = 1
	if s := flagValue(args[1:], "--seconds"); s != "" {
		seconds, err = strconv.ParseFloat(s, 64)
		if err != nil || seconds < 0.1 || seconds > cameraMaxMoveSecond {
			return "", 0, fmt.Errorf("--seconds must be between 0.1 and %g, got %q", cameraMaxMoveSecond, s)
		}
	}
	return cmd, seconds, nil
}

// cameraMoveScript sends one continuous move to Frigate's websocket and always
// follows it with STOP, so an interrupted run does not leave the camera turning.
const cameraMoveScript = `import sys, asyncio, json, websockets
cam, cmd, secs = sys.argv[1], sys.argv[2], float(sys.argv[3])
async def main():
    async with websockets.connect("ws://localhost:5000/ws") as ws:
        try:
            await ws.send(json.dumps({"topic": cam + "/ptz", "payload": cmd}))
            await asyncio.sleep(secs)
        finally:
            await ws.send(json.dumps({"topic": cam + "/ptz", "payload": "STOP"}))
    print("ok")
asyncio.run(main())
`

func cameraMoveCmd(args []string) error {
	if wantsHelp(args) {
		fmt.Println(cameraUsageText)
		return nil
	}
	cmd, secs, err := parseCameraMove(args)
	if err != nil {
		return err
	}
	if _, err := cameraExec(nil, "python3", "-c", cameraMoveScript, cameraName, cmd, strconv.FormatFloat(secs, 'f', -1, 64)); err != nil {
		return fmt.Errorf("move: %w", err)
	}
	time.Sleep(cameraMoveSettle)
	fmt.Printf("moved %s for %gs; take a snapshot to see the new view, and run `homelab camera home` when done\n",
		strings.ToLower(strings.TrimPrefix(cmd, "MOVE_")), secs)
	return nil
}

// cameraCGIScript runs in the Frigate pod, which reaches the camera over the
// London tunnel. It reads the password from stdin, finds the control port
// (the given one, else a search of every port), sends one decoder_control
// command and prints {"port": N, "result": "ok"|"error: ..."}.
const cameraCGIScript = `import sys, json, socket, urllib.request, urllib.parse, concurrent.futures
host, command, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
pw = sys.stdin.readline().strip()
q = urllib.parse.urlencode({"loginuse": "admin", "loginpas": pw})
def is_cgi(p):
    try:
        return b"var " in urllib.request.urlopen(f"http://{host}:{p}/get_status.cgi?{q}", timeout=3).read(4096)
    except Exception:
        return False
def is_open(p):
    s = socket.socket(); s.settimeout(1.0)
    try:
        return s.connect_ex((host, p)) == 0
    finally:
        s.close()
def find():
    if is_cgi(port):
        return port
    with concurrent.futures.ThreadPoolExecutor(256) as ex:
        found = [p for p, ok in zip(range(1, 65536), ex.map(is_open, range(1, 65536))) if ok]
    return next((p for p in found if p != port and is_cgi(p)), 0)
p = find()
if not p:
    print(json.dumps({"port": 0, "result": "no control port found, or the password was refused"}))
    sys.exit(0)
r = urllib.request.urlopen(f"http://{host}:{p}/decoder_control.cgi?{q}&command={command}&onestep=0", timeout=8).read().decode(errors="replace").strip()
print(json.dumps({"port": p, "result": "ok" if 'result="ok"' in r else "error: " + r[:80]}))
`

type cameraCGIResult struct {
	Port   int    `json:"port"`
	Result string `json:"result"`
}

func parseCameraCGIResult(out []byte) (cameraCGIResult, error) {
	var r cameraCGIResult
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	if err := json.Unmarshal([]byte(lines[len(lines)-1]), &r); err != nil {
		return r, fmt.Errorf("unexpected answer from the camera script: %q", firstBytes(out, 200))
	}
	if r.Port == 0 || r.Result != "ok" {
		return r, fmt.Errorf("camera: %s", r.Result)
	}
	return r, nil
}

func cameraCGI(command int) (cameraCGIResult, error) {
	pw, err := cameraRun(nil, "vault", "kv", "get", "-field="+cameraVaultKey, cameraVaultPath)
	if err != nil {
		return cameraCGIResult{}, fmt.Errorf("read the camera password from Vault %s#%s: %w", cameraVaultPath, cameraVaultKey, err)
	}
	stdin := append(bytes.TrimSpace(pw), '\n')
	out, err := cameraExec(stdin, "python3", "-c", cameraCGIScript, cameraHost, strconv.Itoa(command), strconv.Itoa(cameraCGIPort))
	if err != nil {
		return cameraCGIResult{}, err
	}
	r, err := parseCameraCGIResult(out)
	if err != nil {
		return r, err
	}
	if r.Port != cameraCGIPort {
		fmt.Fprintf(os.Stderr, "note: the camera rebooted and moved its control port from %d to %d (found by searching)\n", cameraCGIPort, r.Port)
	}
	return r, nil
}

func cameraHomeCmd(args []string) error {
	if wantsHelp(args) {
		fmt.Println(cameraUsageText)
		return nil
	}
	if _, err := cameraCGI(cameraCGIGoHome); err != nil {
		return fmt.Errorf("home: %w", err)
	}
	time.Sleep(cameraHomeSettle)
	fmt.Println("camera is back on its home view; a recall lands within about 5% of the frame width, so check a snapshot")
	return nil
}

func cameraSaveHomeCmd(args []string) error {
	if wantsHelp(args) {
		fmt.Println(cameraUsageText)
		return nil
	}
	if _, err := cameraCGI(cameraCGISaveHome); err != nil {
		return fmt.Errorf("save-home: %w", err)
	}
	fmt.Println("the current view is now the camera's home view")
	return nil
}
