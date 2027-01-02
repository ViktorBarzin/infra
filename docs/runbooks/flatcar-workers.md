# Flatcar workers

A Kubernetes worker's boot time is set by reads from the HDD mirror that every guest shares. A Flatcar worker boots a read-only OS from the `ssd` VG and keeps image layers and pod data on a second disk on the HDD mirror, so a cold power-on reaches Ready in 30 to 50 s. The node takes pods once calico-node clears the `node.kubernetes.io/network-unavailable` taint. The images a worker needs before that (Calico, kube-proxy, node-local-dns, pause, the CSI node plugins) start from SSD copies of their layers, so the taint cleared 69 s after power-on, against 3 min 44 s with those layers read from the busy HDD (k8s-node4, below).

Stack: `stacks/k8s-flatcar-workers`, one entry per worker in `local.workers`. It builds every worker: the general workers `k8s-node2` to `k8s-node5` and the GPU node `k8s-node1` ("The GPU node", below). Each kept the VMID, addresses and MAC of the Ubuntu VM it replaced, so every list keyed on them still holds. The 16 GB pilot `k8s-node6` (VMID 206) was removed once they had moved. `k8s-master` stays Ubuntu (`docs/agents/nodes.md`).

| Disk | Storage | Holds |
|---|---|---|
| `scsi0`, 30 GB | `ssd` VG (one unmirrored SSD) | What a boot reads in many small pieces: Flatcar (A/B `/usr`), `/etc`, the kubernetes sysext, kubelet state, the runtime's per-container records, `/opt/cni/bin`, and copies of the boot-critical images' layers (`/var/lib/boot-images`) |
| `scsi1`, 256 GB | `local-lvm` (HDD mirror), 60 MB/s cap | ext4 `kube-data` at `/var/mnt/data`, bind-mounted wherever the node writes (`local.data_binds`): image layers, pulled layers before unpack, containerd's database, emptyDirs, `/var/log`, CNI state, Calico's and Alloy's host paths, local-path volumes and CI workspaces |

The kubelet sizes nodefs from the SSD (24 GB) and imagefs from the HDD (269 GB). Nothing on the SSD is the only copy of anything: a worker whose SSD fails is rebuilt.

## What configures a worker

- **Ignition**, rendered from the Butane object in `main.tf` and delivered as a cloud-init snippet (`local:snippets/<node>-ignition.json`). It runs once, at the VM's first boot. It sets the static network, sysctls, logind and journald, the full containerd config and registry mirrors, the data disk and its bind mounts, the kubernetes sysext, and the kubeadm join with a 24 h bootstrap token. A change to it reaches a worker only when the worker is rebuilt.
- **kubeadm's `kubelet-config` ConfigMap**, which the join downloads (`stacks/rbac`). The kubelet tuning in `docs/agents/nodes.md` applies here too.
- **Not Ansible.** Flatcar workers are not in the `[k8s_nodes]` inventory, so `playbooks/k8s-node-tuning.yml` and its drift check do not cover them. The Butane config repeats the playbook's sysctl, journald and containerd values; change both when one changes. `vm.dirty_writeback_centisecs` also reaches running workers through the `sysctl-inotify` DaemonSet (`docs/agents/nodes.md`, "Writeback every 30 s"), so it needs no rebuild.

## SSD writes

The SSD holds every Flatcar worker's OS, so a worker writes there only what a boot reads back in many small pieces: the runtime's per-container records and the kubelet's state. They change only when a container starts or stops, and with the ext4 journal commits their fsyncs force they come to ~1 KiB/s on a quiet node and 14-40 KiB/s, over 30 minutes, on one taking many pods (most of it ext4 journal commits). Everything else goes to the HDD through `local.data_binds`.

- **containerd's database is on the HDD.** It took about 38 KB of writes per transaction (bbolt rewrites each changed page's path to the root), most of what reached the SSD. containerd reads it at start, so `containerd-prefetch` (an `ExecStartPre`) reads it and the snapshotter's database whole first: a few large HDD reads instead of thousands of 4 KiB ones, which is what slowed the Ubuntu nodes' containerd to minutes at a host restart.
- **The content store is on the HDD too.** Pulled layers land there before unpack. Its ~100 small manifests and configs cost containerd a few hundred small HDD reads at start; reading them first saves nothing. To trade those reads for SSD writes again, drop `containerd-content` from `data_binds`.

