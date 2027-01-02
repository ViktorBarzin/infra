# Physical nodes

A Physical node is a Kubernetes node on its own hardware. Its secrets are on an encrypted State volume. The State volume opens only when the node can reach its Tang server in Sofia. The decision is ADR-0045. The terms are in `GLOSSARY.md`.

| Part | Where |
|---|---|
| Playbook | `playbooks/physical-node.yml`, group `physical_nodes` in `playbooks/inventory.ini` |
| Per-node settings | `playbooks/host_vars/<node>.yml` |
| Tang servers | `stacks/tang/main.tf`, one per node |
| Tang keys | Vault `secret/tang-<node>`: `sig.jwk`, `exc.jwk` (ESO copies every key of this path into the Tang pod) |
| Recovery passphrase | Vault `secret/physical-node-recovery-<node>`: `recovery_passphrase`, kept apart so it never reaches the Tang pod |
| Wi-Fi network | Vault `secret/wifi-<site>`: `ssid`, `psk` |
| Tether | `/usr/local/sbin/physical-node-tether`, source `playbooks/files/physical-node/` |

The first Physical node is `dell-worker`, the Dell Precision 5530 in London. It is an Opportunistic worker and a T3 **Linked environment** (ADR-0071), off by default: `homelab precision on|off|status` switches it ("The Linked environment", below).

## How the node is built

- The OS root is not encrypted. The State volume is a LUKS2 partition, mounted at `/var/lib/state`.
- These paths are bind mounts from `/var/lib/state/<name>`: `/etc/kubernetes`, `/var/lib/kubelet`, `/var/lib/containerd`, `/etc/cni/net.d`, `/var/lib/calico`, `/var/log/pods`, `/var/log/containers` and `/opt/actions-runner`.
- Each mountpoint is an empty directory with the immutable flag (`chattr +i`). When the volume is closed, nothing can write there on the plain root.
- `containerd.service` and `kubelet.service` have `RequiresMountsFor=` on all the bind mounts. They do not start while the volume is closed.
- journald keeps logs in memory. rsyslog and apport are removed. Core dumps, swap, suspend and hibernate are off. The lid switch does nothing. `/tmp` is a tmpfs.
- The node has the taint `node-role.viktorbarzin.me/opportunistic=true:NoSchedule`. Only pods that tolerate it run there.
- A laptop with `battery_charge` in its host_vars holds its battery between `start` and `stop` percent: the BIOS "Custom" charge setting, through Dell's `dell-wmi-sysman`. It is a BIOS setting, so it applies under every OS on the disk. The BIOS admin password is in Vault `secret/physical-node-bios-<node>`, key `admin_password`; the playbook reads it only when the BIOS differs.
- `/etc/modules-load.d/physical-node-k8s.conf` loads `overlay`, `br_netfilter` and `nf_conntrack` at boot. kube-proxy exits at start without `nf_conntrack`.
- A node away from VLAN 20 sets `calico_ipv6_address` in its host_vars. The playbook puts that address on the dummy interface `k8s-v6` (`/etc/netplan/61-physical-node-calico-ipv6.yaml`, `optional: true` so the boot does not wait for it). calico-node does not start without an IPv6 address inside `nodeAddressAutodetectionV6`. The address is in the Site's own /64 (dell-worker: `2001:470:5a7f:8::20`), which OPNsense sends over the site tunnel. `calico_ipv6_link` puts a static link-local address (`fe80::8:20`) on the Wi-Fi interface, which the Site router routes the address to, and routes Sofia's /48 via the router's link-local address, with the Calico address as source; the Wi-Fi netplan file keeps both, and the playbook adds them live with `ip`. IPv6 pod traffic then crosses sites in Calico's IPv6 VXLAN. Until 2027-01-01 the address was `2001:470:5a7f:20::8:20`, inside VLAN 20's on-link /64: Sofia nodes looked for it on their own link, Felix skipped VXLAN, and no IPv6 reached the node. Calico runs without BGP (`bgp = "Disabled"` in `stacks/calico`), so no session waits for the address. With BGP on, the node-to-node mesh tried to peer every node with it over IPv6, those sessions never came up, and a Sofia node whose calico-node restarted kept its `network-unavailable` taint.

## How the unlock works

1. At boot, systemd reads `/etc/crypttab`: `state UUID=<uuid> none luks,_netdev,nofail`.
2. `_netdev` puts the unlock after `network-online.target`, in `remote-cryptsetup.target`.
3. systemd asks for a password. `clevis-luks-askpass.path` sees the question and answers it with a key from Tang. It tries again until Tang answers.
4. `nofail` lets the boot finish without the volume. SSH works when Tang is down.
5. When the volume opens, systemd mounts it and the bind mounts, and containerd and kubelet start.

