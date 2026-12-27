// SPDX-License-Identifier: GPL-2.0
//
// build-gate's kernel side (specs/010-build-gate/plan.md, "BPF").
//
// sched_process_fork copies a task's marks to its child before the child
// runs. sched_process_exec stops a candidate in an agent tree with SIGSTOP
// before its first instruction and tells the daemon through the ring buffer.
// Every failure path holds nothing: a tracing program cannot block exec, and
// a program it does not stop runs as if the gate were not there.

#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>

char LICENSE[] SEC("license") = "GPL";

#define ARGV_LEN 512
#define HAY_LEN 256
#define NEEDLE_LEN 48
#define NEEDLES 2
#define COMM_LEN 16
#define SIGSTOP 19
#define DEADMAN_NS (5ULL * 1000000000ULL)

enum root_action {
	ROOT_AGENT = 1, // set the agent mark
	ROOT_CLEAR = 2, // tmux: clear both marks
};

struct mark {
	__u8 agent;
	__u8 pad[3];
	__u32 job;
};

struct held {
	__u64 start; // task start_boottime, ns
};

struct holder {
	__u64 start;
	__u32 uid;
	__u32 pgid;
	__u8 slot; // 255: resumed by something other than the gate
	__u8 pad[7];
};

struct root {
	__u32 action;
	__u32 needles; // 0: any argv
	__u32 len[NEEDLES];
	char needle[NEEDLES][NEEDLE_LEN];
};

struct event {
	__u64 start;
	__u32 pid;
	__u32 uid;
	__u32 pgid;
	__u32 argv_len;
	char comm[COMM_LEN];
	char argv[ARGV_LEN];
};

struct {
	__uint(type, BPF_MAP_TYPE_TASK_STORAGE);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__type(key, int);
	__type(value, struct mark);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} marks SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 64);
	__type(key, __u32);
	__type(value, struct held);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} held SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 8);
	__type(key, __u32);
	__type(value, struct holder);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} holders SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 128);
	__type(key, char[COMM_LEN]);
	__type(value, __u8);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} candidates SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 32);
	__type(key, char[COMM_LEN]);
	__type(value, struct root);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} roots SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, __u64);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} alive SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_RINGBUF);
	__uint(max_entries, 4 << 20);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} events SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, __u64);
	__uint(pinning, LIBBPF_PIN_BY_NAME);
} drops SEC(".maps");

// Puts struct event in the object's BTF so bpf2go emits its Go type.
struct event *unused_event __attribute__((unused));

static __always_inline void drop(void)
{
	__u32 zero = 0;
	__u64 *n = bpf_map_lookup_elem(&drops, &zero);

	if (n)
		*n += 1;
}

struct search {
	__u32 hay_len;
	__u32 needle_len;
	__u32 found;
	char needle[NEEDLE_LEN];
	char hay[HAY_LEN];
};

// One start position of a plain substring search; bpf_loop keeps the
// verifier's work to one pass over this body.
static long search_at(__u32 i, struct search *s)
{
	if (i >= HAY_LEN || i + s->needle_len > s->hay_len)
		return 1;
	for (__u32 j = 0; j < NEEDLE_LEN; j++) {
		if (j >= s->needle_len) {
			s->found = 1;
			return 1;
		}
		__u32 k = i + j;
		if (k >= HAY_LEN)
			return 0;
		// Keep clang from folding the index into the base pointer
		// ahead of the bound check, which the verifier rejects.
		asm volatile("" : "+r"(k));
		k &= HAY_LEN - 1;
		if (s->hay[k] != s->needle[j])
			return 0;
	}
	s->found = 1;
	return 1;
}

