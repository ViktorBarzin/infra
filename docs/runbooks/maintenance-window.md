# Maintenance window

A **Maintenance window** is a planned period when the Sofia R730 is off. During it, each **Listed app** runs read-write as a **Twin** on the **Island**, on the Dell Precision in London. Every other public site shows its **Saved pages** or its outage page.

| Read | For |
|---|---|
| `docs/architecture/maintenance-window.md` | how it is built |
| `docs/plans/2026-12-21-planned-maintenance-failover-design.md` | the approved design |
| ADR-0053 | the decision and the options not taken |
| `specs/005-maintenance-window/spec.md` | the requirements and their IDs |
| `maintenance-apps.yaml` | the list of Listed apps |

Run every verb from a checkout of the infra repo whose `config.tfvars` is plaintext. `head -c 9 config.tfvars` must not print `GITCRYPT`. The verbs use your own kubeconfig and Vault token. Each write verb holds the presence claim `infra:maintenance-window` while it runs. None of them takes a flag other than `--help`.

## Before a window

1. **Pick the time.** Avoid Tuesday 10:00-11:05 UTC. Vault rotates the app database passwords then (`docs/runbooks/db-credential-rotation.md`).
2. **Keep the recovery passphrase offline.** Vault is off during the window, so it cannot give you the passphrase then. Read it now and keep it where you can read it without the homelab:

   ```sh
   vault kv get -field=recovery_passphrase secret/physical-node-recovery-dell-worker
   ```

   You need it only if the State volume of `dell-worker` closes during the window. `docs/runbooks/physical-node.md`, "Open the volume without Tang", has the steps.
3. **Name the plug.** `precision.plug_entity` in `maintenance-apps.yaml` must name the HA London switch that powers the Precision. It is empty until the London visit. `start` refuses while it is empty.
4. **Log in to Vault:** `vault login -method=oidc`.
5. **Run the check.**

   ```sh
   homelab maintenance check
   ```

   It changes nothing. For each Listed app it prints the Twin's Deployment as YAML, the databases, PVCs and buckets it would copy, the Secret copies with their key names, the NetworkPolicy and the CronJobs it would suspend. It never prints a Secret value. `Note:` lines are information only: `node dell-worker is not Ready; start wakes it` is normal while the Precision is off, and an open window is noted too. Then it prints `Blockers (N):`, one line per blocker as `<app or window>: <reason>`, and exits non-zero if there is one. Fix each blocker before you run `start`.

| Blocker | What to do |
|---|---|
| `precision.plug_entity is empty`, or the plug does not exist in HA London | set `precision.plug_entity` to the switch entity |
| `node dell-worker is not in the cluster` | the node has not rejoined. Before the London visit this is expected. A node that is only not Ready is a `Note:`, not a blocker |
| a marker store cannot be read | log in to Vault again. A Workers KV error names the HTTP status; a 401, 403 or 429 means stop and check the key in `secret/platform` |
| `marker store missing: no Workers KV namespace titled "maintenance-marker"` | apply `stacks/cloudflared`, which creates it |
| `namespace island` or `PriorityClass maintenance-island does not exist` | apply `stacks/opportunistic-nodes` |
| a tunnel's Deployment or token Secret is missing | fix `tunnels` in the list |
| a PVC over 1Gi, a bucket over 1 GiB used, a PVC on an NFS StorageClass, or an NFS, hostPath, iSCSI or other volume the Island cannot copy | the app does not fit the rules. Take it off the list |
| an ingress has Authentik forward auth, or a host has no ingress routing to the Service | fix the entry's `hosts` |
| `<where> names <host>: ...; add it to allow if the app may lose it` | a value would reach Sofia. Add the host to the entry's `allow` if the app can live without it during the window. Otherwise the app cannot be listed |
| a container has no memory request or limit | set them in the app's stack |
| no container declares the app port | the Service's target port must be a declared container port |
| a database Secret problem: no ExternalSecret from `static-creds/pg-<role>`, the pod does not use the Secret, or it has more than one key | fix the app's DB Secret in its stack |
| a Garage key or bucket cannot be read | check `kubectl -n garage exec deploy/garage -- /garage key list` |

## Open the window

The R730 must be up. Run:

```sh
homelab maintenance start
```

It prints `Opening a maintenance window at <time>.` It refuses at once while `precision.plug_entity` is empty. Then it runs the same checks as `check` and refuses on any blocker, before it changes anything. Then it prints one line per step: the step name, the app or `window`, and `running` or `already done`. The steps run in this order:

