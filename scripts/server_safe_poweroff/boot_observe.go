package main

// What the boot watchdog reads: the host's ssh wrapper
// (playbooks/files/pve/boot-watchdog-pve), :8006, OPNsense's DNS, Home
// Assistant's HTTP and the maintenance-window marker.

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"net"
	"net/http"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// sshWrapper calls the forced-command wrapper as root on the host with the
// watchdog's own key (access.key). The wrapper ignores the command name and
// reads only the arguments, which arrive as SSH_ORIGINAL_COMMAND.
type sshWrapper struct {
	host       string // 192.168.1.127
	key        string // boot-watchdog.key, mode 600
	knownHosts string // the host's pinned ed25519 key
	timeout    time.Duration
}

func (s sshWrapper) call(args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), s.timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "ssh",
		"-i", s.key,
		"-o", "BatchMode=yes",
		"-o", "IdentitiesOnly=yes",
		"-o", "UserKnownHostsFile="+s.knownHosts,
		"-o", "GlobalKnownHostsFile=/dev/null",
		"-o", "HostKeyAlgorithms=ssh-ed25519", // the pinned key's type; an older ssh asks for ECDSA first and then fails strict checking
		"-o", "StrictHostKeyChecking=yes",
		"-o", "ConnectTimeout=10",
		"-o", "LogLevel=ERROR",
		"-T", "root@"+s.host, strings.Join(args, " "))
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			err = fmt.Errorf("timed out after %s", s.timeout)
		}
		return stdout.String(), fmt.Errorf("%s: %v: %s", args[0], err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), nil
}

type netProber struct{}

// httpAnswers is true for any HTTP answer within 10 s; the certificate is not
// checked, since :8006 is self-signed.
func (netProber) httpAnswers(url string) bool {
	resp, err := insecureClient(10 * time.Second).Get(url)
	if err != nil {
		return false
	}
	resp.Body.Close()
	return true
}

// tcpRefused is true when a TCP connect to addr is refused within 3 s: the
// host's kernel answered, so its network is up, and nothing listens there,
// as with sshd in emergency mode. A network cut gives no answer, and an
// accepted connect means sshd runs.
func (netProber) tcpRefused(addr string) bool {
	conn, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err == nil {
		conn.Close()
		return false
	}
	return errors.Is(err, syscall.ECONNREFUSED)
}

func (netProber) marker(url string) (int, error) {
	resp, err := (&http.Client{Timeout: 10 * time.Second}).Get(url)
	if err != nil {
		return 0, err
	}
	resp.Body.Close()
	return resp.StatusCode, nil
}

// dnsAnswers sends one A query over UDP and is true for any reply to it,
// NXDOMAIN included: an answer shows OPNsense's resolver runs. It asks for
// localhost, which Unbound answers from its own default zone, so a down
// internet link does not make the router look hung.
func (netProber) dnsAnswers(addr string) bool {
	conn, err := net.DialTimeout("udp", addr, 3*time.Second)
	if err != nil {
		return false
	}
	defer conn.Close()
	id := uint16(rand.Intn(1 << 16))
	if _, err := conn.Write(dnsQuery(id, "localhost")); err != nil {
		return false
	}
	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	buf := make([]byte, 512)
	n, err := conn.Read(buf)
	return err == nil && n >= 12 && binary.BigEndian.Uint16(buf[:2]) == id && buf[2]&0x80 != 0
}

func dnsQuery(id uint16, name string) []byte {
	q := make([]byte, 12, 64)
	binary.BigEndian.PutUint16(q[0:], id)
	q[2] = 0x01                          // recursion desired
	binary.BigEndian.PutUint16(q[4:], 1) // one question
	for _, label := range strings.Split(name, ".") {
		q = append(q, byte(len(label)))
		q = append(q, label...)
	}
	return append(q, 0, 0, 1, 0, 1) // root, type A, class IN
}

func insecureClient(timeout time.Duration) *http.Client {
	return &http.Client{
		Timeout:   timeout,
		Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}},
	}
}

// ---- the wrapper's answers ----

// parseBootID reads `boot-id`: the boot ID, then the uptime in seconds.
// An uptime that does not parse reads as unknown (0).
func parseBootID(out string) (string, int64) {
	f := strings.Fields(out)
	if len(f) == 0 {
		return "", 0
	}
	var up int64
	if len(f) > 1 {
		if v, err := strconv.ParseFloat(f[1], 64); err == nil && v > 0 {
			up = int64(v)
		}
	}
	return f[0], up
}

