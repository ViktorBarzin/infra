# Maintenance window

A **Maintenance window** is a planned period when the Sofia R730 is off. During it, each **Moved app** runs read-write as a **Twin** on the **Island**, on the Dell Precision in London. What moves is worked out from the live cluster: every Deployment that `maintenance-apps.yaml` does not exclude and that passes the move rules. Every host that stays in Sofia shows its **Saved pages** or its outage page.

| Read | For |
|---|---|
| `docs/architecture/maintenance-window.md` | how it is built, and the move rules |
| ADR-0053, ADR-0055 | the decisions and the options not taken |
| `docs/plans/2026-12-21-planned-maintenance-failover-design.md` | the first design |
| `specs/005-maintenance-window/spec.md` | the requirements and their IDs |
| `maintenance-apps.yaml` | what stays in Sofia and the **Absent services** |

Run every verb from a checkout of the infra repo whose `config.tfvars` is plaintext. `head -c 9 config.tfvars` must not print `GITCRYPT`. The verbs use your own kubeconfig and Vault token. Each write verb holds the presence claim `infra:maintenance-window` while it runs. None of them takes a flag other than `--help`.

## Before a window

1. **Pick the time.** Avoid Tuesday 10:00-11:05 UTC. Vault rotates the app database passwords then (`docs/runbooks/db-credential-rotation.md`).
2. **Keep the recovery passphrase offline.** Vault is off during the window, so it cannot give you the passphrase then. Read it now and keep it where you can read it without the homelab:

   ```sh
   vault kv get -field=recovery_passphrase secret/physical-node-recovery-dell-worker
   ```

   You need it only if the State volume of `dell-worker` closes during the window. `docs/runbooks/physical-node.md`, "Open the volume without Tang", has the steps.
3. **Name the plug.** `precision.plug_entity` in `maintenance-apps.yaml` names the HA London switch that powers the Precision's dock: `switch.laptop_dock`, a Tapo P100 at 192.168.8.203 (since 2026-12-31). `start` refuses while it is empty or missing in HA. The plug's firmware offers only TP-Link's TPAP login, so HA London runs its `tplink` integration as an override in `custom_components/tplink` (ha-london-config), with python-kasa built from PR #1592; its `TPAP-OVERRIDE.md` says when to remove it and what to check before each HA Core upgrade. If the plug goes unavailable after an upgrade, look there first. Power-cycling the dock plug wakes the Precision (BIOS WakeOnAc), so do not switch it outside a window.
4. **Log in to Vault:** `vault login -method=oidc`.
5. **Run the check.**

   ```sh
   homelab maintenance check
   ```

   It changes nothing. It prints, in order:

   - `Moved set: N Deployments, <memory> of memory (the Precision has 48 GB)`, then one line per **Moved app**: its namespace's restart group, `<namespace>/<deployment>`, its memory and its hosts;
   - for each Moved app, `== <ns>/<deploy> (<restart group>) ==`, the Twin's Deployment as YAML, the databases, PVCs and buckets it would copy, the Secret copies with their key names, the NetworkPolicy and the CronJobs it would suspend. Inline env values show as `(not printed)`. A `Note:` names the **Absent services** the app loses, and another the paths `island-proxy` answers 503 on when the app shares a host with a Deployment that stays. It never prints a Secret value;
   - `Staying:`, each excluded namespace and each Deployment that stays, with the reason;
   - `Note:` lines. They are information only: `node dell-worker is not Ready; start wakes it` is normal while the Precision is off, and an open window is noted too;
   - `No blockers: start may run.`, or `Blockers (N):` with one line per blocker. It exits non-zero if there is one.

A Deployment that stays is not a blocker. Read `Staying:` to see what the window leaves in Sofia. To move more, see "Change what moves" below. Fix each blocker before you run `start`:

