# Viber

A Claude session on the devvm can read and send Viber messages as an account owner. It runs `homelab message read|send|contacts|link --via viber`. Each account is a Viber Desktop for Linux install in its own pod, linked to the owner's phone as a desktop device. The pod sleeps when nobody uses it.

The behaviour is specified in `specs/003-viber/spec.md`. The requirement IDs below come from that file. The fixed seam between the CLI and the pod is `specs/003-viber/contracts/pod-helper.md`. Why Viber is installed at run time and how the store key is caught: ADR-0052.

| Part | Where |
|---|---|
| CLI verbs | `cli/message_viber.go` |
| Pod image `viber-session` | `images/viber-session/`, built by GitHub Actions `build-viber-session.yml` |
| Namespace, StatefulSet, volume, access | `stacks/viber/` |
| Accounts | one entry per account in the CLI account map and in the stack |

## How it works

```
devvm: homelab message ... --via viber
   |  caller's own kubeconfig
   |-- scale StatefulSet to 1 if asleep, wait for Ready and sync
   +-- kubectl exec viber-<account>-0 -c viber -- viber-helper <subcommand>
                                                    |
pod viber-<account>-0, namespace viber              |
   Xvfb virtual screen                              |
   Viber Desktop, started with the key shim --> /run/viber/key  (memory only)
   viber-helper  <-- JSON lines --------------------+
      read:  copy viber.db to /run/viber/tmp, open it through Viber's own sqlite plugin
      send:  drive Viber's window, check the chat title, confirm in the store
   idle watchdog --> scales its own StatefulSet to 0 after 30 idle minutes
   /data  = encrypted volume: Viber profile and the unpacked Viber package
```

### One pod per account

Each account has one StatefulSet with one replica at most, `viber-<account>`, and one 5 Gi volume on `proxmox-lvm-encrypted`. The container runs as uid 1000 with `HOME=/data`, so Viber's profile lives on the volume and survives restarts (profile.survives-restart). Two memory-backed volumes hold the rest: `/run/viber` for the key, the activity mark, the send lock and scratch copies, and `/dev/shm` for Viber itself.

Viktor's account is `viktor`: StatefulSet `viber-viktor` in the admin-only namespace `viber`. The CLI maps the OS user `wizard` to it, with the time zone `Europe/London`. A user with no entry gets `no Viber account for <user>` (access.own-account-only). A new account is one new entry in the stack and in the CLI map (access.one-pod-per-account). The CLI execs into the pod with the caller's own kubeconfig, so namespace rights decide who reaches which account. No service, port or token is added.

### Sleep and wake

| State | What runs | Memory |
|---|---|---|
| asleep | nothing; StatefulSet at 0 replicas, the volume stays | 0 MB |
| waking | the CLI scaled it to 1; Viber starts and syncs | rising |
| awake | Viber, Xvfb, the watchdog | about 300 MB |

Every helper call touches `/run/viber/last-call`. The watchdog in the pod checks that mark every minute. After `VIBER_IDLE_MINUTES` minutes, 30 by default, it patches its own StatefulSet to 0 replicas with the pod's ServiceAccount (sleep.idle-stop). Its Role allows `get` and `patch` on the `scale` of that one StatefulSet, and nothing else, so the pod cannot change its own template. A sleeping account costs no pod runs, because no CronJob checks it.

A call on a sleeping account prints `waking Viber`, scales the StatefulSet to 1 and waits for Ready. It then polls `viber-helper status` until the account is linked and the newest message has not changed for 5 seconds, at most 90 seconds (sleep.wake-on-call). Viber is expected to deliver the messages that arrived while the pod was asleep during that wait; outcome.wake-syncs-missed checks it. OpenTofu ignores `replicas`, because the CLI and the watchdog own it.

### Installing Viber at start

The image holds no Viber binary, because Viber's licence does not allow redistribution. The ghcr package `viber-session` is private anyway; the pod pulls it with the `ghcr-credentials` secret that Kyverno clones into namespace `viber`. At start the entrypoint checks `/data/viber-pkg/<VIBER_VERSION>/`. If it is missing, it downloads `VIBER_DEB_URL`, checks the file against `VIBER_DEB_SHA256` and unpacks it there with `dpkg -x`. A failed download or a checksum mismatch scales the account to 0 and logs why, so the pod does not loop through downloads (build.pinned-viber). After a new install it deletes every other version folder under `/data/viber-pkg/`, so the volume holds one build only. Later starts reuse the unpacked package and download nothing.