| Step | For | What it does |
|---|---|---|
| `marker` | window | sets `active=true` in Vault `secret/maintenance` and the key `active` in Workers KV. From here `scripts/tg` and `first-party-deploy` refuse the listed stacks |
| `wake` | window | switches the plug on and waits up to 15 minutes for `dell-worker` to be Ready |
| `tether-pause` | window | stops `physical-node-tether.timer` on the Precision |
| `island-base` | window | creates `island-postgres` and `island-garage` in namespace `island` |
| `secret-copies` | each app | copies each Secret the app uses to `<name>-twin` |
| `suspend-cronjobs` | each app | suspends the CronJobs that mount the app's PVCs |
| `scale-down` | each app | scales the Sofia Deployment to 0. The app is down from here |
| `copy-db` | each app | creates the owner role, then copies each database to `island-postgres` |
| `copy-pvc` | each app | copies each PVC to a `local-path` volume on the Precision and compares the sha256 lists of both sides |
| `copy-buckets` | each app | mirrors the app's Garage buckets to `island-garage` |
| `twin` | each app | creates the Twin and its NetworkPolicy and waits for it to be Ready. The app is up again, served from the Island through Sofia Traefik |
| `island-edge` | window | creates `island-proxy` and one `island-connector-<tunnel>` per tunnel |
| `local-gate` | window | on the Precision, `curl --connect-to ::127.0.0.1:443` gets 200 from each listed host and from `precision.unlisted_probe` through `island-proxy` |
| `sofia-connectors-off` | window | scales `cloudflared/cloudflared` and `tatkovagradina/cloudflared` to 0 |
| `public-gate` | window | each listed host and `precision.unlisted_probe` answer 200 through Cloudflare, and each island connector's `cloudflared_tunnel_total_requests` rises. The unlisted probe proves the path island connector, `island-proxy`, Sofia Traefik |

The last line is `R730 safe to shut down`.

### When a step fails

`start` stops at the first failure and prints one of these:

| Message | Meaning |
|---|---|
| `maintenance start: preflight: N blocker(s) ...` | nothing changed. Fix the blockers that `check` lists |
| `maintenance start: step <name> (<app>): <error>` | the step itself failed |
| `maintenance start: step <name> (<app>): check: <error>` | the step ran, but its check failed |
| `maintenance start: step <name> (<app>): save progress: <error>` | the step worked, but the window record in Vault was not written |

`<app>` is `window` for a window-wide step. Every earlier step stays in place. Read the error, fix the cause, then choose:

- Run `start` again. It prints `Resuming the maintenance window opened at <time>.`, skips each step whose result is already in place and goes on from the failed one. It uses the list saved when the window opened, not the file. A resumed `start` does not run the `check` preflight again.
- Run `abort` to put everything back as it was.

Common causes:

| Step | Likely cause |
|---|---|
| `marker` | the Vault token expired, or Cloudflare answered 401, 403 or 429. The CLI stops at the first one and makes no second call |
| `wake` | HA London does not answer, or `dell-worker` was not Ready within 15 minutes. Check the GRUB default and the Tang unlock |
| `tether-pause` | SSH to `wizard@192.168.8.20` failed, or `sudo -n` asked for a password |
| `copy-db` | the role password Secret changed, or `pg_dump` failed. The app is already scaled to 0, so re-run `start` or `abort` soon |
| `copy-pvc` | the sha256 lists of the two sides differ, or `tar` failed |
| `twin` | the Twin did not become Ready. Run `kubectl -n <ns> describe pod -l island-twin=true` |
| `local-gate` | `island-proxy` does not route a host, or a Twin answers with an error |
| `public-gate` | Cloudflare still sends traffic elsewhere, or a connector did not register |

## Shut the R730 down

Shut the R730 down only after `R730 safe to shut down`. Follow `docs/runbooks/proxmox-host-restart.md`.

From `sofia-connectors-off` until power-off, unlisted traffic goes from the London connector to Sofia Traefik over the site tunnel. That is expected.

## During the window

**What works:**

- Each listed host answers read-write from its Twin, through Cloudflare and the island connectors.
- The kubelet on the Precision restarts a crashed container.
- mx2's gatus alerts to Slack when the window is open over 12 h. See "The window alert on mx2" below.

**What does not work:**

