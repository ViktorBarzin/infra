# Maintenance window

A **Maintenance window** is a planned period when the Sofia R730 is off. During it, each **Moved app** runs read-write as a **Twin** on the **Island**, on the Dell Precision in London. What moves is worked out from the live cluster: every Deployment that `maintenance-apps.yaml` does not exclude and that passes the move rules. Every host that stays in Sofia shows its **Saved pages** or its outage page.

| Read | For |
|---|---|
| `docs/architecture/maintenance-window.md` | how it is built, and the move rules |
| ADR-0053, ADR-0055 | the decisions and the options not taken |
| `docs/plans/2026-12-21-planned-maintenance-failover-design.md` | the first design |
| `specs/005-maintenance-window/spec.md` | the requirements and their IDs |
| `maintenance-apps.yaml` | what stays in Sofia, the **Absent services** and Sofia's networks for the **Outage simulation** |

Run every verb from a checkout of the infra repo whose `config.tfvars` is plaintext. `head -c 9 config.tfvars` must not print `GITCRYPT`. The verbs use your own kubeconfig and Vault token. Each write verb holds the presence claim `infra:maintenance-window` while it runs. Every verb takes `--help`. `start` and `drill outage` also take `--despite-users` (see "The quiet gate"). No verb takes another flag.

Before the first real window, climb the **Drill** ladder: see "Climb the Drill ladder" below.

## Before a window

1. **Pick the time.** Avoid Tuesday 10:00-11:05 UTC. Vault rotates the app database passwords then (`docs/runbooks/db-credential-rotation.md`).
2. **Keep the recovery passphrase offline.** Vault is off during the window, so it cannot give you the passphrase then. Read it now and keep it where you can read it without the homelab:

   ```sh
   vault kv get -field=recovery_passphrase secret/physical-node-recovery-dell-worker
   ```

   You need it only if the State volume of `dell-worker` closes during the window. `docs/runbooks/physical-node.md`, "Open the volume without Tang", has the steps.
3. **Name the plug.** `precision.plug_entity` in `maintenance-apps.yaml` names the HA London switch that powers the Precision's dock: `switch.laptop_dock`, a Tapo P100 at 192.168.8.203 (since 2026-12-31). `start` refuses while it is empty or missing in HA. The plug's firmware offers only TP-Link's TPAP login, so HA London runs its `tplink` integration as an override in `custom_components/tplink` (ha-london-config), with python-kasa built from PR #1592; its `TPAP-OVERRIDE.md` says when to remove it and what to check before each HA Core upgrade. If the plug goes unavailable after an upgrade, look there first. Power-cycling the dock plug wakes the Precision (BIOS WakeOnAc). Outside a window only `homelab precision on|off` switches it, for agent work on the Precision's T3 (`docs/architecture/t3-precision.md`); `homelab precision off` refuses while a window is open or closing.
4. **Log in to Vault:** `vault login -method=oidc`.
5. **Run the check.**

   ```sh
   homelab maintenance check
   ```

   It changes nothing. It prints, in order:

   - `Moved set: N Deployments, <memory> of memory (the Precision has 48 GB)`, then one line per **Moved app**: its namespace's restart group, `<namespace>/<deployment>`, its memory and its hosts;
   - for each Moved app, `== <ns>/<deploy> (<restart group>) ==`, the Twin's Deployment as YAML, the databases, PVCs and buckets it would copy, the Secret copies with their key names, the NetworkPolicy and the CronJobs it would suspend. Inline env values show as `(not printed)`. A `Note:` names the **Absent services** the app loses, and another the paths `island-proxy` answers 503 on when the app shares a host with a Deployment that stays. It never prints a Secret value;
   - `Database groups`, one line per database that several Deployments use, with those Deployments. Each group stops, copies, restores and starts as one, and its first app in start order runs the group's steps;
   - `Stopped writers`, one line per Deployment that stays in Sofia but writes a database a Moved app takes, as `<ns>/<deploy>: database <db>, stopped by <owner>`. basket-worker, wealth-worker and the Authentik worker are such writers. A Stopped writer is at 0 replicas for the whole window;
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
| `<ns>/<deploy> stays, and the database finder cannot read what it uses (...)` | a Deployment that stays could write a database that a Moved app of its namespace takes to the Island, and the CLI cannot tell. Fix what the reason names, such as a missing Secret, or exclude the namespace |
| `CronJob <ns>/<name> writes <db>, which a Moved app takes to the Island ...` | the window stops a group's Deployments, not its CronJobs, so this CronJob would change the database after the copy. Suspend it in its stack or exclude the namespace |