- **Boot-critical images** (next section): their layers are copied once per image version, ~1.2 GB for the whole list on 2026-12-29. Calico's images change a few times a year, kube-proxy's (~30 MB) with each Kubernetes patch: about 3-5 GB a year per worker.
- **`/opt/cni/bin`**: a boot rewrites about 140 MB there. The kubelet's start copies the sysext's CNI plugins in, then calico-node's `install-cni` copies its own over four of them.
- **A new writer**: a DaemonSet with a writable host path, or a pod writing under `/var`, lands on the SSD unless its path is in `data_binds`. `FlatcarWorkerSSDWrites` fires above 64 KiB/s for 3 h: above what container churn writes, below what pulls or containerd's database back on the SSD would. `FlatcarWorkerSSDWritesBlind` fires when that rule watches fewer workers than there are Flatcar nodes, for example after a label change in its joins.
- **Find it**: cgroup v2 counts writes per device. On the node, `lsblk -dno MAJ:MIN /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi0` gives the SSD's device number; compare the `wbytes=` for it in `/sys/fs/cgroup/**/io.stat` twice, a few minutes apart. `/proc/<pid>/io` misleads here: PID 1 and the containerd shims inherit the I/O of every child they reap.
- **Fix it**: add the path to `data_binds` and rebuild the worker. Its target may hold only `[a-z0-9./-]`; `bind_unit` escapes `-` as systemd does.
- **Not a candidate**: containerd's `tmpmounts`. containerd unmounts everything under it at start, the bind included, and systemd then removes the mount point, so every layer unpack fails.

## Boot-critical images on the SSD

containerd keeps every image's layers under one snapshotter root on the HDD, and a cold-booted node waits for those it needs first: calico-node's init containers read its image in small pieces at 29-63 ms each on a busy HDD, and the node keeps the `network-unavailable` taint until calico-node runs. Two units copy those layers to the SSD and put them in place before containerd starts:

- **`boot-images-sync`** (timer: 10 min after boot, then hourly). For each image whose reference starts with a prefix in `/etc/boot-images.list` (`local.boot_images`), it asks containerd which overlay directories make up the image (a temporary view snapshot of its chain ID), copies each one not yet copied to `/var/lib/boot-images/layers/<id>`, drops copies no listed image uses, and writes the IDs to `/var/lib/boot-images/layers.list`. If any lookup fails it changes nothing.
- **`boot-images-bind`** (before `containerd.service`). For each ID in `layers.list` it bind-mounts the copy read-only over `snapshots/<id>/fs`. An overlay mount resolves its lower directories by path, so containers read these layers from the SSD; containerd does not see the difference. A copy whose HDD layer is gone is skipped. It never fails the boot: containerd then reads from the HDD.

A layer stays bound until the next boot. If containerd collects an image whose layer is bound, its removal of that directory fails with a warning in its log; `boot-images-sync` unmounts and drops the copy within the hour, and containerd removes the directory at its next collection.

- **Check**: `systemctl status boot-images-bind` ("N layers mounted from the SSD"), `findmnt -rn -o TARGET | grep -c 'snapshots/.*/fs$'`, `journalctl -u boot-images-sync`.
- **Add an image**: add its reference prefix to `local.boot_images`. It takes effect at the worker's next rebuild (Ignition).
- **Turn it off on one node**: `sudo systemctl disable boot-images-bind` and reboot; the layers are read from the HDD again.

## CRI-O and the shared image store

A worker with `runtime = "crio"` in `local.workers` runs CRI-O instead of containerd and reads images from one store on the Proxmox host that all CRI-O workers share, instead of pulling its own copy. Every worker, k8s-node2 to k8s-node5, runs it since 2026-12-31 (node5 first as a test). `runtime = "containerd"` stays available as the way back; the containerd sections above (database on the HDD, boot-critical layers on the SSD) apply only to such a worker.

```
  registry caches (10.0.20.10)
        |  image-store-fill.service (skopeo on the host, writes capped at 30 MB/s)
        v
  pve: thin LV pve/image-store, ext4 at /srv/image-store (containers-storage layout)
        |    + SSD copies of the boot-critical layers, bind-mounted over their
        |      HDD paths (LV ssd/image-store-ssd, scripts/image-store-ssd)
        |  the VM's QEMU: -fsdev local,security_model=passthrough,readonly=on,multidevs=remap
        v
  worker: 9p tag image-store at /var/mnt/image-store, read-only, cache=readahead
        |  CRI-O additionalimagestores
        v
  containers: overlay lower layers from the shared store; new pulls go to
              /var/lib/containers/storage on the worker's HDD data disk
```

