# Recovery drill: Vault, terraform_state and etcd from their backups

The Tier-1 OpenTofu states live in the Postgres `terraform_state` database, and
their encryption key lives in Vault (transit key `tofu-state`). The drill
proves that the backups of those two bring infra management back, and that the
newest etcd snapshot restores. It runs on demand, on a throwaway VM that cannot
reach production, and leaves only a report.

## What it checks

| Step | Inside the drill VM | Passes when |
|---|---|---|
| 1. Isolation | Probes 15 production and internet endpoints, DNS and live Vault (`vault.viktorbarzin.me` at 10.0.20.203) | Nothing answers. Anything that answers stops the run before a restore |
| 2. Vault | Restores the newest raft snapshot into a new one-node Vault, unseals it with the emergency kit's key, makes a root token with `generate-root` | Vault is active and the token has policy `root` |
| 3. Postgres | Decrypts the newest `terraform_state` dump with the kit's offline age identity and restores it with `pg_restore` | The dump holds the stack schemas |
| 4. Tier-1 stacks | `scripts/tg state list` in every stack that is not Tier 0, repo at master, OpenTofu providers from an offline mirror, `VAULT_ADDR` and `PG_CONN_STR` pointed at the drill | Every stack with a state lists it |
| 5. etcd | Decrypts and decompresses the newest `etcd-snapshot-*.db.gz.age` (or an age-only `*.db.age` of 2026-12-26), `etcdutl snapshot restore`, starts a member on it | The member is healthy and serves the `vault` namespace |

Each step records PASS or FAIL and the run goes on, so one report shows every
failure. Tier 0 states are out of scope: they sit in git and open with the
Tier-0 passphrase (`restore-full-cluster.md`).

## The pieces

| Piece | Where | What it does |
|---|---|---|
| Orchestrator | `scripts/recovery-drill.sh`, run on the devvm | Claims `host:pve-r730`, checks that VLAN 99 is isolated, picks the newest artifacts, opens the emergency kit, builds the tools, creates the VM, waits for it, writes the report, destroys the VM |
| VM runner | `scripts/recovery-drill-vm.sh` | Runs once inside the VM (cloud-init `runcmd`) and powers it off. It refuses to run on any host not named `recovery-drill` |
| VM | VMID 9090 `recovery-drill`, 4 cores, 6 GiB, Ubuntu 24.04 cloud image | Disks on `local-lvm` (the HDD pool `pve/data`). Vault, Postgres and etcd keep their data in a 3 GiB tmpfs, because fsync on that pool can take seconds when the host is busy. One NIC on `vmbr1`, VLAN tag 99, address 10.99.99.10/24, no gateway, no DNS. No user, no SSH |
| Artifact disk | `virtio1`, label `DRILLART`, read-only | The three backup files, the tools (`bin/`), the Postgres rootfs (`pgroot.tar`), the provider mirror (`providers/`), master as git stores it (`repo.tar`, git-crypt files still encrypted), `manifest.env` |
| Secrets disk | `virtio3`, read-only, a tar in the PVE host's `/dev/shm/recovery-drill/` | The unseal key and the offline age identity. RAM only on the host and in the VM |
| Output disk | `virtio2`, label `DRILLOUT` | `report.txt`, `stacks.tsv`, `run.log` and server logs, read by the orchestrator after the VM stops |
| Report | PVE host `/srv/nfs/recovery-drill/recovery-drill-<UTC time>.txt` | No secrets. nfs-mirror copies it to sda and the Synology. Logs stay on the devvm in `~/.cache/recovery-drill/reports/<UTC time>/` |

Tools come from the images production runs: Vault from `hashicorp/vault` at
`local.vault_version` in `stacks/vault/main.tf`, Postgres from the image of the
`dbaas/postgresql-backup` CronJob (the `pg_dump` that wrote the dump), etcd
from the image of the etcd static pod. `tofu`, `terragrunt` and `age` are the
devvm's binaries. The provider mirror is the devvm plugin cache, cut to every
version a `terragrunt.hcl` pins (the root one, and the standalone stacks such
as `devvm` and `opnsense` that generate their own providers) and the newest
cached version of the rest.

## Isolation

The restored Vault still holds its database secrets engine, which rotates
static roles on its schedule. With a route to the live Postgres it would
change the live passwords. Three things keep the VM off production:

- `vmbr1` has no physical port. Only VM taps sit on it, and no port but the
  drill VM's carries VLAN 99.
- The PVE host has no interface on VLAN 99, so the VM has nothing to route
  through, whatever `ip_forward` says.
- No other guest uses tag 99.

The orchestrator checks all three on the host before it creates the VM and
again after it starts, and refuses to go on otherwise. Inside, the VM runner
probes before it restores anything. The report holds every check.

## Before a drill

1. Host memory: the VM takes 6 GiB. `ssh root@192.168.1.127 free -g`.
2. No other session holds the host: `presence peek host:pve-r730`. The script
   claims it and releases it at the end.