## Open the window

The R730 must be up. Run:

```sh
homelab maintenance start
```

It prints `Opening a maintenance window at <time>.` It refuses at once while `precision.plug_entity` is empty, and while another user of the devvm is active (see "The quiet gate"). Then it runs the same checks as `check` and refuses on any blocker. It also checks each database it would copy, and refuses with `these databases would not survive the copy to the island and back` when one has something the round trip would lose: an object owned by another role, a privilege another role granted, a database comment, or an extension outside schema `public`. `check` runs the same test and lists each as a `database round trip:` blocker. All this happens before it changes anything. The moved set it computes here is saved in the window record and used until `end`.

Then it prints one line per step: the step name, the app or `window`, and `running` or `already done`. The apps run with Authentik first, then by restart group, group 1 first. The steps run in this order:

| Step | For | What it does |
|---|---|---|
| `marker` | window | sets `active=true` in Vault `secret/maintenance` and the key `active` in Workers KV. From here `scripts/tg` refuses every stack and `first-party-deploy` every deploy |
| `wake` | window | switches the plug on and waits up to 15 minutes for `dell-worker` to be Ready |
| `tether-pause` | window | stops `physical-node-tether.timer` on the Precision |
| `island-base` | window | creates `island-postgres`, with its port 6432 forwarder, and `island-garage` in namespace `island` |
| `island-services` | window | creates `island-redis`, empty and with Sofia's ACL users, and `island-proxy` |
| `secret-copies` | each app | copies each Secret the app uses to `<name>-twin` |
| `suspend-cronjobs` | each app | suspends the CronJobs that mount the app's PVCs. A group's owner also suspends its members' CronJobs |
| `sablier-off` | each app | sets `sablier.enable=false` on the Sofia Deployment, so Sablier does not wake it. A group's owner does this for every Deployment of its group |
| `scale-down` | each app | records the replicas, then scales the Sofia Deployment to 0. The app is down from here. A group's owner first records and stops every other Deployment of its group, the Stopped writers included, so nothing writes the database during the copy. For Authentik that is `goauthentik-worker`; sign-in is down from here. A group member finds itself at 0 already |
| `copy-db` | each app | creates the owner role and the database. As postgres it then applies what the owner's dump cannot carry: the roles that only hold grants (as `NOLOGIN`), the database's settings and its roles' settings in it, the database ACL, and the extensions at their Sofia versions. Then it copies the database to `island-postgres` as the owner, without the extension entries. A group's owner copies every database of its group once; a member finds them copied |
| `copy-pvc` | each app | copies each PVC to a `local-path` volume on the Precision and compares the sha256 lists of both sides |
| `copy-buckets` | each app | mirrors the app's Garage buckets to `island-garage` |
| `twin` | each app | creates the Twin and its NetworkPolicy and waits until it is Available or Pending. The app is up again, served from the Island through Sofia Traefik |
| `placement` | window | waits up to 5 minutes for every Twin to be Available or Pending, then prints `Pending Twins: none` or their names |
| `island-edge` | window | creates one `island-connector-<tunnel>` per tunnel that serves a moved host |
| `local-gate` | window | on the Precision, asks `island-proxy` as a connector would. Each moved host must answer `/` with a status from 100 to 499. Each forward-auth host must redirect to Authentik sign-in, also when the request carries a forged `X-Authentik-Username`. Authentik's health path and `precision.unlisted_probe` must answer 200 |
| `sofia-connectors-off` | window | records the replicas, then scales `cloudflared/cloudflared` and `tatkovagradina/cloudflared` to 0 |
| `public-gate` | window | the same hosts answer through Cloudflare, Authentik's health and `precision.unlisted_probe` answer 200, and each island connector's `cloudflared_tunnel_total_requests` rises. The unlisted probe proves the path island connector, `island-proxy`, Sofia Traefik |