| Blocker | What to do |
|---|---|
| `precision.plug_entity is empty`, or the plug does not exist in HA London | set `precision.plug_entity` to the switch entity |
| `node dell-worker is not in the cluster` | the node has not rejoined. Before the London visit this is expected. A node that is only not Ready is a `Note:`, not a blocker |
| a marker store cannot be read | log in to Vault again. A Workers KV error names the HTTP status; a 401, 403 or 429 means stop and check the key in `secret/platform` |
| `marker store missing: no Workers KV namespace titled "maintenance-marker"` | apply `stacks/cloudflared`, which creates it |
| `namespace island` `does not exist` | apply `stacks/opportunistic-nodes` |
| a tunnel's Deployment or token Secret is missing | fix `tunnels` in the list |
| `database sizes: ...` | the Prometheus query to `prometheus-query.viktorbarzin.lan` failed. Check Prometheus and run `check` again |
| `island-proxy: <ns>/<deploy>: ... uses ip-allow-list, which island-proxy does not reproduce` | the Island cannot guard that route. Add an `exclude` entry for the Deployment or namespace, with the reason |
| `<ns>/<deploy>: host ... path ... is behind an IP allow list as well as <guard>, and island-proxy reproduces no allow list` | `island-proxy` would apply the other guard and drop the allow list. Exclude the Deployment or namespace, with the reason |
| `<ns>/<deploy>: host ... path ... is behind Middlewares <names>, which island-proxy does not reproduce` | a forwardAuth guard that is neither Authentik nor a bot guard (AI bot block, Turnstile, Anubis, x402). The Island would serve the route without it. Exclude the Deployment or namespace, with the reason |
| `database round trip: <ns>/<deploy>: database <db>: ...` | the database has something the copy and restore would lose: an object owned by another role, a privilege another role granted, a database comment, or an extension outside schema `public`. Fix it in Sofia, or exclude the app |
| `island-proxy: ...: uses basic auth, and its Secret ...` or `uses two basic-auth Secrets` | fix the app's basicAuth Middleware, or exclude the app |
| `island-proxy: ...: Service <svc> port <p>: island-proxy cannot listen on that port of the node IP` | the Precision already uses that port. Exclude the app, or change its Service port |
| `island-proxy: ...: host ... is not a plain DNS name` or `path ... has characters island-proxy does not route` | fix the Ingress, or exclude the app |
| `precision.unlisted_probe ... is on host ..., which <app> moves` | pick a probe URL on a host that stays in Sofia |

## Open the window

The R730 must be up. Run:

```sh
homelab maintenance start
```

It prints `Opening a maintenance window at <time>.` It refuses at once while `precision.plug_entity` is empty. Then it runs the same checks as `check` and refuses on any blocker. It also checks each database it would copy, and refuses with `these databases would not survive the copy to the island and back` when one has something the round trip would lose: an object owned by another role, a privilege another role granted, a database comment, or an extension outside schema `public`. `check` runs the same test and lists each as a `database round trip:` blocker. All this happens before it changes anything. The moved set it computes here is saved in the window record and used until `end`.

Then it prints one line per step: the step name, the app or `window`, and `running` or `already done`. The apps run with Authentik first, then by restart group, group 1 first. The steps run in this order:

| Step | For | What it does |
|---|---|---|
| `marker` | window | sets `active=true` in Vault `secret/maintenance` and the key `active` in Workers KV. From here `scripts/tg` refuses every stack and `first-party-deploy` every deploy |
| `wake` | window | switches the plug on and waits up to 15 minutes for `dell-worker` to be Ready |
| `tether-pause` | window | stops `physical-node-tether.timer` on the Precision |
| `island-base` | window | creates `island-postgres`, with its port 6432 forwarder, and `island-garage` in namespace `island` |
| `island-services` | window | creates `island-redis`, empty and with Sofia's ACL users, and `island-proxy` |
| `secret-copies` | each app | copies each Secret the app uses to `<name>-twin` |
| `suspend-cronjobs` | each app | suspends the CronJobs that mount the app's PVCs |
| `sablier-off` | each app | sets `sablier.enable=false` on the Sofia Deployment, so Sablier does not wake it |
| `scale-down` | each app | records the replicas, then scales the Sofia Deployment to 0. The app is down from here. For Authentik, it first records and stops `goauthentik-worker`, so the worker writes nothing the copy misses; sign-in is down from here |
| `copy-db` | each app | creates the owner role and the database. As postgres it then applies what the owner's dump cannot carry: the roles that only hold grants (as `NOLOGIN`), the database's settings and its roles' settings in it, the database ACL, and the extensions at their Sofia versions. Then it copies the database to `island-postgres` as the owner, without the extension entries |
| `copy-pvc` | each app | copies each PVC to a `local-path` volume on the Precision and compares the sha256 lists of both sides |
| `copy-buckets` | each app | mirrors the app's Garage buckets to `island-garage` |
| `twin` | each app | creates the Twin and its NetworkPolicy and waits until it is Available or Pending. The app is up again, served from the Island through Sofia Traefik |
| `placement` | window | waits up to 5 minutes for every Twin to be Available or Pending, then prints `Pending Twins: none` or their names |
| `island-edge` | window | creates one `island-connector-<tunnel>` per tunnel that serves a moved host |
| `local-gate` | window | on the Precision, asks `island-proxy` as a connector would. Each moved host must answer `/` with a status from 100 to 499. Each forward-auth host must redirect to Authentik sign-in, also when the request carries a forged `X-Authentik-Username`. Authentik's health path and `precision.unlisted_probe` must answer 200 |
| `sofia-connectors-off` | window | records the replicas, then scales `cloudflared/cloudflared` and `tatkovagradina/cloudflared` to 0 |
| `public-gate` | window | the same hosts answer through Cloudflare, Authentik's health and `precision.unlisted_probe` answer 200, and each island connector's `cloudflared_tunnel_total_requests` rises. The unlisted probe proves the path island connector, `island-proxy`, Sofia Traefik |