The first start on an empty volume, and the first start after a bump, downloads the package and unpacks it, about 480 MB unpacked. That takes some minutes. Readiness waits for the Viber process, so the pod is not Ready and the CLI prints `Viber is starting` until the install ends. A restart during the install deletes the partial download and starts it again.

### Catching the store key

Viber encrypts its message store, `/data/.ViberPC/<number>/viber.db`, with SQLCipher and its own key transform. When Viber opens the store it runs `PRAGMA hexkey='<key>'`. Viber's sqlite is linked into the binary, so the key call cannot be hooked directly. The entrypoint starts Viber with a small `LD_PRELOAD` shim that wraps libc `memcpy`. The first buffer that holds that pragma is written once to `/run/viber/key`, mode 600. Every call then passes through unchanged.

`/run/viber` is memory-backed, so the key is gone when the pod stops. It is never written to the volume, a log, Vault or the repo, and no helper output contains it (key.memory-only). Until the key file exists, `status` reports `starting`. The shim and the store harness mark their processes not dumpable, so no core file can carry the key to disk.

### Reading

Stock SQLCipher cannot open the store, even with the right key. The helper opens it through Viber's own Qt sqlite plugin from the unpacked package, using a small Qt program in the image. Each call copies `viber.db` and its `-wal` file to `/run/viber/tmp`, queries the copy and deletes it. The `-shm` file is left out, because SQLite rebuilds it. When Viber writes to either file during the copy, the copy is taken again, up to 5 times. Viber's live files are only read, so a read never marks a message as read and never opens a chat in Viber (read.no-writes).

The helper returns JSON lines. The CLI formats them as time, sender and text, marks forwarded messages with `[fwd]`, and copies each downloaded media file to `~/.local/share/homelab/viber/<chat>/<event id>.<ext>`, folders 700 and files 600. A file it already holds is not copied again. Media that Viber has not downloaded prints as `not downloaded`. The store's tables and columns are in `specs/003-viber/data-model.md`.

### Sending

Viber has no free API for a personal account. The helper drives Viber's window on the virtual screen:

1. Take `/run/viber/send.lock`, so sends to one account run one at a time (send.one-at-a-time).
2. Focus the window, search for the chat name and open the first result.
3. Read the open chat's title through the accessibility bus and compare it with the resolved chat. On a mismatch it types nothing and returns `wrong_chat` (send.checks-open-chat).
4. Paste the text from the clipboard and press Enter.
5. Poll a fresh copy of the store for an outgoing message with the same text in that chat, up to 30 seconds (send.confirmed-in-store).

The CLI resolves the chat by exact name first, shows a preview and asks for `y`, unless `--yes`. `--dry-run` stops after the chat is resolved. Every attempt adds one line with `via: viber` to `~/.local/state/homelab/message-audit.jsonl` (send.audit).

### Linking

Linking needs no outside request. `viber-helper status` takes a screenshot of the virtual screen and decodes the QR code on it. The CLI prints the code again from that payload in the terminal and saves it as `~/.local/share/homelab/viber/qr.png`. The owner scans it from the phone. The CLI polls every 3 seconds for up to 10 minutes and shows each new code. Once the profile holds `viber.db`, the account is linked. Link never presses a button in Viber. When the screen holds no QR code, the CLI saves a screenshot and exits 1 (link.no-auto-refresh).

### Network

The pod reaches Viber's servers through the home internet connection, the same address as the owner's other desktops. Namespace `viber` has no NetworkPolicy.

## Operating it

| Task | Command |
|---|---|
| Read a chat | `homelab message read --via viber --to "<chat>" [--limit N]` |
| List chats | `homelab message contacts --via viber [--search q]` |
| Send text | `homelab message send --via viber --to "<exact chat name>" "<text>"` |
| Link the account | `homelab message link --via viber` |
| Pod state | `kubectl -n viber get sts,pods` |
| Helper state | `kubectl -n viber exec viber-viktor-0 -c viber -- viber-helper status` |

A StatefulSet at `0/0` is the normal idle state, not an outage. Every verb wakes it.

### Link the first time

1. Have the phone ready. Run `homelab message link --via viber`. On an empty volume the pod installs Viber first, so this run usually ends with `Viber is starting` after 90 seconds. Do not restart the pod. Follow the log with `kubectl -n viber logs -f viber-viktor-0 -c viber` until it prints `installed Viber <version>` and `starting Viber`, then run link again.
2. On the phone, open Viber, then More, then the QR icon, and scan the code in the terminal or in `qr.png`.
3. Wait for `linked`. Viber then syncs the history to the pod. The first sync takes some minutes.

### Link again after the phone removes the device