The gates skip a host whose `/` goes to a Pending Twin, and a host whose `/` belongs to a Deployment that stays, where `island-proxy` answers 503. A host whose Moved apps all read an Absent service of their own namespace (`absent.namespaces.<ns>`) may answer 5xx: the gates print `<host>/ answered <code>: degraded: needs <names>` and go on (gate.absent-degraded). cinemeta.viktorbarzin.me is one: its nginx resolves through kube-dns, which needs Sofia. The last line is `R730 safe to shut down`.

### Pending Twins

When the Precision has no room, the scheduler places higher restart groups first and evicts lower ones. A Twin left Pending is not a failure. Its hosts show Saved pages, and its data is already on the Island. If room frees up while the R730 is still on, it starts. Once the R730 is off, nothing is scheduled. To change who wins, change the namespace's `restart-group` label in its stack (ADR-0066), or exclude something.

### When a step fails

`start` stops at the first failure and prints one of these:

| Message | Meaning |
|---|---|
| the quiet gate names users | nothing changed. See "The quiet gate" |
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
| `copy-db` | the role password Secret changed, or `pg_dump` failed, or the row counts differ because something outside the group still writes the database, such as a CronJob. The app is already scaled to 0, so re-run `start` or `abort` soon |
| `copy-pvc` | the sha256 lists of the two sides differ, or `tar` failed |
| `twin` | the Twin's Deployment cannot create its pod. The message quotes why. Run `kubectl -n <ns> describe deploy <name>-twin` |
| `placement` | a Twin was scheduled but did not become Available in 5 minutes. Run `kubectl -n <ns> describe pod -l island-twin=true` |
| `local-gate` | `island-proxy` does not route a host, a Twin answers 5xx without a namespace Absent service to excuse it, or forward auth lets a request through |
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
- Every other Stopped writer is at 0 too. basket-worker, for example, does no work until `end`; its jobs wait in the database.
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
| `restore-db` | each app | creates `<db>_restore`, applies the Island database's settings, ACL and extensions to it as `copy-db` does, and restores the Island copy into it from a dump file with 4 parallel jobs (`pg_restore -j 4`), with no transaction around the whole restore. Compares the row count of every table. Blocks connections to both databases, ends their sessions, swaps the names and allows connections again. The old database stays as `<db>_prewindow_<YYYYMMDD>t<HHMMSS>`. Only a group's owner has this step. It comes after every member's `twin-down`, because members come before the owner in reverse start order |
| `restore-pvc` | each app | mirrors each volume back to its Sofia PVC with deletion, so no stale SQLite `-wal` or `-shm` file stays. Compares checksums and runs `PRAGMA integrity_check` on each SQLite file |
| `restore-buckets` | each app | mirrors the buckets back |
| `cleanup-app` | each app | deletes the Twin, its Secret copies and volume copies. Scales the Sofia Deployment back, then, for a group's owner, every other Deployment of its group, the Stopped writers included, each at its recorded replicas. Turns Sablier back on where `start` turned it off, and resumes the CronJobs. A group member's `cleanup-app` leaves its Sofia Deployment at 0 for the owner to start after the swap |
| `island-down` | window | deletes `island-postgres`, `island-garage`, `island-redis` and `island-proxy`. The Postgres and Garage data stay |
| `marker-clear` | window | clears the marker in Vault and Workers KV |
| `tether-resume` | window | starts `physical-node-tether.timer` again |
| `precision-off` | window | first asks the Precision which T3 turns run there (`t3-active-threads`). While one runs, it leaves the Precision and its plug on and says so, and its agents switch it off with `homelab precision off`; when it cannot tell, it fails and keeps the Precision on. Otherwise it runs `systemctl poweroff` on the Precision, waits up to 5 minutes for it to stop, waits 30 s more, then switches the plug off and reads its state until HA reports it off, for up to 60 s |

