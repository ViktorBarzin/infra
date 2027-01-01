package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// The GPU preflight of `homelab deploy tv --server`. The Transcoder rolls new
// pod first, so for the length of a roll it holds two gpumem seats on the GPU
// node. When the node has less free gpumem than one seat, the surge pod waits
// Pending: it preempts the emulator, and the nvidia watchdog restarts the
// tenant most over its seat. So the release refuses before it lands the tag.

// gpumemResource is the extended resource each GPU tenant declares its seat
// in, as MiB of VRAM (ADR-0016 in infra).
const gpumemResource = "viktorbarzin.me/gpumem"

// parseGPUQuantity reads a gpumem quantity as the API writes it: a whole
// number, or a whole number of thousands ("15k").
func parseGPUQuantity(q string) (int, error) {
	mult := 1
	digits := q
	if strings.HasSuffix(q, "k") {
		mult, digits = 1000, strings.TrimSuffix(q, "k")
	}
	n, err := strconv.Atoi(digits)
	if err != nil || n < 0 {
		return 0, fmt.Errorf("gpumem quantity %q is not a whole number", q)
	}
	return n * mult, nil
}

type gpuContainer struct {
	Resources struct {
		Limits map[string]string `json:"limits"`
	} `json:"resources"`
}

// seatOf is the gpumem the containers declare together.
func seatOf(containers []gpuContainer, resource string) (int, error) {
	total := 0
	for _, c := range containers {
		q, ok := c.Resources.Limits[resource]
		if !ok {
			continue
		}
		n, err := parseGPUQuantity(q)
		if err != nil {
			return 0, err
		}
		total += n
	}
	return total, nil
}

