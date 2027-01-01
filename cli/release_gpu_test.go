package main

import (
	"errors"
	"os/exec"
	"strings"
	"testing"
)

func TestGPUQuantitiesParseAsKubernetesWritesThem(t *testing.T) {
	cases := map[string]int{"15k": 15000, "1600": 1600, "1k": 1000, "2400": 2400, "0": 0}
	for in, want := range cases {
		got, err := parseGPUQuantity(in)
		if err != nil || got != want {
			t.Errorf("parseGPUQuantity(%q) = %d, %v; want %d", in, got, err, want)
		}
	}
	for _, bad := range []string{"", "1.5", "2Gi", "lots"} {
		if _, err := parseGPUQuantity(bad); err == nil {
			t.Errorf("parseGPUQuantity(%q) was accepted", bad)
		}
	}
}

// The shape of `kubectl get nodes -o json` and `kubectl get pods -A -o json`,
// cut to the fields the preflight reads.
const gpuNodesJSON = `{"items":[
 {"metadata":{"name":"k8s-node1"},"status":{"allocatable":{"cpu":"16","viktorbarzin.me/gpumem":"15k"}}},
 {"metadata":{"name":"k8s-node2"},"status":{"allocatable":{"cpu":"8"}}}
]}`

const gpuPodsJSON = `{"items":[
 {"metadata":{"namespace":"immich","name":"ml"},"spec":{"nodeName":"k8s-node1","containers":[{"resources":{"limits":{"viktorbarzin.me/gpumem":"2500"}}}]},"status":{"phase":"Running"}},
 {"metadata":{"namespace":"tv","name":"tv-transcoder-a"},"spec":{"nodeName":"k8s-node1","containers":[{"resources":{"limits":{"viktorbarzin.me/gpumem":"1k"}}},{"resources":{}}]},"status":{"phase":"Running"}},
 {"metadata":{"namespace":"tv","name":"done-job"},"spec":{"nodeName":"k8s-node1","containers":[{"resources":{"limits":{"viktorbarzin.me/gpumem":"2k"}}}]},"status":{"phase":"Succeeded"}},
 {"metadata":{"namespace":"tv","name":"pending"},"spec":{"containers":[{"resources":{"limits":{"viktorbarzin.me/gpumem":"2k"}}}]},"status":{"phase":"Pending"}},
 {"metadata":{"namespace":"web","name":"cpu-only"},"spec":{"nodeName":"k8s-node2","containers":[{"resources":{}}]},"status":{"phase":"Running"}}
]}`

func TestGPUFreeCountsSeatsOfPodsThatHoldThem(t *testing.T) {
	free, err := gpuFreeByNode([]byte(gpuNodesJSON), []byte(gpuPodsJSON), gpumemResource)
	if err != nil {
		t.Fatal(err)
	}
	// 15000 - 2500 - 1000; the finished Job and the unscheduled pod hold no seat.
	if len(free) != 1 || free["k8s-node1"] != 11500 {
		t.Errorf("gpuFreeByNode = %v; want only k8s-node1 with 11500", free)
	}
}

func TestDeploymentSeatIsItsContainersGPUMemory(t *testing.T) {
	deploy := `{"spec":{"template":{"spec":{"containers":[
	 {"resources":{"limits":{"memory":"2560Mi","viktorbarzin.me/gpumem":"1600"}}}]}}}}`
	seat, err := deploymentSeat([]byte(deploy), gpumemResource)
	if err != nil || seat != 1600 {
		t.Errorf("deploymentSeat = %d, %v; want 1600", seat, err)
	}
	seat, err = deploymentSeat([]byte(`{"spec":{"template":{"spec":{"containers":[{"resources":{}}]}}}}`), gpumemResource)
	if err != nil || seat != 0 {
		t.Errorf("a Deployment without a seat = %d, %v; want 0", seat, err)
	}
}