The last line is `Maintenance window closed. The Precision is off.`, or `Maintenance window closed. The Precision stays on for its T3 agents.` when a T3 turn kept it on. Island data stays under `/var/lib/state/island` on the Precision until the next `start` or `purge`.

### When `end` fails

If a restore, a row-count compare or a volume check fails, `end` stops for that app. A failed restore drops `<db>_restore`, so the next `end` starts from an empty one. It drops `<db>_restore`, lets the Sofia database take connections again, scales the Twin back up and keeps the Island data. The message ends with `the twin serves <app> again and the island data stays`, followed by the instruction to fix the cause and run `homelab maintenance end` again. Sofia Traefik serves the app from the Twin, so the app stays up. The marker stays set.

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

Use it when `start` failed and you do not want to finish it, or to close any **Drill batch**. It prints `Aborting the maintenance window opened at <time>.` and uses the moved set and list saved when the window opened.

1. `connectors-back` runs first, as in `end`.
2. The apps go back in reverse start order:
   - an app that has not finished `copy-db` gets `undo-app`: its Secret copies are deleted, its CronJobs resume, Sablier is turned back on and the Sofia Deployment goes back to its recorded replicas. For a group's owner, every other Deployment of its group comes back too, the Stopped writers included, such as the Authentik worker for Authentik. Sofia still holds its data;
   - an app that finished `copy-db` runs the `end` steps for that app;
   - an app already through `cleanup-app` is skipped.
3. The window-wide steps of `end` run: `island-down`, `marker-clear`, `tether-resume` and `precision-off`.

The last line is `Maintenance window aborted. The Precision is off.`, or ends `The Precision stays on for its T3 agents.` as for `end`. With no window open, it prints `No maintenance window is open.` and exits 0. A marker with no window record is cleared, and it prints `The marker was set with no window record; cleared it.`

## Purge Island data

```sh
homelab maintenance purge
```

It drops every `<db>_prewindow_<YYYYMMDD>t<HHMMSS>` database in Sofia, found by that name pattern, then runs `rm -rf /var/lib/state/island` on the Precision over SSH. If the Precision is off, its Island data stays and the next `start` wipes it. It refuses while a window is open. Run it once you trust the restored data.

## Climb the Drill ladder

A **Drill** runs the window with the R730 on, in **Drill batches** that each move more than the one before. It finds faults a few apps at a time, and no batch before the last one changes what a **Protected app** serves. A Protected app is a namespace in restart group `1-critical` or `2-user-facing`. Climb the rungs in this order before the first real window (outcome.ladder):

```
 trial  --pass-->  app basket  --pass-->  nice-to-have  --pass-->  outage (at night)
 Twin trial of      basket moves,          every Moved app of        full start, Sofia connectors off,
 every app; Sofia   Sofia edge kept        group 3-nice-to-have      Precision cut off from Sofia 30 min
 unchanged                                 moves, Sofia edge kept
 closes itself      closed by end          closed by end             closes itself
```

| Rung | Command | Moves | Closes with |
|---|---|---|---|
| 1 | `homelab maintenance drill trial` | nothing in Sofia. Every moved Deployment gets a **Twin trial** | itself |
| 2 | `homelab maintenance drill app basket` | the named namespaces. `app` takes one or more | `homelab maintenance end` |
| 3 | `homelab maintenance drill nice-to-have` | every Moved app whose namespace is in group `3-nice-to-have` | `homelab maintenance end` |
| 4 | `homelab maintenance drill outage` | the whole moved set, as `start` does | itself |

`homelab maintenance abort` closes any batch. `start` stays the command of a real window.

### Before each batch

1. Log in to Vault. Your token needs write on `secret/maintenance` and on `secret/maintenance-drills`, where each batch records its result.
2. Run `homelab maintenance check` and fix its blockers, as for a real window.
3. Avoid Tuesday 10:00-11:05 UTC.

`drill` reads the last result of the rung below from `secret/maintenance-drills` and refuses until it is a pass. The refusal names the rung to pass first. `trial` has no rung below it.