- **Host side** (`playbooks/pve-host.yml`, tag `image-store`, VMIDs in `image_store_vmids`): the LV and mount, `skopeo` and its config in `/etc/image-store/`, and the VM's `args`, which add a virtio-9p device that the VM's own QEMU process serves from `/srv/image-store`. The VM picks up new args only at its next start from Proxmox (`qm start`), not at a guest reboot.
- **Why 9p**: overlayfs marks an opaque directory with the `trusted.overlay.opaque` xattr, and rootful containers-storage reads only `trusted.*`. 9p with `security_model=passthrough` passes them through, because QEMU runs as root; `readonly=on` refuses every write from the guest. The alternatives, tested on k8s-node5 on 2026-12-31:
  - Proxmox's own virtiofs option and NFS lose `trusted.*` xattrs (Proxmox starts virtiofsd without `CAP_SYS_ADMIN`; NFS carries only `user.*`), so a layer that replaces a directory shows the lower layer's files through it.
  - A virtiofsd of our own with `--modcaps=+sys_admin` worked, but vhost-user needs all guest memory in a shared memfd, which KSM cannot merge: KSM had merged 8.9 GB of k8s-node5's RAM, so four workers would take about 36 GB more host RAM. It was the first transport and is retired; the playbook removes its units.
  - A read-only block device (a thin snapshot of the store's LV) needs no host process, but a worker sees new images only after a new snapshot and a remount, and it started a burst of 10 slower than 9p.
  - 9p with `cache=loose` was as fast, but the guest kept a stale image list after a fill. `cache=readahead` caches file data and asks the host for metadata, so a new image shows at once.
- **Fill it**: `image-store-fill.service` on the host (`scripts/image-store-fill`, installed by the playbook's `image-store` tag) is the store's only writer. It watches the kubelets' image events. "Successfully pulled" on a worker means the worker did not find the image and downloaded it, so the service copies that image into the store, and the next worker and the next cold start find it. It copies only once no worker has been downloading that image for 2 minutes, because a worker that downloads an image while the store receives the same one can break ([container-libs#1496](https://github.com/podman-container-tools/container-libs/issues/1496); see "A worker's CRI-O cannot load its layer store" below). It copies nothing while a cold start runs. Once a day it also copies every image a pod on a worker uses and is missing, which catches what the events missed, and refreshes the SSD copies. Copies go one at a time through the pull-through caches. Private ghcr.io images (ours, immovika, passionprojectsanca) are read with the read-only token at Vault `secret/viktor`, `ghcr_pull_token`; the playbook writes it to `/etc/image-store/auth.json`, and the cluster login from `stacks/rbac` (`image-store-fill-sa.tf`: pods, nodes, namespaces, events and `cold-start-state`, read only) to `/etc/image-store/kube.json`, both root's alone. So the first worker that needs a new version still downloads it, and the rest find it in the store.
  - **Check**: `journalctl -u image-store-fill` (each copy, each failure with its error). The metrics in `/var/lib/node_exporter/textfile/image_store_fill.prom` give the hit rate: `image_store_worker_images_total{result="present"}` counts containers whose image a worker found, `{result="pulled"}` those it downloaded (a pod with `imagePullPolicy: Always` counts as pulled every start). `ImageStoreFillDown`, `ImageStoreFillSyncStale` and `ImageStoreFillCopiesFailing` cover the service.
  - **By hand**: `image-store-fill sync` (the daily sync now) or `image-store-fill copy <image>...` on the host, as root. Run it when no worker is pulling the images it copies.
  - **Old worker copies**: a worker keeps an image it downloaded in its own store; the service never writes to a worker.
- **SSD copies of the boot-critical images**: a cold start waits for the node agents (DaemonSets: Calico, kube-proxy, the DNS cache, CSI) and the `1-critical` services, and their layers are read by every worker at once while the HDD is at its busiest. The daily sync of `image-store-fill` picks those images and runs `image-store-ssd sync`, which copies their layer directories to `ssd/image-store-ssd` (`/srv/image-store-ssd/layers`) and bind-mounts each copy read-only over its path in the store. One copy serves every worker; the store and CRI-O see the same tree. On 2026-12-31 that was 68 images, 10.8 GB.
  - **Writes are kept low.** The SSD changes only at the daily sync, and then only by the layers of images that changed. Our own builds (`ghcr.io/viktorbarzin/`) and `:latest` tags are left out (`SSD_EXCLUDE` in `scripts/image-store-fill`): they change with every commit. The rest are pinned third-party versions; by build date, about half of them by size changed in the 30 days before 2026-12-31, about 5 GB a month. `sync` logs every copy in `/srv/image-store-ssd/writes.log` and copies nothing that would take the last 30 days past `image_store_ssd_budget_gb` (20 GB, `playbooks/pve-host.yml`): an image over budget stays on the HDD, and `ImageStoreSSDBudgetSpent` names how many. A copy no chosen image needs is unmounted and deleted at the next sync.
  - **Why `multidevs=remap`**: the copies are a second filesystem under the 9p export, and QEMU by default gives the guest each file's host inode number, which a file on each disk can share. `remap` makes them unique. `image-store-ssd` mounts nothing while a VM with the store runs without it, and the VM gets it only at its next start from Proxmox.
  - **At boot** `image-store-ssd-bind.service` mounts the copies before `pve-guests.service` starts the VMs. `ImageStoreSSDCopiesUnused` fires when copies are on the SSD but not mounted.
  - **Check**: `image-store-ssd status` on the host (copies, how many are mounted, budget used, images over budget). **Turn it off**: `systemctl disable image-store-ssd-bind` and reboot the host, or `umount` the binds under `/srv/image-store/overlay`; the store under them is complete.
- **Worker side** (Ignition): the bakery's CRI-O sysext (`local.crio_version`, sha256 pinned), the containerd sysext masked, `/etc/containers/storage.conf` with the shared store as an additional image store, `/etc/containers/registries.conf.d/50-mirrors.conf` with the same pull-through caches as containerd's `hosts.toml` but not its Forgejo shortcut (containers/image reached Traefik's IP with the IP as the host name and got 404; Forgejo pulls go the normal way), and `/etc/crio/crio.conf.d/20-cluster.conf`: pause image, SELinux off as with containerd (CRI-O's default follows the host, and relabelling walked every file of an image at each container create), and containerd's default capabilities and sysctls (CRI-O's defaults drop `NET_RAW`, `SYS_CHROOT`, `MKNOD`, `SETFCAP`, `AUDIT_WRITE` and the unprivileged port and ping sysctls). `crio.service` requires the 9p mount: without the store CRI-O does not start, so a new worker does not join and a joined one goes NotReady, instead of pulling everything. The playbook copies the pause image in first, because containers-storage cannot open an additional store nothing was ever written to. No `boot-images` units: the boot-critical images come from the shared store.
- **Build or rebuild**: `scripts/flatcar-rebuild-worker <node>` as for any worker. For a CRI-O worker Terraform creates the VM stopped; after the apply the script runs the playbook's `image-store` tag (add the VMID to `image_store_vmids` first) and starts the VM.
- **Expected noise**: the kubelet's image garbage collection cannot delete images in the read-only store and logs an error for each one it tries.
- **A worker's CRI-O cannot load its layer store** (`CrioSharedStoreLayerDelete`): CRI-O logs `loading primary layer store data: deleting layer "<id>" ... rename /var/mnt/image-store/overlay/<id> ...: invalid cross-device link` and creates no new sandbox; running pods keep running. The worker's own `layers.json` holds an incomplete record for a layer whose directory exists only in the shared store. containers-storage (`drivers/overlay/overlay.go`) looks a missing layer directory up in the additional stores too, so its cleanup tries to move the shared store's read-only copy to local disk. It happened once, on k8s-node2 on 2026-12-31: the node pulled an image while a fill wrote the same image into the store. Upstream: [container-libs#1496](https://github.com/podman-container-tools/container-libs/issues/1496); once a fixed containers-storage reaches the bakery's CRI-O build, this note and the alert can go. Recover on the node:
  ```sh
  sudo jq -r '.[] | select(.flags.incomplete) | .id' /var/lib/containers/storage/overlay-layers/layers.json   # the layer in the error
  sudo systemctl stop kubelet crio
  f=/var/lib/containers/storage/overlay-layers/layers.json; sudo cp $f /var/tmp/layers.json.bak
  sudo jq 'map(select(.id != "<id>"))' /var/tmp/layers.json.bak | sudo tee $f >/dev/null
  sudo systemctl start crio kubelet
  ```
  To keep the window small, run a fill when no worker is restarting or pulling the images it copies.
- **Upgrades**: the k8s-version-upgrade chain swaps only the kubernetes sysext. Its compat gate blocks the upgrade while a CRI-O node's minor version is behind the target; move `crio_version` and rebuild that worker first. The bakery's newest 1.35 build is v1.35.2, eleven patches behind upstream.
- **Check**: on the node, `systemctl is-active crio`, `findmnt /var/mnt/image-store` (9p, ro), `sudo crictl images | wc -l`, `journalctl -u crio`. On the host, `qm config <vmid> | grep ^args` and `df -h /srv/image-store`. CRI-O's journal, info lines included, is in Loki as `{job="node-runtime-journal", unit="crio.service"}`. A stopped CRI-O shows as `NodeNotReady`.
- **Back to containerd**: set `runtime = "containerd"`, bump `generation` and rebuild with the script; the new VM has no `args`. Then drop the VMID from `image_store_vmids`.

### Measured on k8s-node5 against k8s-node4 (2026-12-31)

Time from pod create to container started, for an image the node did not hold (node4 pulled it through the caches; node5 read it from the store with its page cache and the host's dropped), median of 3, with the host HDD under 30% busy before each run. The node5 columns are the transports tried, each run back to back:

| Image | Size | containerd, node4 | virtiofs | read-only block | 9p, cache=readahead |
|---|---|---|---|---|---|
| coredns | 79 MB | 3.4 s | 2.7 s | 3.2 s | 3.5 s |
| sftpgo | 168 MB | 3.8 s | 3.1 s | 3.8 s | 2.8 s |
| langfuse | 745 MB | 11.4 s | 2.7 s | 3.4 s | 3.4 s |
| byparr | 2.6 GB | 48.3 s | 2.8 s | 3.6 s | 2.4 s |
| ten images at once, 4.6 GB | | 52.3 s (24-57) | 12.2 s (12-13) | 9.2 s (9-10) | 5.3 s (5-6) |

The store held 222 images in 76 GB after the first fill (`scripts/image-store-fill`, 50 min at the 30 MB/s cap). A rebuilt node5 went from VM start to Ready in about 90 s and had its pods running 3 min after uncordon. Before SELinux was turned off in CRI-O, the burst took 30 s on node5 and langfuse 7 s.

## Build a worker

1. Pick a free VMID, IP and MAC, and add an entry to `local.workers` in `stacks/k8s-flatcar-workers/main.tf`. Its `roles` give the kubelet the role labels at registration (`local.role_labels`); keep them equal to the owning stacks' lists (`stacks/proxy`, `stacks/woodpecker`, `stacks/claude-agent-service`).
2. Add the node to the lists that name every worker:
   - `stacks/proxmox-csi/modules/proxmox-csi/main.tf` (`k8s_nodes`) and `stacks/proxmox-csi/ghost-reconcile.tf` (`NODES`);
   - `playbooks/reboot-boot-order.yml` (order 20; the last worker by VMID carries `up: 60`);
   - `stacks/phpipam/files/devices.yaml`;
   - `playbooks/devvm.yml`, the Traefik node addresses in the nftables filter;
   - `playbooks/files/opnsense/haproxy.yml`, the four `mailserver_nodes_*` pools, then `playbooks/opnsense.yml --tags haproxy -e opnsense_allow_production=true`;
   - `.claude/reference/proxmox-inventory.md`.
3. `homelab tf apply k8s-flatcar-workers`. The first boot runs Ignition, downloads the sysext, reboots once (to remove `flatcar.autologin`) and joins: about 90 s from VM creation to Ready.
4. Check: the node is Ready, `kubectl get csinode <node>` reports `csi.proxmox.sinextra.dev` count 20, and `kubectl get pods -A --field-selector spec.nodeName=<node>` shows every DaemonSet pod Running.

## When to rebuild

Ignition runs once, at a worker's first boot, so whatever it sets changes only with a rebuild. Upgrades do not need one.

| Change | How it reaches a worker |
|---|---|
| Kubernetes patch or minor version | In place: the k8s-version-upgrade chain swaps the kubernetes sysext and reboots the node |
| Flatcar OS release | In place: `update-engine` writes the passive `/usr` partition, kured reboots the node |
| kubelet configuration (`kubelet-config` ConfigMap) | At the next Kubernetes upgrade (`kubeadm upgrade node`), or a rebuild. To apply it sooner, one worker at a time: `ssh core@<ip> 'sudo kubeadm upgrade node phase kubelet-config && sudo systemctl restart kubelet'`, then read `/api/v1/nodes/<node>/proxy/configz`. Running pods keep running. Add `--dry-run` first to see the file it would write |
| CPU or memory | Terraform updates the VM; it takes effect at the next reboot. On a CRI-O worker, run `playbooks/pve-host.yml --tags image-store` after a memory change ("CRI-O and the shared image store") |
| Anything in the Butane config: network, sysctls, `runtime`, containerd or CRI-O config and mirrors, journald, `data_binds`, units, SSH keys, kubelet flags and labels, kernel arguments | Rebuild |
| Disk size or storage (the VM ignores disk changes) | Rebuild |
| A failed SSD or data disk, a broken filesystem, a failed join | Rebuild |
| `flatcar_version` | Only new builds; running workers keep updating themselves |

A rebuild writes about 15 GB to the SSD (importing the 13.2 GB image writes its zeros too, then the first boot) and re-pulls every image the worker runs.

## Rebuild pending workers

A Butane change never rebuilds a worker by itself: CI only rewrites its Ignition snippet. Each worker's VM description records the fingerprint of the Ignition it was built from (`local.ignition_fingerprint`: the rendering without its bootstrap token and kubernetes sysext, which change without a rebuild). The output `rebuild_pending` lists every worker built from another fingerprint, or before 2026-12-29, when the record began.

- **See it**: `cd stacks/k8s-flatcar-workers && ../../scripts/tg output rebuild_pending`. `homelab tf plan k8s-flatcar-workers` shows it under "Changes to Outputs" when a change moves it, and every CI apply prints it.
- **Change Butane, do not rebuild**: land the change and say in the runbook that it takes effect at the next rebuild. Changes from several sessions then add up, and one pass brings each of them to every worker with one rebuild each.
- **The pass**: from a `homelab work start` worktree, run `scripts/flatcar-rebuild-worker <node>` for each listed worker, one at a time. It does "Rebuild a worker" (below) end to end, claims `stack:k8s-flatcar-workers`, and does nothing for a worker that is not listed. Start with the worker that runs the fewest pods: each rebuilt worker then takes the next one's pods, and the script pre-pulls their images only onto workers already rebuilt, which keep them. A worker drops off the list when its new VM is created. The first pass (2026-12-29) took about 3 h for four workers, mostly CI queueing and image pulls.

## Rebuild a worker

For a row above that says rebuild.

1. `homelab node drain <node> --dry-run` names the nodes that take the pods. A node that takes many pulls their images one at a time (the kubelet's `serializeImagePulls`), so pull them there first: `ssh core@<ip> sudo crictl pull <image>` for each image the drained node's pods use, a few at a time. Do not `kubectl cordon` the node by hand first: on the node holding a CNPG primary, a cordon makes CNPG switch over at once, before the drain's own switchover.
2. `homelab node drain <node>`. The drain moves the pods off, so Proxmox CSI detaches their volumes.
3. `kubectl delete node <node>`. kubeadm refuses to join a name whose Node is still Ready.
4. Bump the worker's `generation`, commit, and `homelab tf apply k8s-flatcar-workers`. Terraform destroys the VM and its two disks (the PVC disks belong to VMID 9999 and PVE frees only the VM's own volumes), mints a new bootstrap token and builds the VM again, at the cluster's current Kubernetes version (read from `kubeadm-config`). About 2.5 min from apply to Ready. Bump the generation in its own apply: a targeted apply that moves it first leaves the VM to be updated in place instead of replaced.
5. As soon as the new Node exists (it registers NotReady, which takes no pods), `kubectl cordon <node>`. It holds no CNPG primary yet, so the cordon moves nothing. Wait until `kubectl get csinode <node>` lists `csi.proxmox.sinextra.dev` and every DaemonSet pod on the node runs, then `homelab node uncordon <node>`, which also releases the drain's claim. `ssh-keygen -R <ip>`: the new VM has a new host key.
6. `ansible-playbook -i playbooks/inventory.ini playbooks/reboot-boot-order.yml`: the new VM has no `startup` order (PVE needs `Sys.Modify` on `/` to set it, which the stack's token lacks). `--check` does not show this: the step that sets it is a command, which check mode skips.
7. After 10 min, `boot-images-sync` has copied the boot-critical layers (`journalctl -u boot-images-sync`); the next boot starts them from the SSD.

The kubelet registers the Node with Proxmox CSI's topology labels and `max-volume-attachments` (`local.node_labels`), so without step 5 the scheduler places PVC pods on the rebuilt node at once. They cannot start yet. Until `proxmox-csi-plugin-node` runs there, which took about 4 min after registration on k8s-node4, their volumes fail with `FailedAttachVolume ... CSINode <node> does not contain driver csi.proxmox.sinextra.dev`, and the attach retries back off for up to 10 min. After that, the node's empty image cache pulls images one at a time. On the k8s-node4 rebuild (2026-12-29), PVC pods stayed Pending for 20-25 min and fired `PodStuckPending` and `PodsStuckContainerCreating`. Both recovered without action. The drain does not fire `KubeletRunningContainersDrop`: the rule skips a node cordoned in the last 30 min, or one that kube-state-metrics has not reported in the last 3 min. A cold boot without a drain still fires it. For 30-40 min after a rebuild, these two alerts on the rebuilt node are expected: check that its `Pulled` events still advance before treating them as broken. The single-replica ClickHouses (rybbit, claude-sessions), what waits on them (event-pipeline, netsec-vector, langfuse) and the reels worker are down from the drain until the rebuilt node takes them back, 20-45 min; their alerts are inhibited by `NodeMaintenanceInProgress`, then `NodeRebuildInProgress` while the Node is deleted, then `RecentNodeReboot`, so they notify only if still down an hour after the node rejoined. The same three alerts inhibit `DeploymentReplicasMismatch` and `IngressRouteNoBackend`, which the returning nice-to-have deployments (and the routes in front of them) fire while they wait for the node and its cold image pulls.

## Upgrade Kubernetes

Automatic. The k8s-version-upgrade chain upgrades Flatcar workers with the Ubuntu ones, one node at a time, and tells them apart by the `osImage` the kubelet reports. On a Flatcar worker it runs `scripts/update_k8s_flatcar.sh` over SSH instead of `update_k8s.sh`:

1. download `kubernetes-v<version>-x86-64.raw` into `/opt/extensions/kubernetes` and check it against the bakery's `SHA256SUMS`;
2. run that version's `kubeadm upgrade node` from the image, mounted read-only;
3. point `/etc/extensions/kubernetes.raw` at it, keep the previous image, delete older ones;
4. reboot 5 s later. The boot merges the new kubelet; the chain uncordons the node once the new boot is Ready at the target version, 79 s after the script started on k8s-node6.

No live `systemd-sysext refresh`: run from a shell, it also covered `/opt` with an empty overlay, hiding `/opt/extensions` and `/opt/bin` until the next boot. Preflight holds the whole upgrade while the target's extension is not in the bakery's `SHA256SUMS`: the bakery builds daily and has skipped releases (1.35.7). Rollback: run the script with the previous version, which is still on the disk. The chain logs in as `wizard` with its own key (Vault `secret/k8s-upgrade` `ssh_key_pub`), which Ignition installs.

## The GPU node

`k8s-node1` (VMID 201) carries the Tesla T4 (host PCI `0000:06:00.0`). Its entry in `local.workers` adds four keys to a general worker's:

| Key | Value | Why |
|---|---|---|
| `flatcar_version` | `4890.1.0` (Beta) | The first release with the NVIDIA 580 extension, NVIDIA's long-term branch. Stable 4757 ships 535, 550 and 570, and 570 had its last NVIDIA release in 2026-01. Every GPU workload uses CUDA 12.x (12.8 at most), which 580 runs. |
| `nvidia_sysext` | `nvidia-drivers-580-open` | Written to `/etc/flatcar/enabled-sysext.conf`. The first boot downloads the extension, and update-engine fetches the one built for each new OS release. `nvidia.service` (Flatcar's own unit, enabled here) loads the modules, makes `/dev/nvidia*` and runs `nvidia-smi` at every boot. |
| `hostpci` | `0000:06:00.0` | The worker token may not set a raw PCI device (only `root@pam` may), so Terraform creates the VM stopped and `playbooks/pve-host.yml --tags worker-gpu` (`worker_hostpci`) adds `hostpci0` before the first start. |
| `journald_persistent` | `true` | The journal stays on disk across boots, kept from the Ubuntu node: the 2026-12-30 ACPI shutdown investigation needed the previous boot's log. |

A worker built from a Beta image follows Beta unless told otherwise, so Ignition writes `GROUP=stable` to `/etc/flatcar/update.conf` for it. The update server never offers a downgrade, so node1 stays on 4890.1.0 until Stable ships a newer release, then follows Stable. Check the extension still exists for a new release before it reaches the node: `https://stable.release.flatcar-linux.net/amd64-usr/<version>/` lists `flatcar-nvidia-drivers-580-open.raw`. Without it, `nvidia.service` falls back to building a driver from source at boot.

The GPU Operator (`stacks/nvidia`) runs with `driver.enabled=false` and installs its container toolkit in `/opt/nvidia-toolkit`, because `/usr` is read-only on Flatcar. For CRI-O the operator mounts `/usr/share/containers/oci/hooks.d` into the toolkit pod, a path it hardcodes outside OpenShift; Ignition adds the directory with the directory extension `/var/lib/extensions/gpu-operator-crio-hooks`, because without it the toolkit pod fails with `CreateContainerError` ("read-only file system"). The toolkit writes nothing there: it configures CRI-O through `/etc/crio/crio.conf.d/99-nvidia.conf`. The extension sits under `/var`, not `/etc/extensions`: `/etc` is an overlay on Flatcar, and a layer on it takes `/usr` to overlayfs's stacking limit, so the driver's module helper cannot mount its own overlay on `/usr/lib/modules` (`overlayfs: maximum fs stacking depth exceeded` in `dmesg`) and `nvidia.service` fails. The image also ships an empty `/etc/flatcar/update.conf`, so the `GROUP=stable` file overwrites it; without `overwrite`, Ignition fails the first boot. The kubelet registers the node with `gpu=true` (`local.role_labels`), which llama-cpp selects on; gpu-feature-discovery adds `nvidia.com/gpu.present`.

**Rebuild it** like any worker. `scripts/flatcar-rebuild-worker k8s-node1` passes the PCI device. Drain with `homelab node drain k8s-node1 --accept-pending`: no other node has a GPU, so without the flag the drain refuses, and the GPU services stay down until the node is back, about 30 min.

**Check it**: `ssh core@10.0.20.101 nvidia-smi` names the T4 and driver 580; `systemd-sysext list` shows `nvidia-drivers-580-open`; `stacks/nvidia/verify.sh` passes.

## OS updates

`update-engine` (stable channel) installs each new Flatcar release into the passive `/usr` partition and creates `/run/reboot-required`. The kured sentinel gate and kured then reboot the node in the 02:00-06:00 London window, as for the Ubuntu nodes; `locksmithd` is masked. `flatcar_version` in the stack only sets the image a new build starts from. To move it, take the sha512 from the release's `flatcar_production_proxmoxve_image.img.DIGESTS.asc` after `gpg --verify` against the Flatcar image signing key (fingerprint in `scripts/flatcar-image-upload`).

## Debug

- **SSH** as `wizard` or `core` with Viktor's key. The journal is in RAM: `sudo journalctl -b`. First boot: `sudo journalctl -t ignition`.
- **Serial console**: `qm terminal <vmid>` on the host shows kernel messages; there is no autologin.
- **VGA console**: systemd's status lines and the emergency shell go to `tty0`, the last `console=`. Capture it on the host with `echo "screendump /root/<vmid>.ppm" | qm monitor <vmid>`.
- **Boot time**: `systemd-analyze` and `systemd-analyze critical-chain kubelet.service`.

## Constraints and why

- **The data disk has no discard.** QEMU counts discards against the disk's 60 MB/s write cap: mkfs's default discard pass over 256 GB took over 40 minutes, stalled udev and timed out `/usr` at the first pilot boot. The filesystem is made with `-E nodiscard,assume_storage_prezeroed=1`, the disk has `discard = "ignore"`, and the thin volume keeps its high-water mark (at most 256 GB per worker).
- **The data disk commits its journal every 60 s** (`var-mnt-data.mount`, `Options=noatime,commit=60`), as the SSD root (`root-remount.service`) and the Ubuntu nodes do. With ext4's default of 5 s, each timer commit re-dirtied 40-50 metadata blocks that writeback then wrote home: 2.3-5.3 HDD writes/s per worker. A crash loses up to 60 s of metadata that no program fsynced. Ignition writes the unit, so a worker built before 2026-12-29 keeps the 5 s commit until its next planned rebuild; `findmnt -no OPTIONS /var/mnt/data` on the node shows `commit=60` once it has it. Do not rebuild for this alone: a rebuild costs about 15 GB of SSD writes and a 30-60 min burst of image pulls on the HDD.
- **The token's grant is on a pool.** PVE deletes a VM's `/vms/<id>` ACLs when it destroys the VM, so the worker token (`terraform-workers@pve!tf`, `playbooks/pve-host.yml` tag `workers-tf`) has its role on pool `k8s-flatcar-workers`. The VMs carry no tags: `create_vm` checks tag rights on `/vms/<id>` without the pool and returns 403.
- **The VM ignores disk changes after creation.** Proxmox CSI hotplugs PVC disks as `scsi2`-`scsi30`, and the provider deletes every disk its plan does not name when it changes the disk list.
- **The stack's SSH key is root on the host.** PVE's upload API does not take snippets, so the provider writes the Ignition snippet over SSH.
- **A container needs a memory limit of at least about 8 MiB.** runc's init process runs in the container's cgroup before it execs the container's program, and on Flatcar it takes about 6 MB. `sysctl-inotify`'s 4Mi pause container could not start until its limit went to 16Mi.

## Measured on k8s-node4, a loaded worker (2026-12-29)

A clean `qm shutdown` and `qm start` with its 83 running pods left on it, as a host restart does, before the boot-critical images had SSD copies.

| Event | Time from `qm start` |
|---|---|
| `qm shutdown` (the kubelet stops every pod first; their controllers start replacements elsewhere) | 106 s before |
| PVE writes the cloud-init ISO, VM starts | 8 s |
| OS booted (kernel 5.3 s, initrd 6.3 s, userspace 15.6 s) | 36 s |
| Node Ready | 50 s |
| calico-node `ebpf-bootstrap` runs (65 s from container start to its first log line) | 2 min 11 s |
| `install-cni` done (18 to 43 s per CNI binary: it checksums each one from the image) | 3 min 29 s |
| `network-unavailable` taint gone, node takes pods | 3 min 44 s |
| Cluster down to 3 Pending pods, all slow app starts | 5 min 33 s |

The data disk read 4 to 7 MB/s at 29 to 63 ms per read, far under its 60 MB/s cap: seeks on the shared HDD were the limit, with the host's HDD 72 to 79% busy while the cluster restarted the displaced pods. The pods that moved stay where they went (k8s-node2 reached its 110-pod limit, node4 came back with 28); the hourly descheduler spreads them again. The test fires `KubeletRunningContainersDrop` (critical) and `RecentNodeReboot` (info).

The same test with the boot-critical layers on the SSD (a hand-built prototype of `boot-images-sync` and `boot-images-bind`, 37 pods on the node, host HDD 51% busy against 72-79% in the first run):

| Event | Time from `qm start` |
|---|---|
| OS booted (kernel 4.9 s, initrd 5.8 s, userspace 11.6 s) | about 22 s after the VM started |
| Node Ready | 40 s |
| calico-node init containers (`ebpf-bootstrap` 1 s, `cni-plugins` under 1 s, `install-cni` 2 s) | done at 45 s |
| `network-unavailable` taint gone, node takes pods | 69 s |
| Cluster down to 1 Pending pod, a slow app start | 131 s |

In the first 85 s the SSD served 1.24 GB at 0.7 ms per read and the HDD data disk 0.68 GB at 24 ms.

After the rebuild that installed the two units (generation 2), back-to-back power-cycles of k8s-node4 with about 20 pods on it, once as built and once with `boot-images-bind` disabled, the host HDD 22-50% busy in both:

| From `qm start` | SSD copies | HDD only |
|---|---|---|
| Node Ready | 63 s | 52 s |
| calico-node init (`ebpf-bootstrap`, `cni-plugins`, `install-cni`) | 1 s, under 1 s, 5 s | 10 s, under 1 s, 8 s |
| `network-unavailable` taint gone | about 80 s | about 90 s |

On a lightly loaded HDD the copies save about 10 s; the 2 min 54 s gap of the first test came from reading the same layers, and `/opt/cni/bin`, from an HDD 72-79% busy. A host restart boots every VM from that HDD at once, which is the case the copies are for; it has not been measured.

## Measured on the pilot k8s-node6 (2026-12-28)

| Event | Time |
|---|---|
| Cold power-on (`qm start`) to Ready | 31 s (4 s of it PVE writing the cloud-init ISO) |
| Firmware, GRUB, kernel, initrd, userspace | 4.9 s, 4.6 s, 4.0 s, 5.6 s, 8.1 s |
| `systemctl reboot` to Ready, drained node | 68 s, of which about 41 s is the kubelet's graceful shutdown |
| Rebuild, apply to Ready | 139 s |
| Ubuntu worker on the HDD, for comparison | the kernel starts 72 s after power-on (a clone of k8s-node5, 2026-12-28) |
| Cold power-on to Ready with containerd's database on the HDD | 35 s, 1,064 HDD reads before Ready (34 s and 1,412 with it on the SSD) |
| Kubernetes upgrade in place (sysext swap and reboot), drained node | 79 s to Ready and 165 MiB of SSD writes with the download; 43 s and 18 MiB for a rollback to the image still on disk |
| SSD writes, freshly built node, 30 min | 14 KiB/s with containerd's database on the HDD (2,318 transactions); 50 KiB/s with it on the SSD (1,817 transactions); before any bind, 30 KiB/s plus 1.6 times every pulled byte |
