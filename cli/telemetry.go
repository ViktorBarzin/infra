package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// usageJob is the Loki stream job label for homelab usage telemetry.
const usageJob = "homelab-usage"

// usagePushVerb is the hidden first argument that turns the process into the
// usage pusher. dispatchTop answers it before the registry, so it is not a
// verb: not in the manifest or help, and never recorded itself.
const usagePushVerb = "__usage-push"

// usageTimeout bounds one push to Loki, end to end.
const usageTimeout = 800 * time.Millisecond

// Where a usage record goes. Vars, not consts, so a test can point them at a
// fake Loki.
var (
	usageLokiURL = "https://" + lokiHost + "/loki/api/v1/push"
	usageLokiIP  = internalLBIP
)

// emitUsage best-effort records one verb invocation to Loki for cross-user
// usage analytics. Labels are low-cardinality (job/user/verb); the line carries
// only exit code + CLI version. NEVER args, paths, flags, or secrets. It must
// never affect the command, so it hands the push to a detached copy of this
// binary (usagePushMain) and returns without waiting on the network. Opt out
// with HOMELAB_TELEMETRY=0.
func emitUsage(verb string, runErr error) {
	switch os.Getenv("HOMELAB_TELEMETRY") {
	case "0", "off", "false", "no":
		return
	}
	if verb == "" || strings.HasPrefix(verb, "usage") {
		return // don't self-record the analytics reader
	}
	exit := 0
	if runErr != nil {
		exit = 1
	}
	body, err := json.Marshal(lokiPush{Streams: []lokiStream{{
		Stream: map[string]string{"job": usageJob, "user": currentUser(), "verb": verb},
		Values: [][2]string{{
			strconv.FormatInt(time.Now().UnixNano(), 10),
			"exit=" + strconv.Itoa(exit) + " ver=" + version,
		}},
	}}})
	if err != nil {
		return
	}
	if err := startUsagePush(body); err != nil {
		pushUsage(usageLokiURL, usageLokiIP, body) // cannot detach: pay the wait rather than lose the record
	}
}

// startUsagePush starts `<this binary> __usage-push <url> <ip> <body>` in its
// own session with stdio on /dev/null and does not wait for it. Its own
// session keeps a Ctrl-C to the terminal's process group from killing it, and
// /dev/null keeps a pipe reader such as `$(homelab ...)` from waiting on it.
//
// In a Kubernetes pod it refuses, so the caller pushes inline: the pod's
// PID 1 may never reap an orphan, and the container may exit before the push.
func startUsagePush(body []byte) error {
	if os.Getenv("KUBERNETES_SERVICE_HOST") != "" {
		return errInPod
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	cmd := exec.Command(exe, usagePushVerb, usageLokiURL, usageLokiIP, string(body))
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	return cmd.Process.Release()
}

var errInPod = errors.New("in a Kubernetes pod")

// usagePushMain is the detached pusher. It ignores SIGTERM, SIGINT and SIGHUP
// so that a systemd oneshot unit, which signals what is left in its cgroup
// when the main process exits, or a closing terminal still gets the record;
// usageTimeout bounds how long it lives.
func usagePushMain(args []string) {
	if len(args) != 3 {
		return
	}
	signal.Ignore(syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	pushUsage(args[0], args[1], []byte(args[2]))
}

// pushUsage POSTs one Loki push body to url, dialing ip. Errors are swallowed.
func pushUsage(url, ip string, body []byte) {
	req, err := http.NewRequest("POST", url, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := clientDialingIP(ip, usageTimeout).Do(req)
	if err != nil {
		return
	}
	resp.Body.Close()
}

type lokiPush struct {
	Streams []lokiStream `json:"streams"`
}

type lokiStream struct {
	Stream map[string]string `json:"stream"`
	Values [][2]string       `json:"values"`
}