- Unlisted hosts show a Saved page, or the site's outage page when no copy exists. `island-proxy` answers 502 for them at once after power-off.
- A deleted pod, a new pod or a Precision reboot stays down until the R730 returns. Calico IPAM needs the API, and the State volume needs Tang.
- Listed hosts have no Traefik middlewares: no rate limit, bot block or CSP. They have no Authentik sign-in. Cloudflare's own protections stay.
- Each app loses the names its entry allows. Vaultwarden loses `mail.viktorbarzin.me`, so email 2FA codes, invites and new-device mail fail. The shop loses Listmonk, Rybbit, GlitchTip, its telemetry and Authentik sign-in. Shop order mail still goes through Brevo.
- No deploys of listed apps. `scripts/tg` refuses the listed stacks and `cloudflared`. `first-party-deploy` refuses listed Deployments. **Do not deploy a listed app from its own repo** either: the shop's own deploy pipeline in `viktor/tatkovagradina` is not gated.
- A Wi-Fi drop on the Precision takes the listed hosts down until it reconnects.

## Close the window

Wait until the R730 is up, every Sofia node is Ready and Vault is unsealed. Log in to Vault again. Then run:

```sh
homelab maintenance end
```

It prints `Closing the maintenance window opened at <time>.` and uses the list saved when the window opened. The steps run in this order:

| Step | For | What it does |
|---|---|---|
| `connectors-back` | window | scales the Sofia cloudflared Deployments back to their recorded replicas and waits, then deletes the island connectors and `island-proxy`. Sofia Traefik reaches the Twins through the app Services |
| `twin-down` | each app | scales the Twin to 0. The app is down from here |
| `restore-db` | each app | creates `<db>_restore` and restores the Island copy into it in one transaction. Compares the row count of every table. Blocks connections to both databases, ends their sessions, swaps the names and allows connections again. The old database stays as `<db>_prewindow_<YYYYMMDD>` |
| `restore-pvc` | each app | mirrors each volume back to its Sofia PVC with deletion, so no stale SQLite `-wal` or `-shm` file stays. Compares checksums and runs `PRAGMA integrity_check` on each SQLite file |
| `restore-buckets` | each app | mirrors the buckets back |
| `cleanup-app` | each app | deletes the Twin, its Secret copies and volume copies. Scales the Sofia Deployment back and resumes its CronJobs |
| `island-down` | window | deletes `island-postgres` and `island-garage`. Their data stays |
| `marker-clear` | window | clears the marker in Vault and Workers KV |
| `tether-resume` | window | starts `physical-node-tether.timer` again |
| `precision-off` | window | runs `systemctl poweroff` on the Precision, waits up to 5 minutes for it to stop, waits 30 s more, then switches the plug off |

The last line is `Maintenance window closed. The Precision is off.` Island data stays under `/var/lib/state/island` on the Precision until the next `start` or `purge`.

### When `end` fails

If a restore, a row-count compare or a volume check fails, `end` stops for that app. It drops `<db>_restore`, lets the Sofia database take connections again, scales the Twin back up and keeps the Island data. The message ends with `the twin serves <app> again and the island data stays`, followed by the instruction to fix the cause and run `homelab maintenance end` again. Sofia Traefik serves the app from the Twin, so the app stays up. The marker stays set.

The app's progress goes back to `twin`, so the next `end` copies its database, volumes and buckets again. The Twin takes writes in between, so an earlier copy back is stale. Two other endings need a look before you re-run:

| Message ends with | Meaning |
|---|---|
| `the twin of <app> stays down, because the restore could not be marked stale` | the CLI could not reset the progress. It keeps the Twin at 0 so no write is lost. The app is down. Fix the named problem, then run `end` again |
| `then keeping the twin failed too: ...` | the Twin did not come back. The app is down. Fix the named problem, then run `end` again |

Fix the cause, then run `end` again. It skips the steps already done. Leave the Precision on until `end` passes.

`tether-resume` and `precision-off` run after `marker-clear`. Before it clears the marker, `marker-clear` writes a closing note to Vault, key `closing` at the marker's path. If one of the last two steps fails, run `homelab maintenance end` (or `abort`) again. It prints `Finishing the maintenance window opened at <time>: its marker is clear, and the Precision is not off yet.` and runs only those two steps. Finish by hand only when the CLI cannot reach the Precision: start `physical-node-tether.timer` over SSH, shut the Precision down and switch the plug off.

If the marker is set but Vault holds no window record, `end` refuses. Run `abort`: it clears the marker.

## Abort a window

```sh
homelab maintenance abort
```