// A root rule with needles matches when the first HAY_LEN bytes of argv
// contain one of them (node running Claude Code's or Pi's script).
static __always_inline int root_matches(const struct root *r, struct task_struct *p)
{
	if (r->needles == 0)
		return 1;

	struct search s = {};
	unsigned long start = p->mm->arg_start;
	unsigned long len = p->mm->arg_end - start;

	if (len > HAY_LEN)
		len = HAY_LEN;
	if (bpf_probe_read_user(s.hay, len, (const void *)start))
		return 0;
	s.hay_len = len;

	for (int n = 0; n < NEEDLES; n++) {
		if (n >= r->needles)
			break;
		__u32 nl = r->len[n];

		if (nl == 0 || nl > NEEDLE_LEN)
			continue;
		__builtin_memcpy(s.needle, r->needle[n], NEEDLE_LEN);
		s.needle_len = nl;
		s.found = 0;
		bpf_loop(HAY_LEN, search_at, &s, 0);
		if (s.found)
			return 1;
	}
	return 0;
}

SEC("tp_btf/sched_process_fork")
int BPF_PROG(gate_fork, struct task_struct *parent, struct task_struct *child)
{
	struct mark *pm = bpf_task_storage_get(&marks, parent, 0, 0);

	if (!pm || (!pm->agent && !pm->job))
		return 0;

	struct mark *cm = bpf_task_storage_get(&marks, child, 0, BPF_LOCAL_STORAGE_GET_F_CREATE);

	if (!cm) {
		drop();
		return 0;
	}
	cm->agent = pm->agent;
	cm->job = pm->job;
	return 0;
}

SEC("tp_btf/sched_process_exec")
int BPF_PROG(gate_exec, struct task_struct *p, pid_t old_pid, struct linux_binprm *bprm)
{
	char comm[COMM_LEN] = {};
	struct mark *m = bpf_task_storage_get(&marks, p, 0, 0);

	bpf_get_current_comm(comm, sizeof(comm));

	struct root *r = bpf_map_lookup_elem(&roots, comm);

	if (r) {
		if (r->action == ROOT_CLEAR) {
			if (m) {
				m->agent = 0;
				m->job = 0;
			}
			return 0;
		}
		// An agent root passes. A needle rule is checked only outside an
		// agent tree; inside one the exec is already marked and goes on
		// as a candidate like any other.
		if (r->needles == 0 || !m || !m->agent) {
			if (root_matches(r, p)) {
				if (!m)
					m = bpf_task_storage_get(&marks, p, 0,
								 BPF_LOCAL_STORAGE_GET_F_CREATE);
				if (!m) {
					drop();
					return 0;
				}
				m->agent = 1;
				return 0;
			}
		}
	}

	if (!m || !m->agent || m->job)
		return 0;
	if (!bpf_map_lookup_elem(&candidates, comm))
		return 0;

	__u32 zero = 0;
	__u64 *stamp = bpf_map_lookup_elem(&alive, &zero);

	if (!stamp || *stamp == 0 || (__s64)(bpf_ktime_get_ns() - *stamp) > (__s64)DEADMAN_NS)
		return 0;

	struct event *e = bpf_ringbuf_reserve(&events, sizeof(*e), 0);

	if (!e) {
		drop();
		return 0;
	}

	__u32 pid = bpf_get_current_pid_tgid() >> 32;
	unsigned long start = p->mm->arg_start;
	unsigned long len = p->mm->arg_end - start;

	if (len > ARGV_LEN)
		len = ARGV_LEN;
	e->start = p->start_boottime;
	e->pid = pid;
	e->uid = (__u32)bpf_get_current_uid_gid();
	e->pgid = p->signal->pids[PIDTYPE_PGID]->numbers[0].nr;
	__builtin_memcpy(e->comm, comm, COMM_LEN);
	if (bpf_probe_read_user(e->argv, len, (const void *)start))
		len = 0;
	e->argv_len = len;

	struct held h = { .start = e->start };

	if (bpf_map_update_elem(&held, &pid, &h, BPF_ANY)) {
		bpf_ringbuf_discard(e, 0);
		drop();
		return 0;
	}
	if (bpf_send_signal(SIGSTOP)) {
		bpf_map_delete_elem(&held, &pid);
		bpf_ringbuf_discard(e, 0);
		drop();
		return 0;
	}
	bpf_ringbuf_submit(e, 0);
	return 0;
}