If the mounts time out before Tang answers, the Tether mounts them and starts containerd and kubelet.

## How the Tether works

`physical-node-tether.timer` runs `physical-node-tether` once a minute. Each run asks Tang for `/adv`.

| Tang | State volume | The Tether does |
|---|---|---|
| answers | open and mounted | nothing |
| answers | open, not mounted | mounts it and the bind mounts, starts containerd and kubelet |
| answers | closed | `clevis luks unlock`, mounts, starts containerd and kubelet |
| answers | boot unlock still running | nothing; Clevis finishes it |
| no answer for less than 10 minutes | any | records the time of the first failure in `/run/physical-node-tether/first-failure` |
| no answer for 10 minutes | open | stops kubelet and containerd, removes the pods, unmounts, closes the volume |

Read what it did:

```sh
journalctl -u physical-node-tether --since -1h
```

The Tether starts a unit only when it has just opened or mounted the volume. A kubelet that you stopped stays stopped.

## Offline and back

An Opportunistic worker that is off is not in the cluster. The CronJob `opportunistic-nodes/remove-offline` (`stacks/opportunistic-nodes`) runs every 5 minutes when it is not suspended. It is suspended since 2026-12-05. Planned maintenance (ADR-0053, `docs/plans/2026-12-21-planned-maintenance-failover-design.md`) keeps it suspended: dell-worker is off between windows, and its Node object must stay, NotReady, so that `homelab maintenance check` finds it. When it runs, it deletes the Node object of an Opportunistic worker when both are true:

- the node is not Ready;
- kubelet has not renewed the node's Lease in `kube-node-lease` for 15 minutes.

The node's Pending DaemonSet pods and its Lease go with it. A NotReady node with a live kubelet stays, because a running kubelet does not register again.

When the machine boots, kubelet registers the node again. kubeadm wrote the label and the taint into `/var/lib/kubelet/kubeadm-flags.env` (`--node-labels`, `--register-with-taints`), so the new Node object has both before a pod can schedule. calico-node writes its annotations again.

A tunnel outage on a running machine: after 10 minutes without Tang the Tether stops kubelet; after 15 minutes the CronJob deletes the node. When the tunnel returns, the Tether starts kubelet, and kubelet registers the node.

Read what the CronJob did:

```sh
kubectl -n opportunistic-nodes logs job/$(kubectl -n opportunistic-nodes get jobs -o name | tail -1 | cut -d/ -f2)
```

## Add a machine

PXE provisioning comes later (ADR-0045). For now, install by hand.

1. **Install Ubuntu 26.04.** Make a separate partition for the State volume. Give it the GPT name `<node>-state`, for example `sgdisk -c 10:dell-state /dev/nvme0n1`. Do not put a filesystem on it. Make the user `wizard` with your SSH key. A machine with no wired port gets Ubuntu by `debootstrap`. A `debootstrap` older than 26.04 has no `resolute` script: give `/usr/share/debootstrap/scripts/gutsy` as the fourth argument, the script every Ubuntu release uses. Write the Wi-Fi file as `/etc/netplan/60-physical-node-wifi.yaml`, the name the playbook manages, so it replaces the file.
2. **Give the machine a fixed address.** Add a static DHCP lease on the Site router.
3. **Make the Tang keys.** Run this on the devvm. The keys stay in memory until Vault has them.

   ```sh
   node=dell-worker
   img=docker.io/padhihomelab/tang@sha256:3a9a5b1d07c70e97d6a3b56919acedf2abcd6b5e9ded132531123c719e0b267e
   d=$(mktemp -d -p "$XDG_RUNTIME_DIR")
   docker run --rm --entrypoint jose "$img" jwk gen -i '{"alg":"ES512"}' > "$d/sig.jwk"
   docker run --rm --entrypoint jose "$img" jwk gen -i '{"alg":"ECMR"}' > "$d/exc.jwk"
   vault kv put "secret/tang-$node" sig.jwk=@"$d/sig.jwk" exc.jwk=@"$d/exc.jwk"
   rm -r "$d"
   ```

