# ADR-0052: Viber runtime install and key capture

- Status: Superseded by ADR-0053 (2026-12-21) — the Linux-pod + `.deb` + memory-scan design never linked (Viber for Linux would not link any account), and memory key capture proved unreliable. Viber now runs as a Windows relay with a deterministic frida/Qt key hook.
- Date: 2026-12-21
- Related: `specs/003-viber/spec.md`, `specs/003-viber/research.md`, `specs/003-viber/contracts/pod-helper.md`, `docs/architecture/viber.md`, `stacks/viber/`, `images/viber-session/`

## Context

Claude sessions on the devvm read and send Viber messages as the account owner. Viber has no free API for a personal account. Its bot API is paid per bot and cannot act as a person. The only way in is a Viber Desktop install, linked to the owner's phone as a desktop device.

Three facts shape the install:

- **No redistribution.** Viber's licence does not allow it. The image is built by public GitHub Actions in a public repo (ADR-0002), and many packages here are public, so an image that holds Viber is one visibility change away from redistributing it. The `viber-session` package is private and holds no Viber binary.
- **An encrypted store.** Viber Desktop keeps messages in `viber.db`, encrypted with SQLCipher and Viber's own key transform. Stock SQLCipher 4 fails the page 1 check with the right key under every compatibility mode from 2 to 4. Viber's own Qt sqlite plugin opens the store after `PRAGMA hexkey='<key>'`. Viber's sqlite is linked into its binary, so `sqlite3_key` cannot be hooked.
- **Memory.** A linked client uses about 300 MB while it runs, and calls are rare.

## Decision

1. **Install at start, pinned.** The image `viber-session` holds no Viber binary. On a volume without the package, the entrypoint downloads the `.deb` from `VIBER_DEB_URL`, checks it against `VIBER_DEB_SHA256` and unpacks it onto the account's encrypted volume with `dpkg -x`. A mismatch stops the pod. Later starts reuse the package (build.pinned-viber).
2. **Catch the key from memory.** Viber starts with an `LD_PRELOAD` shim that wraps libc `memcpy`. It writes the first buffer that holds `PRAGMA hexkey` once to `/run/viber/key`, a memory-backed volume, mode 600. No log, volume, Vault path or command output holds the key (key.memory-only).
3. **Read through Viber's plugin.** A small Qt program in the image loads Viber's own sqlite plugin from the unpacked package. It sends the captured pragma and queries a copy of the store in memory. Viber's live files are never written.
4. **Sleep in the pod.** A watchdog in the pod scales its own StatefulSet to 0 after 30 minutes with no call. A Role limited to that StatefulSet allows it. The CLI wakes the pod on the next call (sleep.idle-stop).
5. **Send through the window.** The helper drives Viber on its virtual screen with `xdotool`. It reads the open chat's title through the accessibility bus and types nothing when the title is not the named chat (send.checks-open-chat). The send counts only when the store shows the outgoing message.

The repo writes its own shim and Qt program. It copies no code from viber-bridge, a public project that uses the same `memcpy` method on Linux, because that project has no licence.

## Considered options

- **A private image with Viber inside and a pull secret.** We rejected it. It adds a private registry path and a secret for the same result, and the CI that builds it is public.
- **A desktop image that installs Viber from apt at start.** We rejected it. It installs the newest build, not a pinned one, and carries a full desktop.
- **Stock SQLCipher with the captured key.** We rejected it. It fails the page 1 check on every compatibility mode, because of Viber's key transform.
- **Scan `/proc/<pid>/mem` for the pragma.** We kept it as the fallback if the shim catches nothing on a new build. The key string is in Viber's memory in ASCII and UTF-16 form.
- **Read the screen instead of the store.** We rejected it. It is slow and fragile, it opens chats, and it loses media.
- **A CronJob that stops idle pods.** We rejected it. A check every minute starts 1,440 pods a day; the watchdog needs none.
- **The Viber bot API for sending.** We rejected it. It costs money per bot and sends as a bot, not as the owner.

## Consequences

- Viber's CDN URL serves only the newest build. Once it moves, a new or rebuilt volume fails the checksum until someone moves the pin on purpose. The volume holds one build, because each install deletes the previous one, so a rollback also needs an Internet Archive URL for the old build. The steps are in `docs/architecture/viber.md`, "Bump the pinned Viber version".
- A new Viber build can change the key transform, the pragma, or the plugin. Each bump needs a read and a send checked before it counts as done.
- Each new volume makes one download from Viber's CDN. No other outside request is made, apart from Viber's own traffic.
- Viber opens its store at each start with no input, so the volume holds what Viber needs to derive the key. The volume's encryption protects the store at rest. Keeping the plain key in memory keeps it out of logs, backups and the repo.
- The `memcpy` shim runs inside Viber's process. A Viber build that copies the pragma in another way leaves the key file empty. The helper then reports `starting`, and reads fail with `Viber is starting`.
- Sending depends on Viber's window layout and its accessibility tree. A layout change breaks sends, not reads. The title check makes that failure send nothing.
- A sleeping account uses no memory or CPU. The first call after sleep waits up to 90 seconds for Viber to start and sync.