During every batch the Vault marker is set, and its window record names the batch and its moved namespaces. The Workers KV marker stays clear in every batch but `outage`, so the outage Worker behaves as outside a window. During `trial` the gate refuses nothing, because a Twin trial changes nothing in Sofia. During `app` and `nice-to-have` it refuses only the stacks and deploys of the moved namespaces (see "When the gate refuses").

### How a batch passes

Each batch probes the status class of `/` (2xx, 3xx, 4xx or 5xx) over public HTTPS from the devvm (drill.pass):

| When | Which hosts | Rule |
|---|---|---|
| before the batch opens | every moved host | the answers are the baseline |
| after each app's `twin` step | that app's hosts | polled every 5 s until the class matches the baseline, for 60 s at most. A degraded host's 5xx ends the poll and counts as degraded |
| while a `drill` verb or `end` runs | every Protected app host | polled every 30 s; the class must stay as it was |
| after `end` | every moved host and every Protected app host | the class must match the baseline |

Nothing probes between the moment `drill app` or `drill nice-to-have` returns and the moment `end` starts. A Protected host that fails and recovers in that time does not fail the batch, so watch the Protected apps yourself while the batch is open.

A batch passes only when its steps and `end` exit 0 and no probe drifts from the baseline. In `outage`, a host served from the Island or by a **Saved page** is not drift. While a Twin serves it, a degraded host's 5xx is not drift either: its Moved apps all read an Absent service that `absent.namespaces.<ns>` names, so Viktor accepted it down for the window (gate.absent-degraded). After `end` it must answer as at the baseline again. The record in `secret/maintenance-drills`, one key per batch, holds the time, the result, each failed probe, the degraded hosts as `<host>: needs <names>` and, for `trial`, the apps it did not try: those that sat it out and those whose trial Twin stayed Pending. The batch's last line, `Drill <batch> passed` or `drill <batch> failed`, names those apps and hosts too.

outcome.protected-untouched: no Protected app host may change its status class during `drill trial`, `drill app` or `drill nice-to-have`. A batch that breaks this fails, even when every step passed.

### 1. Twin trial

```sh
homelab maintenance drill trial
```

It checks that every moved Deployment can run as a **Twin** on the Island, while Sofia keeps serving every app. It does not scale, suspend, relabel or restore anything in Sofia. The steps:

| Step | For | What it does |
|---|---|---|
| `marker` | window | sets the Vault marker only |
| `wake`, `tether-pause`, `island-base`, `island-services` | window | as in `start` |
| `trial-copy` | each app | copies the app's database, PVCs and buckets to the Island while the Sofia app keeps running and writing |
| `trial-twin` | each app | creates the trial Twin and its NetworkPolicy, and waits until it is Available or Pending |
| `local-gate` | window | as in `start`: each moved host answers through `island-proxy` on the Precision |
| `trial-teardown` | window | deletes the trial Twins, their NetworkPolicies and copies, and the Island data |
| `island-down`, `marker-clear`, `tether-resume`, `precision-off` | window | as in `end` |

A trial Twin carries the label `island-trial: <app>` in place of the app's labels, so no Sofia Service selects it. `island-proxy` reaches it by its hostPort, as in a real window. Its NetworkPolicy admits traffic only from the node IP and other trial Twins, and lets it reach only those and DNS on the public resolvers. A Twin calls a sibling Twin at the node IP, and the node forwards that to the sibling's pod IP, so the policy must admit trial Twins by label. The Authentik server gets a trial Twin too, and `island-proxy` asks it for forward auth.

A trial Twin runs in the app's namespace beside the running Sofia app, under the namespace's ResourceQuota `tier-quota`. So it keeps its limits but requests cpu 10m and memory 32Mi, or less when a container already asks for less, and no ephemeral storage; the trial's copy helpers request the same. The trial then does not exhaust the quota's requests.cpu and requests.memory, which refused four trial Twins in the first trial. Limits count in full against the quota's limits.memory and pods: an app whose trial Twin would leave the quota no room for one more pod of the namespace's largest Sofia Deployment, a Sablier-parked one included, and the copy helpers sits the trial out, and the `skipped` line names the quota key. To give it a trial, raise the namespace's quota or lower the app's limits in its stack. A trial does not check that the moved set fits the Precision; `check`'s memory sum does.