The gates skip a host whose `/` goes to a Pending Twin, and a host whose `/` belongs to a Deployment that stays, where `island-proxy` answers 503. The last line is `R730 safe to shut down`.

### Pending Twins

When the Precision has no room, the scheduler places higher restart groups first and evicts lower ones. A Twin left Pending is not a failure. Its hosts show Saved pages, and its data is already on the Island. If room frees up while the R730 is still on, it starts. Once the R730 is off, nothing is scheduled. To change who wins, change the namespace's `restart-group` label in its stack (ADR-0066), or exclude something.

### When a step fails

`start` stops at the first failure and prints one of these:

| Message | Meaning |
|---|---|
| `maintenance start: preflight: N blocker(s) ...` | nothing changed. Fix the blockers that `check` lists |
| `maintenance start: these databases would not survive the copy ...` | nothing changed. Fix each named database in Sofia, or exclude its app |
| `maintenance start: step <name> (<app>): <error>` | the step itself failed |
| `maintenance start: step <name> (<app>): check: <error>` | the step ran, but its check failed |
| `maintenance start: step <name> (<app>): save progress: <error>` | the step worked, but the window record in Vault was not written |

`<app>` is `window` for a window-wide step. Every earlier step stays in place. Read the error, fix the cause, then choose:

- Run `start` again. It prints `Resuming the maintenance window opened at <time>.`, skips each step whose result is already in place and goes on from the failed one. It uses the moved set and list saved when the window opened, not the file. A resumed `start` does not run the preflight again.
- Run `abort` to put everything back as it was.

Common causes:

| Step | Likely cause |
|---|---|
| `marker` | the Vault token expired, or Cloudflare answered 401, 403 or 429. The CLI stops at the first one and makes no second call |
| `wake` | HA London does not answer, or `dell-worker` was not Ready within 15 minutes. Check the GRUB default and the Tang unlock |
| `tether-pause` | SSH to `wizard@192.168.8.20` failed, or `sudo -n` asked for a password |
| `island-services` | the Sofia Redis ACL file could not be read, or has no default user. Or a moved host's basic-auth Secret holds a hash that is not bcrypt, which Caddy cannot check: rehash its users and run `start` again. Or no enabled Calico IPv4 pool hands out pod addresses, so pg_hba and the sibling listeners could admit no Twin: check `kubectl get ippools.crd.projectcalico.org`. A resumed `start` uses the saved list, so to exclude the app instead, run `abort` first |
| `copy-db` | the role password Secret changed, or `pg_dump` failed. The app is already scaled to 0, so re-run `start` or `abort` soon |
| `copy-pvc` | the sha256 lists of the two sides differ, or `tar` failed |
| `twin` | the Twin's Deployment cannot create its pod. The message quotes why. Run `kubectl -n <ns> describe deploy <name>-twin` |
| `placement` | a Twin was scheduled but did not become Available in 5 minutes. Run `kubectl -n <ns> describe pod -l island-twin=true` |
| `local-gate` | `island-proxy` does not route a host, a Twin answers 5xx, or forward auth lets a request through |
| `public-gate` | Cloudflare still sends traffic elsewhere, or a connector did not register |

## Shut the R730 down

Shut the R730 down only after `R730 safe to shut down`. Follow `docs/runbooks/proxmox-host-restart.md`.

