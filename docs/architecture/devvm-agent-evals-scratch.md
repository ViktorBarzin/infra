# devvm: agent-evals Go RAM disks

Two private tmpfs mounts on the devvm hold the Go scratch and per-run cold
caches of wizard's agent-evals runs (`~/code/agent-evals`). They keep test
binaries off the throttled disk and keep runs from writing the shared
`~/.cache/go-build`.

## What the box provides

| Path | Size | Owner, mode | Options |
| --- | --- | --- | --- |
| `/run/agent-evals/go-0` | 1 GiB | wizard, 0700 | `nodev,nosuid,noswap,nofail`, exec allowed |
| `/run/agent-evals/go-1` | 1 GiB | wizard, 0700 | same |

`/run/agent-evals` is root's, mode 0755. Declared in `playbooks/devvm.yml`
("Mount the agent-evals Go RAM disks", tag `agent-evals-go`) as `/etc/fstab`
entries. `/run` is a tmpfs, so systemd recreates the directories and mounts
at every boot. Contents do not survive a reboot.

Apply:

```sh
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --tags agent-evals-go --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/devvm.yml --tags agent-evals-go
```

## Why this shape

One `go test ./...` in `infra/cli` writes 1.0 GB cold and 0.41 GB warm into
`TMPDIR`, plus about 300 MB of `GOCACHE` (measured 2026-12-26). Five
simultaneous runs at 1.5 GiB each would pass the 6 GiB pane cap they all
share, so the box has two 1 GiB disks and agent-evals queues extra Go runs.

Each mount is its own tmpfs, so one run that fills its disk gets `ENOSPC` and
does not touch the other. `noswap` keeps the pages off the swap file, which
is on the same disk. The pages count against the memory of the cgroup that
writes them, which is the wizard pane running the eval: 2 GiB of files at
most, on top of the process memory of the runs.

## What agent-evals does

agent-evals owns the use of the disks:

- check that the path is a tmpfs mount owned by wizard with mode 0700 before
  use;
- take `flock` on the mount root, one run per disk, and queue Go runs when
  both are held;
- create a private subdirectory per run for `TMPDIR`, `GOCACHE` and other
  cold caches, and delete it at the end.