4. **Add the Tang server.** Add the node to `local.nodes` in `stacks/tang/main.tf`, with a free MetalLB IP and the Site LAN in `source_ranges`. Commit, then `homelab tf apply tang`. From the new machine, `curl -sf http://<lb_ip>/adv` must return JSON.
5. **Store the Wi-Fi network**, once per Site. Write `{"ssid": "...", "psk": "..."}` to a file in `$XDG_RUNTIME_DIR`. Then run `vault kv put secret/wifi-<site> @<file>` and remove the file.
6. **Declare the node.** Add it to `[physical_nodes]` in `playbooks/inventory.ini`. Copy `playbooks/host_vars/dell-worker.yml` to `<node>.yml` and change the values. `state_device` is `/dev/disk/by-partlabel/<node>-state`. Give a node away from VLAN 20 a `calico_ipv6_address` in its Site's /64 of Sofia's HE /48 (London: `2001:470:5a7f:8::/64`) and a `calico_ipv6_link`, never an address inside VLAN 20's `2001:470:5a7f:20::/64`. A new Site's /64 also needs: its range in `nodeAddressAutodetectionV6` (`stacks/calico`), on OPNsense's `wg0` and the Site peer's allowed IPs (`playbooks/files/opnsense/wireguard.yml`) with pass rules in `filter.yml`, the routes on the Site router (London: `scripts/london-flint/provision.sh`), and a row in `stacks/phpipam/files/phpipam_import.py`.
   A node behind the WireGuard tunnel also needs a per-node pod MTU: a FelixConfiguration `node.<node>` in `stacks/calico/main.tf` with `vxlanMTU` and `vxlanMTUV6` at 1280. Below 1280, Linux turns IPv6 off on the pod interface and no pod starts ("failed to disable DAD for eth0"). The tunnel MTU must be at least 1350 for IPv6 pod traffic to cross it (`docs/architecture/vpn.md`, "MTU").
7. **Claim the node:** `presence claim node:<node> --purpose "provision Physical node"`.
8. **Run the playbook as a dry run, then for real.** Run from the main checkout of the infra repo.

   ```sh
   ansible-playbook -i playbooks/inventory.ini playbooks/physical-node.yml --limit <node> --check --diff
   ansible-playbook -i playbooks/inventory.ini playbooks/physical-node.yml --limit <node>
   ```

   A dry run on a new machine skips the steps that need earlier ones, so it shows less than the real run.

   The playbook formats the State partition only if it holds nothing. If it holds a filesystem that can go, add `-e state_volume_wipe=true`.

9. **Reboot the node.** The boot unlock, `/tmp`, the lid setting, the Wi-Fi file, the NVIDIA module and the kubelet settings start at this boot.
10. **Check the result.**

    ```sh
    kubectl get node <node> -o wide        # Ready, with the taint and the labels
    ssh <node> 'lsblk -f; findmnt /var/lib/kubelet; systemctl status physical-node-tether.timer'
    ssh <node> 'journalctl -b -u systemd-cryptsetup@state -u clevis-luks-askpass'
    ```

11. **Run the dry run again.** It must report `changed=0`. Anything else is drift.
12. **Release the claim:** `presence release node:<node>`.

## Test the Tether

Do this on a node that runs nothing important. It stops all pods on the node.

1. Block Tang on the node: `sudo iptables -I OUTPUT -d <tang_ip> -j REJECT`.
2. Wait 11 minutes. `journalctl -u physical-node-tether` must show "State volume closed". `lsblk` must show no `state` mapping.
3. Remove the block: `sudo iptables -D OUTPUT -d <tang_ip> -j REJECT`.
4. Within 2 minutes the journal must show "State volume in use again". The node must become Ready.

## Open the volume without Tang

Use this when Tang is lost and the node must start.

```sh
vault kv get -field=recovery_passphrase secret/physical-node-recovery-<node>     # on the devvm
sudo cryptsetup open /dev/disk/by-partlabel/<node>-state state # on the node; type the passphrase
sudo mount /var/lib/state && sudo mount -a
sudo systemctl start containerd kubelet
```

The Tether closes the volume again after 10 minutes without Tang. Stop it first: `sudo systemctl stop physical-node-tether.timer`. Start it again when Tang is back.

## During a Maintenance window

`dell-worker` hosts the **Island** in a **Maintenance window** (`docs/runbooks/maintenance-window.md`). Three settings exist for it.

