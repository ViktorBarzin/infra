# Research: Codex budget

All facts were checked on the devvm on 2026-12-12. Code facts come from Codex source tag `rust-v0.177.3`.

## Where the gate hooks in

- **Decision**: A managed `UserPromptSubmit` hook and a managed `Stop` hook in `/etc/codex/requirements.toml`. The same file pins `[features] hooks = true`.
- **Rationale**:
  - Managed hooks are always enabled and trusted, and a user's own config cannot switch them off one by one (`hooks/src/discovery.rs`).
  - Hooks run inside the core session, so they also run under T3's `codex app-server` (`core/src/session/mod.rs`).
  - T3 starts `codex` through the wrapper with no `CODEX_HOME` of its own, so it reads the same system layer.
  - A hook stops a prompt with exit 0 and `{"continue":false,"stopReason":"..."}`. T3 shows the reason only for this "stopped" form. A `decision:block` stops the turn too, but T3 shows nothing.
- **Alternatives considered**:
  - A check in the wrapper `/usr/local/bin/codex`. It runs only when the process starts, and T3 keeps one app-server alive for many turns.
  - Per-user `hooks.json` files. Users can edit them, and each needs a `trusted_hash`.

## Reading the usage

- **Decision**: `GET https://chatgpt.com/backend-api/wham/usage` with a Bearer access token from `/opt/codex-shared/auth.json` and the `chatgpt-account-id` header. This is the same request Codex makes for `/status`. The response gives `rate_limit.primary_window` and `rate_limit.secondary_window`, each with `used_percent`, `limit_window_seconds` and `reset_at`, plus `limit_reached`.
- **Rationale**: It is the only source that includes Anca's use off the devvm.
- **Alternatives considered**: The `rate_limits` in our own session logs cost no call, but they go stale whenever no **Borrower** is working.
- **Token handling**: If the access token's `exp` has passed, skip the **Reading**. Codex renews the token on its next run, and the reader never does (reading.no-sign-in-renewal).

## Why auth.json went to 0600

Codex 0.177.3 writes the auth file through the link: it writes a temp file with mode 0600 and renames it over the old one. After that the user whose session renewed the token owns the file, and the rest of the group cannot read it. `stage_shared_auth` repairs the file only when it is missing. A root `.path` unit that restores mode 0660 on every change closes this gap (signin.group-readable).

## Storage

- **Decision**: JSON-lines files in `/var/lib/codex-budget`, group `codex-shared`, mode 2770.
- **Rationale**:
  - Hooks run as each user, so they need a store they can all write.
  - The volume is about 4,000 lines in 12 weeks.
  - The CLI has no SQLite dependency today.
- **Alternatives considered**: Prometheus. Viktor chose the CLI view only, and a gate should not depend on the cluster.

## Issue filing

The reader runs as `wizard`, whose Forgejo token is in `~/.git-credentials` (the `file-issue` skill route). A gate that hits 401, 403 or 429 while running as emo writes a **Stop**. The next timed run then files the issue.

## Burndown in T3

The installed T3 release, v0.1.17-nightly.20261218.6412, documents current limits in `docs/user/usage.md`. The built-in `/usage-limits` needs no agent turn. The Limits view shows current pace, but lacks the shared Reserve and historical line. The skill menu and thread renderer can present a snapshot without a new service or T3 edits.

Stored readings can return to zero before the reported reset. A moving reset at zero gives no reliable measure of unused capacity that expired.

## Automatic second opinions

The ordinary budget answers whether a Borrower may start a turn. A separate question is whether the agent should spend that allowance on a second opinion. Only the agent deciding to request the review knows the unresolved question and the main model family. The shared meter describes the whole account.

At 4% weekly usage the straight line catches up 7 hours and 28 minutes after the window begins, assuming no further usage. Both explicit access and an automatic Pace block can therefore be shown at the same time.

## Removing the gate (2026-12-27)

Viktor removed the prompt gate and chose to manage the account by hand. The managed `UserPromptSubmit`, `Stop` and `SubagentStop` hooks left `/etc/codex/hooks.json` and the Pi extension, and with them the Reserve, Allowance, Yield, Override, Ceiling and Owner-away rules and the turn records. The "Where the gate hooks in" decision above is superseded. The Readings stay: they are the only record that includes Anca's use off the devvm, and the proposed burndown needs their history. The Pi extension's `when.piProvider` filter existed only for these hooks and went too.