From `sofia-connectors-off` until power-off, traffic for hosts that stay goes from the London connector to Sofia Traefik over the site tunnel. That is expected.

## During the window

**What works:**

- Each moved host answers read-write from its Twin, through Cloudflare and the island connectors.
- Authentik sign-in works against its Twin, for apps that use OIDC and for moved hosts behind forward auth.
- A Twin reaches a moved sibling by its Service name, over HTTP.
- The kubelet on the Precision restarts a crashed container.
- mx2's gatus alerts to Slack when the window is open over 12 h. See "The window alert on mx2" below.

**What does not work:**

- Hosts that stay in Sofia show a Saved page, or the site's outage page when no copy exists. `island-proxy` answers 502 for them at once after power-off. The hosts of a Pending Twin do the same.
- On a host shared with a Deployment that stays, the staying Deployment's paths answer 503.
- A deleted pod, a new pod, an evicted Twin or a Precision reboot stays down until the R730 returns. Calico IPAM and the scheduler need the API, and the State volume needs Tang.
- Moved hosts have no Traefik middlewares apart from Authentik forward auth and basic auth, which `island-proxy` reproduces: no rate limit, AI bot block, Turnstile, Anubis, x402, CrowdSec or CSP. Public sites such as the blog are open to crawlers for the window. Cloudflare's own protections stay. A route behind an IP allow list or another forwardAuth does not get this far: `check` blocks the window until it is excluded.
- Each app loses its **Absent services**; `check` names them per app. Mail is one: Vaultwarden email 2FA codes, invites and new-device mail fail, and so does Authentik password-reset and invitation mail. Shop order mail still goes through Brevo.
- Authentik's background tasks queue in its database. The Sofia worker stops at Authentik's `scale-down` and runs them after `end`.
- notify-adapter, Cloud's oauth2-proxy and three Cloud project proxies call Authentik by its in-cluster name. They lose it from Authentik's `scale-down` until the R730 is off, and from its boot until `end`.
- Redis on the Island starts empty. What apps write there is gone after `end`; Sofia Redis keeps what it held before.
- No applies and no deploys. `scripts/tg` refuses every stack, so CI applies and drift detection fail too. `first-party-deploy` refuses every deploy. **Do not deploy a Moved app from its own repo** either: those pipelines, the shop's in `viktor/tatkovagradina` among them, are not gated.
- A Wi-Fi drop on the Precision takes the moved hosts down until it reconnects.

## Close the window

Wait until the R730 is up, every Sofia node is Ready and Vault is unsealed. Log in to Vault again. Then run:

```sh
homelab maintenance end
```

It prints `Closing the maintenance window opened at <time>.` and uses the moved set and list saved when the window opened. The apps come back in reverse start order, so Authentik is last and sign-in stays on its Twin while the others restore. The steps run in this order:

| Step | For | What it does |
|---|---|---|
| `connectors-back` | window | scales the Sofia cloudflared Deployments back to their recorded replicas and waits, then deletes the island connectors. Sofia Traefik reaches the Twins through the app Services |
| `twin-down` | each app | scales the Twin to 0. The app is down from here |
| `restore-db` | each app | creates `<db>_restore`, applies the Island database's settings, ACL and extensions to it as `copy-db` does, and restores the Island copy into it in one transaction. Compares the row count of every table. Blocks connections to both databases, ends their sessions, swaps the names and allows connections again. The old database stays as `<db>_prewindow_<YYYYMMDD>t<HHMMSS>` |
| `restore-pvc` | each app | mirrors each volume back to its Sofia PVC with deletion, so no stale SQLite `-wal` or `-shm` file stays. Compares checksums and runs `PRAGMA integrity_check` on each SQLite file |
| `restore-buckets` | each app | mirrors the buckets back |
| `cleanup-app` | each app | deletes the Twin, its Secret copies and volume copies. Scales the Sofia Deployment back, then the Authentik worker for Authentik, turns Sablier back on where `start` turned it off, and resumes its CronJobs |
| `island-down` | window | deletes `island-postgres`, `island-garage`, `island-redis` and `island-proxy`. The Postgres and Garage data stay |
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

Use it when `start` failed and you do not want to finish it. It prints `Aborting the maintenance window opened at <time>.` and uses the moved set and list saved when the window opened.