// gpuFreeByNode is each node's allocatable gpumem minus the seats of the pods
// bound to it that have not finished. Nodes without the resource are left out.
func gpuFreeByNode(nodesJSON, podsJSON []byte, resource string) (map[string]int, error) {
	var nodes struct {
		Items []struct {
			Metadata struct {
				Name string `json:"name"`
			} `json:"metadata"`
			Status struct {
				Allocatable map[string]string `json:"allocatable"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(nodesJSON, &nodes); err != nil {
		return nil, fmt.Errorf("nodes: %w", err)
	}
	free := map[string]int{}
	for _, n := range nodes.Items {
		q, ok := n.Status.Allocatable[resource]
		if !ok {
			continue
		}
		v, err := parseGPUQuantity(q)
		if err != nil {
			return nil, fmt.Errorf("node %s: %w", n.Metadata.Name, err)
		}
		free[n.Metadata.Name] = v
	}
	var pods struct {
		Items []struct {
			Metadata struct {
				Namespace string `json:"namespace"`
				Name      string `json:"name"`
			} `json:"metadata"`
			Spec struct {
				NodeName   string         `json:"nodeName"`
				Containers []gpuContainer `json:"containers"`
			} `json:"spec"`
			Status struct {
				Phase string `json:"phase"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(podsJSON, &pods); err != nil {
		return nil, fmt.Errorf("pods: %w", err)
	}
	for _, p := range pods.Items {
		if _, gpu := free[p.Spec.NodeName]; !gpu || p.Status.Phase == "Succeeded" || p.Status.Phase == "Failed" {
			continue
		}
		seat, err := seatOf(p.Spec.Containers, resource)
		if err != nil {
			return nil, fmt.Errorf("pod %s/%s: %w", p.Metadata.Namespace, p.Metadata.Name, err)
		}
		free[p.Spec.NodeName] -= seat
	}
	return free, nil
}

// deploymentSeat is the gpumem one pod of the Deployment declares.
func deploymentSeat(deployJSON []byte, resource string) (int, error) {
	var d struct {
		Spec struct {
			Template struct {
				Spec struct {
					Containers []gpuContainer `json:"containers"`
				} `json:"spec"`
			} `json:"template"`
		} `json:"spec"`
	}
	if err := json.Unmarshal(deployJSON, &d); err != nil {
		return 0, err
	}
	return seatOf(d.Spec.Template.Spec.Containers, resource)
}

// decideGPUSeat refuses a release when no node has a free seat for one more
// pod of the Deployment.
func decideGPUSeat(deploy string, seat int, free map[string]int) releaseDecision {
	if seat == 0 {
		return releaseDecision{actionRelease, fmt.Sprintf("%s holds no gpumem seat", deploy)}
	}
	names := make([]string, 0, len(free))
	for n := range free {
		names = append(names, n)
	}
	sort.Strings(names)
	var seen []string
	for _, n := range names {
		if free[n] >= seat {
			return releaseDecision{actionRelease, fmt.Sprintf("%s has %d gpumem free for %s's surge pod (seat %d)", n, free[n], deploy, seat)}
		}
		seen = append(seen, fmt.Sprintf("%s %d", n, free[n]))
	}
	where := "no node offers " + gpumemResource
	if len(seen) > 0 {
		where = "free gpumem: " + strings.Join(seen, ", ")
	}
	return releaseDecision{actionRefuse, fmt.Sprintf(
		"%s rolls new pod first and needs a second %d gpumem seat, and %s. Wait for a replay Media Job to finish, or ask whoever holds the card",
		deploy, seat, where)}
}

// gpuPreflight reads the cluster and decides. It returns an error only when
// it could not read; the caller says so and goes on, since a short node
// leaves the old pod serving and the roll waiting.
func gpuPreflight(ns, deploy string) (releaseDecision, error) {
	d, err := exec.Command("kubectl", "-n", ns, "get", "deploy", deploy, "-o", "json").Output()
	if err != nil {
		return releaseDecision{}, fmt.Errorf("read %s/%s: %w", ns, deploy, err)
	}
	seat, err := deploymentSeat(d, gpumemResource)
	if err != nil {
		return releaseDecision{}, err
	}
	if seat == 0 {
		return decideGPUSeat(deploy, 0, nil), nil
	}
	var nodes, pods []byte
	err = kubeParallel(context.Background(),
		func(ctx context.Context) (err error) {
			if nodes, err = kubeList(ctx, "", "nodes", "", ""); err != nil {
				err = fmt.Errorf("read nodes: %w", err)
			}
			return
		},
		func(ctx context.Context) (err error) {
			if pods, err = kubeList(ctx, "", "pods", "", "status.phase!=Succeeded,status.phase!=Failed"); err != nil {
				err = fmt.Errorf("read pods: %w", err)
			}
			return
		},
	)
	if err != nil {
		return releaseDecision{}, err
	}
	free, err := gpuFreeByNode(nodes, pods, gpumemResource)
	if err != nil {
		return releaseDecision{}, err
	}
	return decideGPUSeat(deploy, seat, free), nil
}

// judgeImageRead reads one `kubectl get deploy` of the image (its
// containers' images, space-separated): matched when an image names sha, or
// when its tag is a version X.Y.Z and tagCommit says git tag vX.Y.Z is on
// commit sha, since builds deploy the version released from the commit.
// tagCommit nil skips the version check. A read error that ends the wait
// when the Deployment does not exist, since waiting cannot make it appear.
// Any other failure is taken as passing, and the wait goes on.
func judgeImageRead(image string, err error, sha string, tagCommit func(tag string) string) (bool, error) {
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && strings.Contains(string(exit.Stderr), "(NotFound)") {
			return false, fmt.Errorf("%s", strings.TrimSpace(string(exit.Stderr)))
		}
		return false, nil
	}
	if strings.Contains(image, sha) {
		return true, nil
	}
	if tagCommit == nil {
		return false, nil
	}
	for _, img := range strings.Fields(image) {
		ref, _, _ := strings.Cut(img, "@")
		i := strings.LastIndex(ref, ":")
		if i < 0 || strings.Contains(ref[i:], "/") {
			continue
		}
		if tag := ref[i+1:]; semverTag.MatchString(tag) && strings.HasPrefix(tagCommit("v"+tag), sha) {
			return true, nil
		}
	}
	return false, nil
}

var semverTag = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)
