package main

import (
	"strings"
	"testing"
)

// 2026-12-26: a subagent asked `homelab how "find what fills the devvm disk"`,
// got nothing about disks, and ran `du` over every home for 1h45m on the
// spindle etcd shares. Prometheus already had the answer: when free space
// fell, and which cgroup wrote it.
func TestHowRoutesDevvmDiskQuestionsToPrometheus(t *testing.T) {
	for _, task := range []string{
		"find what fills the devvm disk",
		"what is using the disk space on the devvm",
		"devvm disk full",
		"which directory grows on the devvm",
		"what is overloading the devvm disk io",
		"who is writing to the disk",
	} {
		if got := topUse(task); !strings.Contains(got, "cgroup_io_written_bytes_total") {
			t.Errorf("homelab how %q: top hit %q, want the devvm disk metrics", task, got)
		}
	}
}

// The same evening an agent grepped all 612 MB of ~/.t3/userdata/logs for a
// Codex timeout that Loki already held, from the T3 units' journals.
func TestHowRoutesT3LogSearchesToLoki(t *testing.T) {
	for _, task := range []string{
		"search the t3 logs for an error",
		"why did a t3 thread fail to resume",
		"t3 server log",
		"codex app-server did not answer in t3",
	} {
		if got := topUse(task); !strings.Contains(got, `unit=~"t3-serve@.*"`) {
			t.Errorf("homelab how %q: top hit %q, want Loki's T3 journal", task, got)
		}
	}
}

// [agent-friction] 2026-12-27: `homelab how "drain and reboot a kubernetes
// node"` returned only the Proxmox host restart row, and the session drained
// and rebooted node4 by hand with no capacity or CNPG check.
func TestHowRoutesNodeDrainsToNodeVerbs(t *testing.T) {
	for _, task := range []string{
		"drain and reboot a kubernetes node",
		"cordon k8s-node4",
		"test reboot a node",
		"uncordon a node",
	} {
		if got := topUse(task); !strings.Contains(got, "homelab node drain") {
			t.Errorf("homelab how %q: top hit %q, want homelab node", task, got)
		}
	}
	if got := topUse("restart the proxmox host r730"); strings.Contains(got, "homelab node") {
		t.Errorf("the host restart went to the node verbs: %q", got)
	}
}
