package main

import (
	"context"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// VM is one Proxmox guest as the controller's read-only token sees it.
type VM struct {
	Name   string
	Status string        // "running" when up
	Uptime time.Duration // since the QEMU process started; a reboot inside the guest keeps it
}

// VMReader reads the Proxmox VM list (detect.proxmox).
type VMReader interface {
	VMs(ctx context.Context) ([]VM, error)
}

// bootNodes is every Node without the opportunistic taint: the Kubernetes VMs
// that boot with the host.
func bootNodes(nodes []corev1.Node) []string {
	var out []string
	for _, n := range nodes {
		opportunistic := false
		for _, t := range n.Spec.Taints {
			if t.Key == taintOpportunistic {
				opportunistic = true
			}
		}
		if !opportunistic {
			out = append(out, n.Name)
		}
	}
	return out
}

// coldStartVerdict decides detect.cold-start and detect.partial: every boot
// node's VM runs with an uptime under 20 min and the API server started
// under 20 min ago. A node with no VM of its name, or a VM not running,
// fails closed: closed is true, as it is when no Node counts.
func coldStartVerdict(nodes []string, vms []VM, apiStart, now time.Time) (ok bool, why string, closed bool) {
	if len(nodes) == 0 {
		return false, "no boot nodes", true
	}
	byName := make(map[string]VM, len(vms))
	for _, vm := range vms {
		byName[vm.Name] = vm
	}
	for _, n := range nodes {
		vm, ok := byName[n]
		switch {
		case !ok:
			return false, fmt.Sprintf("node %s has no Proxmox VM of its name", n), true
		case vm.Status != "running":
			return false, fmt.Sprintf("VM %s is %s", n, vm.Status), true
		case vm.Uptime >= coldStartWindow:
			return false, fmt.Sprintf("VM %s has been up %s", n, vm.Uptime.Round(time.Second)), false
		}
	}
	if apiStart.IsZero() {
		return false, "API server start time unknown", false
	}
	if age := now.Sub(apiStart); age >= coldStartWindow {
		return false, fmt.Sprintf("API server started %s ago", age.Round(time.Second)), false
	}
	return true, "", false
}

// apiServerStart is the Cold start key: status.startTime of the API server's
// mirror pod, which stays put through the container restarts of a boot
// storm. state.running.startedAt is the fallback when startTime is empty.
func apiServerStart(ctx context.Context, kube kubernetes.Interface) (time.Time, error) {
	pod, err := kube.CoreV1().Pods(apiServerNamespace).Get(ctx, apiServerPod, metav1.GetOptions{})
	if err != nil {
		return time.Time{}, err
	}
	if pod.Status.StartTime != nil {
		return pod.Status.StartTime.UTC(), nil
	}
	for _, cs := range pod.Status.ContainerStatuses {
		if cs.State.Running != nil {
			return cs.State.Running.StartedAt.UTC(), nil
		}
	}
	return time.Time{}, nil
}

// detect reads Proxmox (always, for cold_start_proxmox_up) and, inside the
// first 20 min of the controller's life, decides whether this boot is a
// Cold start. It returns the Cold start's key and time.
func (c *Controller) detect(ctx context.Context, now time.Time) (string, time.Time, bool) {
	vms, err := c.pve.VMs(ctx)
	if err != nil {
		c.metrics.setProxmoxUp(false)
		c.log.Warn("proxmox unreadable, no Hold", "err", err)
		return "", time.Time{}, false
	}
	c.metrics.setProxmoxUp(true)
	if now.Sub(c.started) > coldStartWindow {
		return "", time.Time{}, false
	}
	nodes, err := c.kube.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		c.log.Warn("list nodes", "err", err)
		return "", time.Time{}, false
	}
	start, err := apiServerStart(ctx, c.kube)
	if err != nil {
		c.log.Warn("read API server pod", "err", err)
		return "", time.Time{}, false
	}
	ok, why, closed := coldStartVerdict(bootNodes(nodes.Items), vms, start, now)
	if !ok {
		if closed && why != c.failClosed {
			c.log.Info("no cold start: detection fails closed", "reason", why)
			c.failClosed = why
		} else {
			c.log.Debug("no cold start", "reason", why)
		}
		return "", time.Time{}, false
	}
	key := stampOf(start).String()
	if key != c.state.ColdStartKey && !masterBootedAfter(vms, now, c.state.ColdStartAt.Time) {
		c.log.Info("API server start time changed without a new boot, keeping the recorded Cold start", "key", key, "recorded", c.state.ColdStartKey)
		return "", time.Time{}, false
	}
	return key, start, true
}

// masterBootedAfter reports whether k8s-master's VM started after t. The
// API server pod's startTime also resets when the kubelet restarts or the
// static manifest changes, so a new key alone inside the first 20 min of a
// boot is not a new Cold start (detect.once); a new boot of the master VM
// is. A master VM missing from the list counts as no new boot.
func masterBootedAfter(vms []VM, now, t time.Time) bool {
	for _, vm := range vms {
		if vm.Name == masterNode && vm.Status == "running" {
			return now.Add(-vm.Uptime).After(t)
		}
	}
	return false
}