When the phone removes the desktop device, Viber shows its login code over the old profile. The helper reports `logged_out` and reads fail. A login code inside an open chat does not count; the helper ignores codes while the chat view is on screen. Run `homelab message link --via viber` again and scan the new code. If link reports `no QR code on screen`, open the screenshot it saved. Viber is showing a dialog. Link does not press buttons, so restart the pod with `kubectl -n viber delete pod viber-viktor-0`. Run link again when the pod is Ready.

### Bump the pinned Viber version

Viber's CDN URL serves only the newest build. Running pods keep their unpacked package, but a new or rebuilt volume fails the checksum once the CDN moves. The entrypoint keeps one build on the volume: after it installs a new build, it deletes the old one. A rollback therefore downloads the old build again, and the CDN no longer has it. Find the old build's Internet Archive URL before you bump.

1. Note the current `url`, `sha256` and `version` in `local.viber_deb` in `stacks/viber/main.tf`. If `url` is the CDN URL, find an Internet Archive snapshot of the same build, as described below, and check that its sha256 is the same. This is the rollback URL.
2. Download the new build: `curl -fsSLo viber.deb https://download.cdn.viber.com/cdn/desktop/Linux/viber.deb`.
3. Read its version with `dpkg-deb -f viber.deb Version` and its checksum with `sha256sum viber.deb`.
4. Set `version`, `sha256` and, for a build that is not on the CDN, `url` in `local.viber_deb`. The pod gets them as `VIBER_VERSION`, `VIBER_DEB_SHA256` and `VIBER_DEB_URL`. Commit; CI applies it.
5. Restart the pod with `kubectl -n viber delete pod viber-viktor-0`, or let the next call wake it. The entrypoint downloads and unpacks the new build, then deletes the old one. Wait for `installed Viber <version>` in the pod log.
6. Check a read, a link status and a send to a test chat. A new build can change the key transform or the plugin.
7. To roll back, set `version` and `sha256` to the old values and `url` to the rollback URL from step 1. Commit, and restart the pod. Do not set `url` back to the CDN URL: the CDN serves the new build, the checksum does not match, and the pod restarts again and again.

Older builds are on the Internet Archive. Look up the CDN URL on `web.archive.org`. Each snapshot is one build. Set `url` to the snapshot's file URL and check its checksum the same way.

## Recovering

| Symptom | Likely cause | Fix |
|---|---|---|
| `Viber is starting` after 90 s | The pod is still installing Viber, Viber is slow, or the shim caught no key | Read the pod log first. If it shows `downloading Viber` and no `installed Viber`, wait and do not restart; a restart starts the download again. Otherwise run `viber-helper status` and restart the pod once. If it stays `starting`, the key capture broke; check whether the Viber version changed. |
| Pod restarts at start, log names a checksum | The CDN moved to a new build and the volume has no package yet | Bump the pin, above. |
| Pod Pending | The encrypted volume did not attach | `kubectl -n viber describe pod viber-viktor-0`, then the storage runbooks. |
| `cannot open the Viber message store: no room in /run/viber to copy it` | The store outgrew the memory-backed `/run/viber` | Raise the `/run/viber` size_limit and the memory limit in `stacks/viber/main.tf`. |
| `cannot open the Viber message store` with no cause | Wrong or stale key, or a Viber build whose key transform changed | Restart the pod; the key is caught again. After a bump, roll back with the Internet Archive URL, as in the bump steps above. |
| `Viber is not linked` | The profile has no store yet | Link the first time, above. |
| Device logged out | The phone removed the desktop device | Link again, above. |
| `wrong chat open in Viber` | Search opened another chat first | Nothing was typed. Use the exact chat name from `contacts`. |
| `not confirmed within 30 s` | Viber did not record the message | Read the chat before a retry. The message may have gone out late. |
| Pod scaled to 0 right after a wake, log says `checksum mismatch` or `download failed` | Viber's CDN moved to a new build, or the download failed | Bump the pin, above. |
| Pod never sleeps | The watchdog cannot patch its StatefulSet | Pod log; check the `viber-<account>-self` Role and RoleBinding in the stack. |

Deleting the profile folder `/data/.ViberPC` is a last step and needs the owner's OK. The owner then links again, and Viber syncs from the phone what it still holds.

## Not done

- Sending photos, files or voice notes. Send is text only (send.text-only).
- Voice note transcription. A voice note prints as its saved path.
- Asking Viber to download media. Only media that Viber Desktop downloaded on its own is saved.
- A second account. emo's account comes later as one more entry, in his own namespace `emo`.