// parseVMs reads `vms`: one boot VM a line, tab-separated: ID, name, startup
// order (0 = none), guest agent on (1/0), status, qmpstatus, uptime.
func parseVMs(out string) ([]vmObs, error) {
	vms := []vmObs{}
	for _, line := range nonEmptyLines(out) {
		f := strings.Split(line, "\t")
		if len(f) != 7 {
			return nil, fmt.Errorf("vms line %q: want 7 fields, got %d", line, len(f))
		}
		id, err1 := strconv.Atoi(f[0])
		order, err2 := strconv.Atoi(f[2])
		uptime, err3 := strconv.ParseInt(f[6], 10, 64)
		if err1 != nil || err2 != nil || err3 != nil {
			return nil, fmt.Errorf("vms line %q: bad number", line)
		}
		vms = append(vms, vmObs{ID: id, Name: f[1], Order: order, Agent: f[3] == "1", Status: f[4], QMP: f[5], Uptime: uptime})
	}
	return vms, nil
}

// parseNodes reads `nodes`: name and Ready condition status.
func parseNodes(out string) map[string]bool {
	nodes := map[string]bool{}
	for _, line := range nonEmptyLines(out) {
		name, ready, _ := strings.Cut(line, "\t")
		nodes[name] = ready == "True"
	}
	return nodes
}

// parseHeld reads `namespaces`: name and the downscaler/force-downtime value,
// and returns the namespaces that carry one.
func parseHeld(out string) []string {
	var held []string
	for _, line := range nonEmptyLines(out) {
		if name, hold, _ := strings.Cut(line, "\t"); strings.TrimSpace(hold) != "" {
			held = append(held, name)
		}
	}
	return held
}

type workload struct {
	Kind      string
	Namespace string
	Name      string
	Replicas  int
	Ready     int
	Selector  map[string]string
}

func (w workload) id() string { return w.Namespace + "/" + w.Kind + "/" + w.Name }

// parseWorkloads reads `workloads`: kind, namespace, name, replicas, ready
// replicas, selector labels as JSON.
func parseWorkloads(out string) []workload {
	var ws []workload
	for _, line := range nonEmptyLines(out) {
		f := strings.Split(line, "\t")
		if len(f) < 5 {
			continue
		}
		replicas, err := strconv.Atoi(f[3])
		if err != nil {
			replicas = 1 // the API's default when the spec has none
		}
		ready, _ := strconv.Atoi(f[4])
		wl := workload{Kind: f[0], Namespace: f[1], Name: f[2], Replicas: replicas, Ready: ready}
		if len(f) > 5 {
			_ = json.Unmarshal([]byte(f[5]), &wl.Selector)
		}
		ws = append(ws, wl)
	}
	sort.Slice(ws, func(i, j int) bool { return ws[i].id() < ws[j].id() })
	return ws
}

type pod struct {
	Name     string
	Phase    string
	Ready    string // "1/2"
	Restarts int
	Reason   string
	Labels   map[string]string
}

func (p pod) allReady() bool {
	r, t, ok := strings.Cut(p.Ready, "/")
	return ok && r == t && p.Phase == "Running"
}

// parsePods reads `pods <ns>`: name, phase, ready/total, restarts, the first
// waiting or terminated reason, labels as JSON.
func parsePods(out string) []pod {
	var ps []pod
	for _, line := range nonEmptyLines(out) {
		f := strings.Split(line, "\t")
		if len(f) < 6 {
			continue
		}
		restarts, _ := strconv.Atoi(f[3])
		p := pod{Name: f[0], Phase: f[1], Ready: f[2], Restarts: restarts, Reason: f[4]}
		_ = json.Unmarshal([]byte(f[5]), &p.Labels)
		ps = append(ps, p)
	}
	return ps
}

// podsOf keeps the pods whose labels match a workload's selector.
func podsOf(pods []pod, selector map[string]string) []pod {
	if len(selector) == 0 {
		return nil
	}
	var out []pod
	for _, p := range pods {
		match := true
		for k, v := range selector {
			match = match && p.Labels[k] == v
		}
		if match {
			out = append(out, p)
		}
	}
	return out
}

func nonEmptyLines(s string) []string {
	var out []string
	for _, line := range strings.Split(s, "\n") {
		if line = strings.TrimRight(line, "\r"); strings.TrimSpace(line) != "" {
			out = append(out, line)
		}
	}
	return out
}