Use it when `start` failed and you do not want to finish it. It prints `Aborting the maintenance window opened at <time>.` and uses the list saved when the window opened.

1. `connectors-back` runs first, as in `end`.
2. The apps go back in reverse list order:
   - an app that has not finished `copy-db` gets `undo-app`: its Secret copies are deleted, its CronJobs resume and the Sofia Deployment goes back to its recorded replicas. Sofia still holds its data;
   - an app that finished `copy-db` runs the `end` steps for that app;
   - an app already through `cleanup-app` is skipped.
3. The window-wide steps of `end` run: `island-down`, `marker-clear`, `tether-resume` and `precision-off`.

The last line is `Maintenance window aborted. The Precision is off.` With no window open, it prints `No maintenance window is open.` and exits 0. A marker with no window record is cleared, and it prints `The marker was set with no window record; cleared it.`

## Purge Island data

```sh
homelab maintenance purge
```

It runs `rm -rf /var/lib/state/island` on the Precision over SSH, then drops every `<db>_prewindow_*` database of the listed apps in Sofia. It refuses while a window is open. The Precision must be on and reachable. Run it once you trust the restored data.

## Drill before first use

Run this with the R730 up, before the first real window. It takes 2 h. During it, every unlisted public site serves Saved pages or outage pages. Avoid Tuesday 10:00-11:05 UTC.

1. Run `homelab maintenance start`.
2. On the Precision, drop all traffic to `10.0.0.0/8` except its own Calico block. Keep the Sofia connectors at 0 replicas, so only the island connectors serve.
3. During the 2 h:
   - restart `calico-node` and `kube-proxy` on the Precision;
   - restart one Twin container and one island connector;
   - kill one Twin's sandbox with `crictl stopp`, to confirm the documented limit;
   - write through each listed app: a Vaultwarden item and a test shop order.
4. Remove the block and run `homelab maintenance end`.

The drill passes when:

- every listed host answered and accepted writes throughout;
- Island pods kept their original UIDs after reconnect;
- the writes are in CNPG and in the Sofia PVC after `end`;
- unlisted hosts showed Saved pages or outage pages.

It also settles the open behaviours: the CNPG image without the operator, `hostAliases` on hostNetwork pods, the source address of host-to-hostPort traffic, and Calico and kube-proxy restarts without the API.

## Add an app to the list

1. Check that the app fits the rules. Its state is in the shared Postgres, in PVCs of 1 GiB or less, or in Garage buckets of 1 GiB used or less. None of its hosts has Authentik forward auth.
2. Add an entry under `apps` in `maintenance-apps.yaml`: `namespace`, `deployment`, `stack`, `tunnel`, `hosts`, a free `host_port` and `allow`. Keep one key per line, because `scripts/maintenance-gate.py` reads the file without a YAML library.
3. Run `homelab maintenance check`. Add a name to `allow` only when the app can do without it during a window.
4. Commit the change. The gate and the next window read the new entry.

## The window alert on mx2

Sofia Prometheus is off during a window, so the 12 h alert runs on mx2's gatus. The endpoint is in group `maintenance`. It probes `https://test-failover.viktorbarzin.me/.well-known/maintenance-window` every 15 minutes with the condition `[STATUS] == 404`. The outage Worker answers that path from the marker in Workers KV: 404 when no window is open, 200 while one is, 503 when KV cannot be read. So a window that `start` left half done also alerts. After 48 failed probes, 12 h, gatus alerts to Slack. It sends a second message when the window closes.

The endpoint is in `stacks/backup-mx/cloud-init.yaml.tftpl`. mx2's instance metadata is in `ignore_changes`, so a template change does not reach the box. Mirror it by hand, the same day:

```sh
ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215
sudo cp /etc/gatus/config.yaml /etc/gatus/config.yaml.bak-$(date +%F)
sudoedit /etc/gatus/config.yaml       # add the `maintenance` endpoint from the template
sudo systemctl restart gatus
journalctl -u gatus -e                # the new endpoint shows in the probe results
```

Copy the endpoint with its `alerts` block, and leave out the `%{ if }` and `%{ endif }` template lines. Check the result from the devvm:

```sh
ssh -i ~/.ssh/backup-mx ubuntu@92.5.132.215 'sudo grep -n maintenance-window /etc/gatus/config.yaml'
```

`docs/runbooks/backup-mx.md`, "Maintenance window alert" and "LIVE-CONVERGE vs REBUILD", describes the rest.