A PVC copy reads the volume from a sender pod on the node where the app's running pod mounts it. An app with a volume that attaches to one node and no running pod, such as one Sablier has parked, sits the trial out: a sender would hold the volume on another node, and the app's next pod could not attach it. The trial prints `skipped ... sits the trial out` for it, and it does not fail the trial.

The copies are taken while Sofia writes, and the trial throws them away. A torn copy weakens the trial, never the data.

Read a failed trial with care. An app that calls an outside API as it starts fails its readiness in a trial, because the trial Twin can reach only the Island. In a real window it reaches the internet. That is a fault of the trial, not of the window: check what the Twin's log says it could not reach.

If an app's trial step fails, the batch does not stop. The trial records that app as failed, goes on with the other apps, closes itself and names the failed apps in its last line. Fix the cause and run `drill trial` again. Only when the close itself fails does the trial stay open: then run `homelab maintenance abort` to finish closing it.

### 2. One app: basket

```sh
homelab maintenance drill app basket
```

It runs `start`'s window steps and app steps for the named namespaces, then `placement` and `local-gate`, and stops there. It skips `island-edge`, `sofia-connectors-off` and `public-gate` (drill.no-edge): the Sofia connectors keep running, no island connector exists, and Sofia Traefik reaches each Twin through its Service. basket's hosts answer from the Twin, and basket-worker is at 0 as a **Stopped writer**. Each moved app is down for about a minute at its switch.

It refuses a Protected app by name before it changes anything, and it refuses a namespace whose **Database group** would stop a Deployment of a Protected app.

Watch basket and the Protected apps for a while, since nothing probes them until `end`, then close the batch:

```sh
homelab maintenance end
```

### 3. Every nice-to-have app

```sh
homelab maintenance drill nice-to-have
```

It moves every Moved app whose namespace is in restart group `3-nice-to-have`, with the same steps as `drill app`. It leaves out, and names, an app whose Database group would stop a Deployment of a Protected app. Close it with `homelab maintenance end`.

### 4. Outage simulation

Run it at night, when few people use the apps. With the R730 still on, it serves every host as if the R730 were gone.

```sh
homelab maintenance drill outage
```

1. The quiet gate runs, as for `start`.
2. The full `start` runs, with the Workers KV marker, the island connectors, `sofia-connectors-off` and `public-gate`.
3. **The cut.** On the Precision, an nftables table `inet island-cut` drops traffic to every range in `precision.sofia_networks`. It accepts loopback first, and it keeps the Precision's own Calico blocks and its IPv6 node network `2001:470:5a7f:8::/64`, which lie inside Sofia's ranges. The CLI reads the blocks from `blockaffinities.crd.projectcalico.org` for `dell-worker` just before the cut, because Calico may claim a second block while `start` creates the Twins. A `systemd-run --on-active=30min` timer on the Precision deletes the table, so the cut ends even if the CLI dies.
4. During the cut the CLI probes every host over public HTTPS from the devvm. Hosts that stay in Sofia show Saved pages or outage pages, since `island-proxy` can no longer reach Sofia Traefik.
5. It waits until SSH to the Precision works again and `nft list table inet island-cut` fails, then runs `end`.

While the cut holds:

- SSH from the devvm to the Precision fails. The devvm is `10.0.10.10`, inside `10.0.0.0/8`, so the replies are dropped. The CLI makes no call to the Precision until the cut is gone.
- `kubectl get nodes` shows `dell-worker` NotReady. That is expected.
- **Do not reboot the Precision.** Its State volume unlocks through Tang in Sofia, which the cut hides, so the Island data would stay locked.
- Sign in through Authentik on one OIDC app and on one forward-auth host, and check that an anonymous request to the forward-auth host gets the sign-in page.

Time Authentik's `scale-down` to its `twin` step, and at `end` its `twin-down` to its `cleanup-app` step. Sign-in is down only for those two spans (outcome.signin-down).

If the CLI dies during the cut, wait until 30 minutes after the cut began, check that `ssh wizard@192.168.8.20 sudo -n nft list table inet island-cut` fails, then run `homelab maintenance end`.