- **The Tether pauses.** `homelab maintenance start` runs `systemctl stop physical-node-tether.timer` on the node over SSH. Tang in Sofia goes off with the R730, and the State volume must stay open. `homelab maintenance end` starts the timer again. Keep the recovery passphrase offline before a window: if the volume closes, Vault is off and cannot give it to you.
- **Eviction is near zero.** `kubelet_node_overrides` in `playbooks/host_vars/dell-worker.yml` sets `evictionHard` to `memory.available: 100Mi` and 1% for `nodefs.available`, `nodefs.inodesFree`, `imagefs.available` and `imagefs.inodesFree`. Node-pressure eviction then does not remove a **Twin**, which cannot be recreated while the API is off. All five signals are set, because a partial `evictionHard` sets the missing signals to zero. `playbooks/k8s-node-tuning.yml` merges the override after the cluster-wide keys. The cluster ConfigMap stays cluster-wide, so a kubeadm upgrade drops the override. Run the physical-node playbook again after every upgrade of the node.
- **local-path volumes live on the State volume.** The `local-path-config` ConfigMap maps `dell-worker` to `/var/lib/state/local-path`, not `/opt/local-path-provisioner`. Twin volume copies are then encrypted at rest. Its helper pod tolerates the Opportunistic worker taint.

Check the override on the node:

```sh
ssh wizard@192.168.8.20 'sudo grep -A6 evictionHard /var/lib/kubelet/config.yaml'
```

## The Linked environment

A node with `linked_environment` in its host_vars also runs a T3 server for one account, so a devvm user's agents can work there. `dell-worker` does this for wizard as `wizard-agent`. How it works: `docs/architecture/t3-precision.md`.

- **Power.** The node is off by default. `homelab precision on` switches its HA London plug on and waits for the node and T3; `homelab precision off` shuts it down and switches the plug off, and refuses while a T3 turn runs there or a Maintenance window is open or closing. Both hold the presence claim `host:dell-worker`.
- **Install or repair.** From the devvm, after `vault login -method=oidc` with an admin token: `ansible-playbook -i playbooks/inventory.ini playbooks/physical-node.yml --limit dell-worker --tags agent`. The account and its home bind mount need `--tags binds` too on a first run.
- **The home is on the State volume.** `/home/wizard-agent` is a bind mount of `/var/lib/state/home-wizard-agent`. The account's user manager, and T3 with it, starts only while it is mounted. The Tether stops `user@1001.service` along with kubelet and containerd before it closes the volume.
- **A t3os bump** arrives as a Renovate pull request on Monday. Merge it, then run the agent section as above.

## Rotate the Tang keys

Tang keeps a key whose file name starts with `.` for unlocks, but does not advertise it. Use this to move a node to new keys without downtime.

1. Read the secret into memory: `vault kv get -format=json secret/tang-<node> | jq .data.data > "$d/old.json"` (with `d` in `$XDG_RUNTIME_DIR`, as in "Add a machine").
2. Make a new `sig.jwk` and `exc.jwk` with the `docker run` commands from "Add a machine".
3. Write one secret with the new keys as `sig.jwk` and `exc.jwk`, the old keys as `.sig-old.jwk` and `.exc-old.jwk`. Use `vault kv put secret/tang-<node> @"$d/new.json"`.
4. Make ESO copy it now, and restart Tang:

   ```sh
   kubectl -n tang annotate externalsecret tang-<node> force-sync=$(date +%s) --overwrite
   kubectl -n tang rollout restart deployment tang-<node>
   ```

5. On the node, find the Tang slot and bind it to the new key: `sudo clevis luks list -d <state_device>`, then `sudo clevis luks regen -d <state_device> -s <slot>`.
6. Check the binding: `sudo clevis luks report -d <state_device> -s <slot>` must report no missing keys.
7. Write the secret again without the `.sig-old.jwk` and `.exc-old.jwk` keys. Force the sync and restart Tang again.
8. Reboot the node once to prove the unlock.
9. Remove the files: `rm -r "$d"`.

## After a theft

Do these steps in this order. Steps 1 and 2 stop the stolen disk from opening.

1. **Stop its Tang now.** `kubectl -n tang scale deployment tang-<node> --replicas=0`. This is a temporary step; step 3 makes it permanent.
2. **Delete its keys from Vault, with all versions:** `vault kv metadata delete secret/tang-<node>`. Keep `secret/physical-node-recovery-<node>` until the disk is wiped or recovered. Deleting the Vault secret alone is not enough: the Kubernetes Secret stays and Tang keeps serving it.
3. **Remove the node from `local.nodes` in `stacks/tang/main.tf`.** Commit, then `homelab tf apply tang`. This deletes the Deployment, the Service, the ExternalSecret and the Secret.
4. **Remove the node from the cluster:**

   ```sh
   kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --force
   kubectl delete node <node>
   ```