1. `connectors-back` runs first, as in `end`.
2. The apps go back in reverse start order:
   - an app that has not finished `copy-db` gets `undo-app`: its Secret copies are deleted, its CronJobs resume, Sablier is turned back on and the Sofia Deployment goes back to its recorded replicas, with the Authentik worker for Authentik. Sofia still holds its data;
   - an app that finished `copy-db` runs the `end` steps for that app;
   - an app already through `cleanup-app` is skipped.
3. The window-wide steps of `end` run: `island-down`, `marker-clear`, `tether-resume` and `precision-off`.

The last line is `Maintenance window aborted. The Precision is off.` With no window open, it prints `No maintenance window is open.` and exits 0. A marker with no window record is cleared, and it prints `The marker was set with no window record; cleared it.`

## Purge Island data

```sh
homelab maintenance purge
```

It drops every `<db>_prewindow_<YYYYMMDD>t<HHMMSS>` database in Sofia, found by that name pattern, then runs `rm -rf /var/lib/state/island` on the Precision over SSH. If the Precision is off, its Island data stays and the next `start` wipes it. It refuses while a window is open. Run it once you trust the restored data.

## Drill before first use

Run this with the R730 up, before the first real window. It takes 2 h. During it, every host that stays in Sofia serves Saved pages or outage pages. Avoid Tuesday 10:00-11:05 UTC.

1. Run `homelab maintenance start`. Time Authentik's `scale-down` to its `twin` step: that is how long sign-in is down.
2. On the Precision, drop all traffic to `10.0.0.0/8` except its own Calico blocks. Keep the Sofia connectors at 0 replicas, so only the island connectors serve.
3. During the 2 h:
   - restart `calico-node` and `kube-proxy` on the Precision;
   - restart one Twin container and one island connector;
   - kill one Twin's sandbox with `crictl stopp`, to confirm the documented limit;
   - write through Moved apps: a Vaultwarden item and a test shop order;
   - sign in through Authentik on one OIDC app and on one forward-auth host, and check that an anonymous request to the forward-auth host gets the sign-in page.
4. Remove the block and run `homelab maintenance end`. Time Authentik's `twin-down` to its `cleanup-app` step.

The drill passes when:

- every moved host without a Pending Twin answered and accepted writes throughout;
- sign-in worked on the Island, and stopped only during the two Authentik copies;
- Island pods kept their original UIDs after reconnect;
- the writes are in CNPG and in the Sofia PVC after `end`;
- hosts that stay showed Saved pages or outage pages.

It also settles the open behaviours: the CNPG image without the operator, `hostAliases` on hostNetwork pods, the source address of host-to-hostPort traffic, and Calico and kube-proxy restarts without the API.

## When the gate refuses

The gate prints `maintenance-gate: refused stack <name>: <reason>`, or `refused deploy <ns>/<deploy>` for a deploy. Then `scripts/tg` prints `stack '<name>' was refused by the maintenance gate; its reason is above`, and `first-party-deploy` prints `deploy of <app> refused by the maintenance gate`.

| `<reason>` starts with | Meaning |
|---|---|
| `Vault secret/maintenance#active is true` | a window is open. Run `end`, or `abort` for a window you do not want |
| `this Vault token cannot read ...` | your token lacks a grant. It says nothing about a window. Use an admin or CI token, or push and let CI apply |
| `marker unreadable: the Vault token is missing, expired or revoked` | run `vault login -method=oidc` and retry |
| `marker unreadable:` anything else | a window may or may not be open. Vault is down or answered something unexpected. While the R730 is off this is expected; otherwise fix Vault and retry |

## Change what moves

Every Deployment moves unless the list or the rules keep it in Sofia, so a new app takes part in the next window with no list edit. To change that, edit `maintenance-apps.yaml`:

| You want | Edit |
|---|---|
| a namespace, or one Deployment, to stay | add `{namespace: <ns>, deployment: <name>, reason: "..."}` under `exclude`. Leave out `deployment` for the whole namespace |
| an app to move without a Sofia service it can do without | add the name to `absent.namespaces.<ns>`, or to `absent.shared` when every app may lose it. A name is a host, `<service>.<namespace>`, `ns:<namespace>` or an IP address |

Then run `homelab maintenance check` and read the moved set and `Staying:`. Commit the change. An open window keeps the list it saved at `start`.

The reasons a Deployment stays are in `docs/architecture/maintenance-window.md`, "The move rules". Some need a change in the app's stack instead: a container with no memory request or limit, a PVC over 1Gi, or a password in plain text.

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