3. A warm OpenTofu plugin cache: `scripts/tg init -input=false` in any stack
   fills `~/.terraform.d/plugin-cache` with the pinned providers.
4. Vaultwarden unlocked for the kit passphrase: `homelab vault status`. Or
   type the passphrase from the paper copy into a 0600 file and pass
   `--passphrase-file`.
5. `kubectl` read access: the script reads the image names and compares the
   kit's unseal key with the live `vault-unseal-key` Secret.

## Run it

From the devvm, in the infra repo:

```bash
scripts/recovery-drill.sh
```

| Option | Default |
|---|---|
| `--kit FILE` | the Synology copy, `/volume1/Backup/Viki/emergency-kit/homelab-emergency-kit.age` |
| `--passphrase-file FILE` | Vaultwarden item "homelab emergency kit passphrase" |
| `--etcd-wait SECONDS` | `0`: no wait for an `etcd-snapshot-*.age`. Without one, the etcd step fails; the script never uses a plaintext snapshot |

`DRILL_VMID`, `DRILL_VLAN`, `DRILL_MEMORY`, `DRILL_CORES`, `DRILL_PARALLEL`
and `DRILL_TIMEOUT` (default 5400 s) override the defaults. The VM's progress
lines print as `vm:`. The exit code is 0 only when the report says `PASS`.

A run takes about 15 minutes: 5 to build the tools and fill the disks, then
about 9 in the VM, of which the Tier-1 stacks take about 4 (4 at a time, 188
stacks) and the etcd restore under a minute.

## Read the report

The header gives the result, the master commit, each artifact with its age,
where each secret came from, and the isolation checks. The Tier-1 table has one
row per stack:

| Result | Meaning |
|---|---|
| `PASS` | `state list` exited 0 and listed resources |
| `FAIL` | `state list` failed; the note holds its last error line. The stack's state does not come back from these backups |
| `EMPTY` | The dump holds a state for the stack and it lists no resources |
| `NO_STATE` | The dump holds no state for the stack: it was never applied, or it was added after the dump |

A stack's schema is its directory name, unless its own `terragrunt.hcl` sets
`schema_name` (`ha-fleet-sim` uses `ha_fleet_sim`). `tier1.schemas_without_stack`
lists schemas in the dump that no stack on master uses, such as a retired
stack's state.

## When it fails

- **A step fails inside the VM**: read `~/.cache/recovery-drill/reports/<run>/`:
  `run.log`, `serial.log`, `logs/vault.log`, `logs/server.log` (Postgres),
  `logs/etcd.log`, and `logs/stacks.tgz` with every stack's `state list`
  output and errors.
- **"the kit did not decrypt"**: wrong passphrase, or the kit file is damaged.
  The Mac holds a second copy (`restore-full-cluster.md`, "Emergency kit").
- **Unseal key differs from the live Secret**: the kit is stale. Rebuild it with
  `scripts/emergency-kit-build.sh` and run the drill again.
- **"provider ... is not in the plugin cache"**: run `scripts/tg init
  -input=false` in a stack that pins that version.
- **A stack fails with `Failed to resolve provider packages`**: the mirror
  lacks a version it needs. A stack that pins a provider in a file other than
  a `terragrunt.hcl` with a `# renovate: datasource=terraform-provider` line
  gets the newest cached version only.
- **"VMID 9090 belongs to ..."**: another guest took the ID; set `DRILL_VMID`.

## Clean up by hand

The script destroys the VM and deletes the secrets however it ends, and it
tears down a previous run's leftovers before it starts. After a `kill -9`, run
it again, or on the PVE host:

```bash
qm stop 9090; qm destroy 9090 --purge 1 --destroy-unreferenced-disks 1
umount /run/recovery-drill/art /run/recovery-drill/out 2>/dev/null
rm -rf /run/recovery-drill /dev/shm/recovery-drill /var/lib/vz/template/iso/recovery-drill-seed.iso
pvesm list local-lvm --vmid 9090    # should list nothing
```

On the devvm, the script's secrets were in `$XDG_RUNTIME_DIR/recovery-drill.*`;
delete any left there.

## What the drill taught

- After `raft snapshot restore -force` into a new cluster, Vault takes the
  snapshot's keyring and needs the live unseal key. The new cluster's key and
  root token stop working.
- `generate-root` without a token returns 403 on Vault 2.x.
  `enable_unauthenticated_access = ["generate-root"]` and a SIGHUP allow it;
  removing the line and a second SIGHUP close it. Steps in `restore-vault.md`.
- `vault operator unseal -` (key on stdin) fails on 2.2.0 with `'key' must be
  a valid hex or base64 string`. The runner sends the key to `sys/unseal` in a
  request body.
- The snapshot's file audit device needs `/vault/audit` to exist.
- terragrunt's `get_repo_root()` needs a git work tree, so the runner makes a
  one-commit repo from `repo.tar`.
- A per-database dump holds no roles: `pg_restore --no-owner --no-acl`.