func TestGPUPreflightRefusesWhenNoNodeHasTheSeatFree(t *testing.T) {
	cases := []struct {
		name   string
		seat   int
		free   map[string]int
		refuse bool
	}{
		{"room for the surge pod", 1600, map[string]int{"k8s-node1": 3300}, false},
		{"exactly the seat", 1600, map[string]int{"k8s-node1": 1600}, false},
		{"a replay Media Job holds the room", 1600, map[string]int{"k8s-node1": 1300}, true},
		{"no GPU node", 1600, map[string]int{}, true},
		{"no seat to find", 0, map[string]int{}, false},
	}
	for _, c := range cases {
		d := decideGPUSeat("tv-transcoder", c.seat, c.free)
		if (d.Action == actionRefuse) != c.refuse {
			t.Errorf("%s: decideGPUSeat = %v (%s); refuse want %v", c.name, d.Action, d.Reason, c.refuse)
		}
		if c.refuse && !strings.Contains(d.Reason, "tv-transcoder") {
			t.Errorf("%s: the refusal does not name the Deployment: %s", c.name, d.Reason)
		}
	}
}

func TestImageReadStopsAtOnceWhenTheDeploymentIsGone(t *testing.T) {
	notFound := &exec.ExitError{Stderr: []byte(`Error from server (NotFound): deployments.apps "tv-transcoder" not found`)}
	if _, err := judgeImageRead("", notFound, "abcd1234", nil); err == nil {
		t.Errorf("a NotFound read kept waiting")
	}
	other := &exec.ExitError{Stderr: []byte("Unable to connect to the server: dial tcp: i/o timeout")}
	if matched, err := judgeImageRead("", other, "abcd1234", nil); matched || err != nil {
		t.Errorf("a passing API error = %v, %v; want keep waiting", matched, err)
	}
	if matched, err := judgeImageRead("ghcr.io/viktorbarzin/tv-server:abcd1234", nil, "abcd1234", nil); !matched || err != nil {
		t.Errorf("the new image = %v, %v; want matched", matched, err)
	}
	if matched, err := judgeImageRead("ghcr.io/viktorbarzin/tv-server:0000ffff", nil, "abcd1234", nil); matched || err != nil {
		t.Errorf("the old image = %v, %v; want keep waiting", matched, err)
	}
	if _, err := judgeImageRead("", errors.New("exec: kubectl not found"), "abcd1234", nil); err != nil {
		t.Errorf("an error that is not kubectl's NotFound stopped the wait: %v", err)
	}
}

// Builds deploy their semver version (X.Y.Z), tagged vX.Y.Z on the commit,
// so waiting for a commit must accept the version released from it.
func TestImageReadAcceptsTheVersionReleasedFromTheCommit(t *testing.T) {
	tags := map[string]string{"v1.4.2": "abcd1234ffff0000", "v1.4.1": "0000ffff11112222"}
	tagCommit := func(tag string) string { return tags[tag] }
	cases := []struct {
		image string
		want  bool
	}{
		{"ghcr.io/viktorbarzin/tasks:1.4.2", true},
		{"ghcr.io/viktorbarzin/tasks:1.4.1", false},
		{"ghcr.io/viktorbarzin/tasks:1.4.3", false},
		{"ghcr.io/viktorbarzin/tasks:1.4.2@sha256:00ff", true},
		{"ghcr.io/viktorbarzin/tasks:1.4.1 ghcr.io/viktorbarzin/tasks:1.4.2", true},
		{"ghcr.io/viktorbarzin/tasks:abcd1234", true},
		{"registry:5000/tasks:latest", false},
	}
	for _, c := range cases {
		if got, err := judgeImageRead(c.image, nil, "abcd1234", tagCommit); got != c.want || err != nil {
			t.Errorf("%s: matched = %v, %v; want %v", c.image, got, err, c.want)
		}
	}
}

func TestTheGPUDeploymentIsOneTheReleaseWaitsFor(t *testing.T) {
	spec := tvRelease()
	for _, d := range spec.ServerDeployments {
		if d == spec.GPUDeployment {
			return
		}
	}
	t.Errorf("GPUDeployment %q is not in ServerDeployments %v", spec.GPUDeployment, spec.ServerDeployments)
}