### The quiet gate

`start` and `drill outage` refuse while another user of the devvm is active (start.quiet-gate). The users come from `/etc/ttyd-user-map`, minus you. A user is active when, in the last 30 minutes, one of these changed:

- a message recorded in a session file under `~/.claude/projects`, `~/.codex/sessions` or `~/.pi/agent/sessions` (a file that only changed, as an open but idle Claude session's does about hourly, is not a message);
- a tmux session, by its `session_activity`.

The CLI reads both as that user with `sudo -n -u <user>`. A user's agent that runs in tmux or records messages counts as that user. The refusal names the active users. Ask them, or wait. To go ahead anyway, pass `--despite-users`:

```sh
homelab maintenance drill outage --despite-users
```

The gate also refuses when `/etc/ttyd-user-map` is missing or a read fails, because it cannot tell who is online. `--despite-users` skips the gate entirely, so it overrides that refusal too; use it only when you know who is online.

## When the gate refuses

The gate prints `maintenance-gate: refused stack <name>: <reason>`, or `refused deploy <ns>/<deploy>` for a deploy. Then `scripts/tg` prints `stack '<name>' was refused by the maintenance gate; its reason is above`, and `first-party-deploy` prints `deploy of <app> refused by the maintenance gate`.

| `<reason>` starts with | Meaning |
|---|---|
| `Vault secret/maintenance#active is true` | a window or an `outage` batch is open. Run `end`, or `abort` for a window you do not want |
| `drill batch <batch> is open and` | a `drill app` or `drill nice-to-have` batch is open, and this stack's `.tf` or `.hcl` files, or this deploy, touch a namespace it moved. The reason names the namespaces. Wait for the batch to close, or close it with `end` or `abort` |
| `marker unreadable: Vault secret/maintenance#state unreadable` | the marker is set and the gate cannot parse the window record, so it cannot tell which namespaces a batch moved and refuses everything. Close the window with `end` or `abort` |
| `this Vault token cannot read ...` | your token lacks a grant. It says nothing about a window. Use an admin or CI token, or push and let CI apply |
| `marker unreadable: the Vault token is missing, expired or revoked` | run `vault login -method=oidc` and retry |
| `marker unreadable:` anything else | a window may or may not be open. Vault is down or answered something unexpected. While the R730 is off this is expected; otherwise fix Vault and retry |

During `drill trial` the gate passes every stack and every deploy, and prints `drill batch trial is open and gates nothing`: a Twin trial changes nothing in Sofia. During `drill app` or `drill nice-to-have`, the gate refuses only what touches a moved namespace (gate.drill-scoped): a stack whose `.tf` or `.hcl` files hold that namespace as a quoted string, and a deploy into it. Every other stack and deploy passes. The match is by text, so a namespace created by a stack of another name is covered, such as `website` in `stacks/blog`, and a stack that only mentions the name is refused too. During `outage`, a real window, or a window record with no batch in it, the gate refuses every stack and every deploy (gate.window-wide).

## Change what moves

Every Deployment moves unless the list or the rules keep it in Sofia, so a new app takes part in the next window with no list edit. To change that, edit `maintenance-apps.yaml`:

| You want | Edit |
|---|---|
| a namespace, or one Deployment, to stay | add `{namespace: <ns>, deployment: <name>, reason: "..."}` under `exclude`. Leave out `deployment` for the whole namespace |
| an app to move without a Sofia service it can do without | add the name to `absent.namespaces.<ns>`, or to `absent.shared` when every app may lose it. A name is a host, `<service>.<namespace>`, `ns:<namespace>` or an IP address |

Then run `homelab maintenance check` and read the moved set and `Staying:`. Commit the change. An open window keeps the list it saved at `start`.

The reasons a Deployment stays are in `docs/architecture/maintenance-window.md`, "The move rules". Some need a change in the app's stack instead: a container with no memory request or limit, a PVC over 1Gi, or a password in plain text. `container <name> asks for <resource>, which the Precision does not run`, such as `nvidia.com/gpu` for stremio's player, means the app needs a GPU or another device: it stays, and no list entry moves it.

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