5. **Change the Wi-Fi password** of the Site. The plain root holds it.
6. **Forget the SSH host keys.** The plain root holds them, so a thief can pose as the node. Run `ssh-keygen -R <node_ip>` and `ssh-keygen -R <node>` on the devvm and on every machine that connected to it. Remove the node from `[physical_nodes]` and delete its `host_vars` file.
7. **Remove any GitHub runner registration** for the node in the repository settings.
8. **If the node is a Linked environment, revoke what its account held.** The volume protects them only while it is closed. Revoke the account's Vault token (`vault token revoke -accessor <accessor>`; `vault list auth/token/accessors` finds it), rotate the Pool Client key `client_key_<user>` in `secret/agent-pool`, and rotate the SSH, GPG, git and `gh` credentials of the user whose devvm set it got (`docs/runbooks/devvm-credentials.md`).

If the node was stolen while it was running, the volume was open. Then the kubelet client certificate in `/var/lib/kubelet/pki` was readable. Kubernetes cannot revoke a client certificate before it expires. The API server is reachable only from the Site LANs and the tunnel, so the certificate works only from there.

If the machine comes back, do not trust its OS. Install Ubuntu again and follow "Add a machine". The new install makes new SSH host keys.

## Remove a machine

1. If the machine is on, `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`, switch it off, and `kubectl delete node <node>`. If it is off, the node is already gone (`Offline and back`).
2. Remove it from `local.nodes` in `stacks/tang/main.tf` and apply. Delete `secret/tang-<node>`.
3. Remove it from `[physical_nodes]` and delete `playbooks/host_vars/<node>.yml`.

## Known limits

- **Versions.** The playbook installs containerd and kubeadm at the cluster's versions only on a new node. It does not upgrade a node. A node that was off during a `k8s-version-upgrade` run keeps its old kubelet; the playbook reports it. After an upgrade, run the playbook again to restore `kubelet_node_overrides`.
- **Labels and taints** apply at registration. The playbook reports a difference and changes nothing. A label added with `kubectl label` is lost when `remove-offline` deletes the node; put it in `node_labels` in `host_vars` and join again.
- **A node deleted under a running kubelet.** If the apiserver is unreachable for 15 minutes while Tang still answers, the Tether keeps kubelet running and the CronJob deletes the node. kubelet then reports `nodes "<node>" not found` and does not register again. Fix: `systemctl restart kubelet` on the machine.
- **GPU.** The node keeps a host NVIDIA driver (`gpu_driver`) and the labels `nvidia.com/gpu.deploy.driver=false` and `nvidia.com/gpu.deploy.container-toolkit=false`. The GPU Operator's DaemonSets tolerate only `nvidia.com/gpu`, so its device plugin does not run on a node with the Opportunistic worker taint.
- **Gates that wait for every node.** `kured-sentinel-gate` and the `k8s-version-upgrade` preflight skip nodes with the label `node-role.viktorbarzin.me/opportunistic`, so an Opportunistic worker that is off blocks neither (`docs/agents/nodes.md`).
- **IPv6 pods across Sites.** IPv4 and IPv6 pod traffic both reach a node away from VLAN 20 once its Site's /64 is routed (step 6). It depends on the site tunnel carrying 1350 bytes: on a smaller tunnel, full-size IPv6 pod packets are dropped, since IPv6 does not fragment in transit. A Sofia pod's first IPv6 packet over 1280 bytes to such a node is dropped while the Sofia node learns the tunnel's MTU from OPNsense; later ones fit.
- **Moving a node's Calico IPv6 address out of VLAN 20.** Felix on the other nodes cannot swap that node's pod-block route from the direct route over VLAN 20 to `vxlan-v6.calico`: the kernel rejects the new on-link route with `invalid argument`, because its gateway resolves through the old route on another device. calico-node logs `Encountered some errors when trying to update routes` for the block and retries forever. Once the new address shows in the node's `projectcalico.org/IPv6Address` annotation, delete the old route on each stuck node, `sudo ip -6 route del <block>/122 via <old address> proto 80`, and Felix adds its VXLAN route within a second.
- **No fragmentation.** The tunnel MTU is 1350 and the pod MTU 1280, so a full-size pod packet fits in IPv4 VXLAN (1330) and IPv6 VXLAN (1350).
- **Tang through the pod network.** Once kube-proxy runs on the node, the Tether reaches Tang's LoadBalancer IP through kube-proxy's rules and Calico, not straight through the tunnel. If calico-node fails on the node, the Tether sees no Tang, closes the volume after 10 minutes, and cannot reopen it while the old kube-proxy rules stay. A reboot clears the rules; the boot unlock runs before kube-proxy.
- **Other hostPath writers.** `calico-node` writes `/var/log/calico` on the plain root; `tetragon` writes its export file to `/run/tetragon-export` (tmpfs). Add a path to `state_binds` in the playbook if it holds secrets.
