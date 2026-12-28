#!/usr/bin/env bash
# Idempotent machine-wide host base for the devvm Claude Code Workstation.
# Run as root. Sets up ONLY machine-wide state: the apt toolset, node + claude-code,
# kubelogin, and /etc/skel defaults (launcher and tmux UX). The enforced agent
# config (Claude managed settings, the org policy, the agent hooks) is
# playbooks/devvm.yml's alone since 2026-12-19.
#
# PER-USER provisioning (accounts, per-tier groups, kubeconfig, secrets, infra
# clone) lives in t3-provision-users.sh — NOT here. Safe to re-run.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ $EUID -eq 0 ]] || { echo "setup-devvm.sh: must run as root" >&2; exit 1; }
log() { echo "[setup-devvm] $*"; }

# 1) apt toolset (declarative manifest; full-line AND inline comments stripped).
# Passing an inline comment through makes apt treat the whole remainder as part
# of the package name (e.g. "golang-go # builds ..."), breaking every rebuild.
mapfile -t PKGS < <(sed -E 's/[[:space:]]+#.*$//' "$HERE/packages.txt" | grep -vE '^[[:space:]]*(#|$)')
log "apt: ensuring ${#PKGS[@]} packages present"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y "${PKGS[@]}" >/dev/null

# 2) node >= 18 — needed for the t3 CLI (npm-global, below). NOT for claude-code:
#    claude-code is the per-user NATIVE install (the recommended, self-updating
#    ~/.local/bin/claude), provisioned per user by t3-provision-users
#    (install_user_claude_native) and self-bootstrapped by start-claude.sh on first launch.
#    We deliberately do NOT `npm install -g @anthropic-ai/claude-code` — npm/npx is not the
#    recommended runtime, and a system-wide npm copy just shadows/duplicates the per-user
#    native installs everyone auto-migrates to anyway.
need_node=1
if command -v node >/dev/null; then
  [[ "$(node -v | sed 's/^v\([0-9]*\).*/\1/')" -ge 18 ]] && need_node=0
fi
if [[ $need_node -eq 1 ]]; then
  log "node: installing NodeSource 22.x"
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
  apt-get install -y nodejs >/dev/null
fi

# 2a) ~/.local/bin on PATH for all LOGIN shells (machine-wide). The native claude install
#     lives at ~/.local/bin; this guarantees login shells (SSH, etc.) find it regardless of
#     whether the per-user native-installer rc edit ran. (The terminal launcher sets PATH
#     itself, and t3-serve@.service hard-sets PATH in the unit.)
install -d -m 0755 /etc/profile.d
cat > /etc/profile.d/10-local-bin.sh <<'PROFILE_EOF'
# Native per-user installs (e.g. claude-code) live in ~/.local/bin — put it on PATH.
# Guarded so it never duplicates. Sourced by login shells (bash via /etc/profile; zsh
# login via /etc/zsh/zprofile -> /etc/profile).
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
PROFILE_EOF
chmod 0644 /etc/profile.d/10-local-bin.sh
log "/etc/profile.d/10-local-bin.sh (~/.local/bin on PATH for login shells)"

# 2a-ii) Load the per-user long-lived Claude setup-token into INTERACTIVE shells.
#     start-claude.sh + t3-serve@.service already load ~/.config/claude-auth-sync/
#     claude-oauth.env (CLAUDE_CODE_OAUTH_TOKEN, materialized by claude-auth-sync
#     from the user's OWN Vault setup_token). A plain interactive `claude` did NOT
#     get it, so a heavy-agent user (emo) saw "Not logged in · Please run /login" in
#     a fresh terminal even while the token was valid and their agents ran. Load it
#     here too. Per-user ($HOME), guarded, no-op for users without a setup-token;
#     NEVER a shared token (that would collapse identities — see
#     docs/runbooks/claude-auth-renew-workstation.md).
cat > /etc/profile.d/25-claude-oauth-token.sh <<'PROFILE_EOF'
# Load the per-user long-lived Claude setup-token so interactive `claude` uses it.
# Guarded, per-user, no-op without a token. Sourced by bash login (/etc/profile)
# and by zsh via /etc/zsh/zshenv (Debian's zsh zprofile does NOT source /etc/profile).
# A user switched to the agent pool (roster agent_pool; the key file below)
# signs in through the Pool's apiKeyHelper. With the setup-token also set, every
# new Claude Code session warns that both are set, so it is left out, and one
# inherited from a parent is dropped. Switching back removes the key file.
_cc_oauth_env="$HOME/.config/claude-auth-sync/claude-oauth.env"
if [ -r "$HOME/.config/agent-pool/client-key" ]; then
  unset CLAUDE_CODE_OAUTH_TOKEN
elif [ -r "$_cc_oauth_env" ]; then
  set -a; . "$_cc_oauth_env"; set +a
fi
unset _cc_oauth_env
PROFILE_EOF
chmod 0644 /etc/profile.d/25-claude-oauth-token.sh
# Debian's /etc/zsh/zprofile is inert (does NOT source /etc/profile), so profile.d
# is invisible to zsh login/interactive shells — and emo has no personal rc files.
# Source the loader from /etc/zsh/zshenv (read on EVERY zsh invocation). Idempotent.
if ! grep -q '25-claude-oauth-token.sh' /etc/zsh/zshenv 2>/dev/null; then
  cat >> /etc/zsh/zshenv <<'ZSHENV_EOF'

# Load the per-user Claude setup-token for zsh (login, ttyd/tmux panes, scripts):
# Debian's /etc/zsh/zprofile does NOT source /etc/profile, so profile.d is missed.
[ -r /etc/profile.d/25-claude-oauth-token.sh ] && . /etc/profile.d/25-claude-oauth-token.sh
ZSHENV_EOF
fi
log "claude setup-token interactive loader (/etc/profile.d/25 + /etc/zsh/zshenv hook)"

# 2c) Claude telemetry resource attributes (infra ADR-0025) — PER-USER, so a
#     session can be attributed to the OS user who ran it. This CANNOT live in
#     managed-settings.json: that file's `env` block overrides the shell, and
#     it is one shared string, so every user would report the same value.
#     It matters because the identity Claude reports natively is the ANTHROPIC
#     ACCOUNT (user_email), which is the same for everyone on this box — a
#     session run as emo arrives labelled viktorbarzin@meta.com.
cat > /etc/profile.d/26-claude-otel-attrs.sh <<'PROFILE_EOF'
# Stamp Claude Code's OpenTelemetry export with the OS user running it.
# Sourced by bash login (/etc/profile) and by zsh via /etc/zsh/zshenv (Debian's
# zsh zprofile does NOT source /etc/profile). Claude Code reads this only when
# managed-settings.json does not set it — see infra ADR-0025.
# tmux.session is the HUMAN name of the session this shell runs in (the lobby
# names them Hunter, Yale, HA_status, ...). Claude Code knows the name -- 
# start-claude.sh passes --name -- but does NOT export it as a telemetry
# attribute, so it is added here or it is not available at all.
#
# Read once, at shell start: OTEL_RESOURCE_ATTRIBUTES is consumed by Claude at
# launch, so a later `tmux rename-session` will not reach an already-running
# session. Absent outside tmux (headless, cron, plain t3), where there is no
# session to name.
_tl_sess=""
if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
  _tl_sess="$(tmux display-message -p '#S' 2>/dev/null | tr -d ',=' )"
fi
export OTEL_RESOURCE_ATTRIBUTES="host.name=devvm,deployment.environment=homelab,os.user=$(id -un)${_tl_sess:+,tmux.session=$_tl_sess}"
# Keep the attributes for the rest of this tmux session: Terminal Lobby
# restarts and resumes Claude with respawn-pane, which runs claude with no
# shell, so without this the new process reports no os.user.
if [ -n "$_tl_sess" ]; then
  tmux set-environment OTEL_RESOURCE_ATTRIBUTES "$OTEL_RESOURCE_ATTRIBUTES" 2>/dev/null
fi
unset _tl_sess
PROFILE_EOF
chmod 0644 /etc/profile.d/26-claude-otel-attrs.sh
if ! grep -q '26-claude-otel-attrs.sh' /etc/zsh/zshenv 2>/dev/null; then
  cat >> /etc/zsh/zshenv <<'ZSHENV_EOF'

# Claude telemetry resource attributes for zsh (login, ttyd/tmux panes, scripts):
# Debian's /etc/zsh/zprofile does NOT source /etc/profile, so profile.d is missed.
[ -r /etc/profile.d/26-claude-otel-attrs.sh ] && . /etc/profile.d/26-claude-otel-attrs.sh
ZSHENV_EOF
fi
log "claude OTel resource attributes (/etc/profile.d/26 + /etc/zsh/zshenv hook)"

# 2b) t3 (the per-user coding surface) — GATED RELEASE TRACKER (2026-09-06; was
#     nightly from 2026-06-16, pinned before that).
#     t3 is pre-1.0 and ships breaking auth-schema + bootstrap-API changes (2026-06-09
#     outage: a blind nightly auto-update broke pairing for ALL users). The daily
#     t3-autoupdate FOLLOWS a dist-tag and GATES each bump (populated-DB health-check
#     + canary + auto-rollback + self-freeze) so a bad build self-heals. The tag is
#     now `latest` rather than `nightly`: Viktor wants every agent binary here at the
#     latest version, and for t3 that means the latest RELEASE — the nightly stream is
#     prereleases, and it is the one that keeps costing us (2026-06-09, and again on
#     2026-09-06 when 0.0.39-nightly failed the pairing health-check and rolled back).
#     A fresh box has no user state to migrate or sessions to break, so install the
#     current release directly; the gated tracker owns it thereafter. Keep T3_TRACK in
#     sync with t3-autoupdate.sh. To freeze/revert: `touch /etc/t3-autoupdate.freeze`.
#     SCHEDULE: t3-autoupdate has no timer of its own since 2026-09-06. One
#     agent-update.timer (playbooks/devvm.yml) runs the Claude Code, codex and t3
#     updaters in sequence at 03:30 — Viktor: "we don't need separate jobs for
#     updates". t3-autoupdate.service stays installed and startable by hand,
#     which is what the runbook's manual steps use.
T3_TRACK="${T3_TRACK:-latest}"
want_t3="$(npm view "t3@$T3_TRACK" version 2>/dev/null | tail -1)"
if [[ -n "$want_t3" && "$(t3 --version 2>/dev/null | awk '{print $NF}' | sed 's/^v//')" != "$want_t3" ]]; then
  log "npm: installing t3@$T3_TRACK ($want_t3)"; npm install -g "t3@$want_t3" >/dev/null
fi

# 2c) Bitwarden CLI — backs `homelab vault` (per-user no-HITL Vaultwarden access).
#     Install SYSTEM-WIDE (npm prefix /usr → /usr/bin/bw) so EVERY user's PATH
#     resolves it. The guard tests the SYSTEM path, NOT `command -v bw`: the
#     latter is satisfied by an admin's own ~/.local/bin/bw and would skip the
#     system install, leaving non-admins (emo, anca, …) with no backend. Pinned
#     to the same version as devvm_bw_cli_version in playbooks/devvm.yml, and
#     upgraded when the installed one differs: Vaultwarden >= 1.37.4 rejects
#     creates from bw 2024.x (missing `encryptedFor`, infra#145). Best-effort
#     (a failure only disables `homelab vault`).
BW_CLI_VER="${BW_CLI_VER:-2026.10.0}"
if [[ "$(/usr/bin/bw --version 2>/dev/null | tail -1)" != "$BW_CLI_VER" ]]; then
  log "npm: installing @bitwarden/cli@$BW_CLI_VER system-wide (homelab vault backend)"
  npm install -g --prefix /usr "@bitwarden/cli@$BW_CLI_VER" >/dev/null 2>&1 || log "WARN: @bitwarden/cli install failed; homelab vault unavailable"
fi

# 3) kubelogin (kubectl oidc-login) system-wide — NOT the apt 'kubelogin' (= Azure tool).
#    PINNED (not 'latest/download') so two fresh boxes built weeks apart are byte-identical.
KUBELOGIN_VER="${KUBELOGIN_VER:-v1.36.2}"
if [[ ! -x /usr/local/bin/kubelogin ]]; then
  log "kubelogin: installing int128/kubelogin $KUBELOGIN_VER"
  tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/kl.zip" "https://github.com/int128/kubelogin/releases/download/${KUBELOGIN_VER}/kubelogin_linux_amd64.zip"
  ( cd "$tmp" && { unzip -o kl.zip kubelogin >/dev/null 2>&1 || python3 -m zipfile -e kl.zip .; } )
  install -m 0755 "$tmp/kubelogin" /usr/local/bin/kubelogin
  ln -sf /usr/local/bin/kubelogin /usr/local/bin/kubectl-oidc_login
  rm -rf "$tmp"
fi

# 5) /etc/skel for NEW accounts: launcher + tmux UX only.
#    Until 2026-09-22 this also linked ~/.claude/{skills,rules,agents,commands} to
#    the admin's own directories. useradd -m copies a skel symlink as a symlink, so
#    every new user loaded the admin's personal rules, and the provisioner's
#    `install -d -o <user>` followed the link and would have handed the admin's
#    directory to the new user. Each user's instructions now come from the
#    provisioner, which installs AGENTS.md from the user's own private Forgejo
#    repo (roster.yaml agents_repo); skills from the lobby's Skills settings.
install -d -m 0755 /etc/skel
install -m 0755 "$HERE/skel/start-claude.sh" /etc/skel/start-claude.sh
install -m 0644 "$HERE/skel/tmux.conf" /etc/skel/.tmux.conf
for d in skills rules agents commands; do
  [[ -L "/etc/skel/.claude/$d" ]] && rm -f "/etc/skel/.claude/$d"
done
rmdir /etc/skel/.claude 2>/dev/null || true
log "skel: launcher + tmux"

# 6) BOOTSTRAP-deploy the roster-driven provisioner to /usr/local/bin (run hourly
#    by t3-provision-users.timer). This seeds the binary on a fresh box; ongoing
#    edits self-deploy from the repo on the next reconcile (the script's step 0),
#    so a committed change no longer needs a manual setup-devvm.sh re-run to land
#    (the gap that left the homelab-memory rollout undeployed for a day).
install -m 0755 "$HERE/../t3-provision-users.sh" /usr/local/bin/t3-provision-users
log "t3-provision-users -> /usr/local/bin/ (roster-driven)"

# 7) harden the admin's unlocked tree: it holds git-crypt-DECRYPTED secrets, so it
#    must NOT be world-readable — only the admin + code-shared. Without this, ANY
#    devvm user (even outside code-shared) could read decrypted secrets by path.
ADMIN_CODE="${ADMIN_CODE:-/home/wizard/code}"
if [[ -d "$ADMIN_CODE" ]]; then
  chmod o-rx "$ADMIN_CODE"
  log "hardened $ADMIN_CODE (o-rx — not world-readable)"
fi

# 8) /etc/t3-serve (per-user .env + dispatch config dir; also holds the staged tokens
#    below) + shared service auth pulled from Vault. install -m alone does NOT create the
#    parent dir, so a fresh box needs this mkdir before the token writes below.
install -d -m 0755 /etc/t3-serve
if command -v vault >/dev/null; then
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  # setup-devvm runs as root (no ~/.vault-token); borrow the admin's token to read Vault.
  if [[ -z "${VAULT_TOKEN:-}" && -r /home/wizard/.vault-token ]]; then
    VAULT_TOKEN="$(cat /home/wizard/.vault-token)"; export VAULT_TOKEN
  fi
  # 8a) Claude auth is deliberately NOT shared. Each roster user signs in with their own
  #     Enterprise identity; claude-auth-sync backs up only their OAuth object to an
  #     isolated Vault path. The provisioner mints its scoped Vault token when this admin
  #     VAULT_TOKEN is present.
  # 8b) Shared Codex auth -> /opt/codex-shared/auth.json (the codex wrapper symlinks each
  #     user's ~/.codex/auth.json here). Previously a manual host change that did NOT survive
  #     a rebuild even though the Vault key existed — now reproducible from Vault.
  if codex_auth="$(vault kv get -field=codex_shared_auth_json secret/workstation 2>/dev/null)"; then
    getent group codex-shared >/dev/null || groupadd codex-shared
    install -d -m 2770 -g codex-shared /opt/codex-shared
    install -m 0660 -g codex-shared /dev/stdin /opt/codex-shared/auth.json <<<"$codex_auth"
    log "staged /opt/codex-shared/auth.json (shared Codex auth)"
  else
    log "WARN: secret/workstation codex_shared_auth_json absent -> shared Codex auth not staged"
  fi
  # 8c) Each person's hub config (one hub per person, 2026-11-08) -> root files
  #     /etc/t3-serve/chrome-hub-<user>.json, which the provisioner copies to
  #     ~/.config/chrome-hub/hub.json whenever they differ. Replaces the single
  #     shared chrome-service-token every user used to receive.
  bash "$HERE/stage-chrome-hubs.sh" || log "WARN: chrome hub staging failed -> browser logins will not sync"
fi

# 9) service layer. Since 2026-11-11 playbooks/devvm.yml (section 7a5) declares
#    all of this too, from the same repo files; this copy stays for a hand run.
# 9) service layer: install + enable the machine-wide systemd units (sources in
#    infra/scripts/) so a rebuild reproduces them — previously hand-scp'd, they would
#    NOT survive a fresh box. Per-user t3-serve@ INSTANCES are enabled by the
#    provisioner; the ttyd terminal-lobby chain ships from its own repo
#    (forgejo viktor/terminal-lobby, scripts/deploy.sh) — not duplicated here.
SCRIPTS="$HERE/.."
# 9a) scripts the units exec (t3-provision-users already deployed in section 6)
install -m 0755 "$SCRIPTS/t3-autoupdate.sh"   /usr/local/bin/t3-autoupdate
install -m 0644 "$SCRIPTS/t3-safe-restart.sh" /usr/local/lib/t3-safe-restart.sh   # sourced lib (t3-autoupdate + t3-migrate-idle + t3-watchdog)
install -m 0755 "$SCRIPTS/t3-migrate-idle.sh" /usr/local/bin/t3-migrate-idle
install -m 0755 "$SCRIPTS/t3-watchdog.sh"     /usr/local/bin/t3-watchdog
install -m 0755 "$SCRIPTS/t3-backup-state.sh" /usr/local/bin/t3-backup-state
install -m 0755 "$SCRIPTS/t3-mint"            /usr/local/bin/t3-mint
install -m 0755 "$HERE/claude-auth-sync.sh"   /usr/local/bin/claude-auth-sync
install -m 0755 "$SCRIPTS/tmux-persist.sh"    /usr/local/bin/tmux-persist   # web-terminal session save/restore (units below)
# 9b) t3-dispatch: unprivileged system account + compiled Go binary (build-if-absent)
id -u t3-dispatch >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin t3-dispatch
if [[ ! -x /usr/local/bin/t3-dispatch ]]; then
  if command -v go >/dev/null; then
    log "building t3-dispatch (Go)"; ( cd "$SCRIPTS/t3-dispatch" && go build -o /usr/local/bin/t3-dispatch . )
  else
    log "WARN: go absent -> cannot build t3-dispatch; install golang-go or deploy the binary"
  fi
fi
# 9b2) homelab: unified infra-ops CLI (agent-facing verbs + the in-cluster
#      infra-cli webhook image). Rebuilt from cli/ each run so it tracks the
#      repo; version stamped from cli/VERSION. See cli/README.md + docs/adr/0004-0006.
if command -v go >/dev/null; then
  _hl_src="$SCRIPTS/../cli"
  _hl_ver="$(cat "$_hl_src/VERSION" 2>/dev/null || echo dev)"
  log "building homelab CLI ($_hl_ver)"
  ( cd "$_hl_src" && go build -ldflags "-X main.version=$_hl_ver" -o /usr/local/bin/homelab . ) \
    || log "WARN: homelab CLI build failed"
else
  log "WARN: go absent -> cannot build homelab CLI"
fi
# 9c) sudoers: t3-dispatch may run ONLY t3-mint as root. A malformed file in
#     /etc/sudoers.d breaks ALL sudo, so validate with visudo when available.
if ! command -v visudo >/dev/null || visudo -cf "$SCRIPTS/sudoers-t3-autopair" >/dev/null; then
  install -m 0440 "$SCRIPTS/sudoers-t3-autopair" /etc/sudoers.d/t3-autopair
else
  log "WARN: sudoers-t3-autopair failed visudo validation -> NOT installed"
fi
# 9d) unit files + enablement. Timers self-heal; t3-dispatch is long-running.
#     t3-serve@ is a TEMPLATE (enabled per-user by the provisioner, not here).
#     Since 2026-12-27 playbooks/devvm.yml is the source for these units, and
#     the provisioner installs each user's T3 as the user service t3code.service
#     instead (docs/architecture/t3-user-service.md); this list is history.
for u in t3-serve@.service \
         claude-auth-sync@.service claude-auth-sync@.timer \
         t3-autoupdate.service \
         t3-migrate-idle.service t3-migrate-idle.timer \
         t3-watchdog.service t3-watchdog.timer \
         t3-backup-state.service t3-backup-state.timer \
         t3-provision-users.service t3-provision-users.timer \
         tmux-persist-save.service tmux-persist-save.timer tmux-persist-restore.service \
         t3-dispatch.service; do
  install -m 0644 "$SCRIPTS/$u" "/etc/systemd/system/$u"
done
log "claude auth: per-user sync script + template units installed"
# 9e) per-user playwright-mcp browser MCP: system-level TEMPLATE units (one
#     instance per OS user) + the snapshot-refresh script. Reproducible-from-git
#     replacement for the hand-made ~/.config/systemd/user/playwright-* units
#     (no systemd --user / linger needed). Enabled per-user by the provisioner;
#     PLAYWRIGHT_PORT (roster_engine) + the chrome-service token (8c) feed them.
install -m 0755 "$HERE/playwright/playwright-snapshot-refresh" /usr/local/bin/playwright-snapshot-refresh
for u in playwright-mcp@.service playwright-snapshot-refresh@.service playwright-snapshot-refresh@.timer; do
  install -m 0644 "$HERE/playwright/$u" "/etc/systemd/system/$u"
done
log "playwright: template units + snapshot-refresh script installed (per-user enable in provisioner)"
systemctl daemon-reload
systemctl enable --now t3-dispatch.service \
  t3-backup-state.timer t3-provision-users.timer t3-migrate-idle.timer t3-watchdog.timer >/dev/null 2>&1 || \
  log "WARN: some units failed to enable (check: systemctl status t3-dispatch t3-*.timer)"
log "service units installed + enabled (t3-dispatch + timers; t3-serve@ per-user)"

# 10) RESOURCE CONTAINMENT (2026-06-22): bound per-user memory + an OOM backstop so
#     ONE user's runaway can never IO/memory-overload the shared box. History: the
#     2026-06-10 "swap-only, ssh/tmux memory-uncontained" decision let a single
#     user's runaway (a 10G `ugrep`; agent storms) swap-thrash the 60/60-throttled
#     virtual disk into an IO storm + multi-minute freeze (hard-killed 2026-06-22).
#     t3-serve@ was already capped (its [Service] block); the HOLE was the uncapped
#     user-<uid>.slice (all ssh/tmux work). Design — per user, on BOTH trees:
#     MemoryMax=24G hard (16G until 2026-08-16; raised with the host's 24→32 GiB
#     RAM bump, Viktor — wizard was working right up against the old ceiling at
#     ~14.8G) + MemorySwapMax=0 (work never touches disk swap → no
#     thrash; a runaway is cgroup-OOM-killed locally at the ceiling), plus
#     fair-share CPU/IO weights.
#     NO MemoryHigh soft band (removed 2026-07-02; was 12G "throttle to a crawl"):
#     with swap=0, a hog that PLATEAUS between high and max is unreclaimable but
#     never OOMs — the kernel parks every task of the cgroup in
#     mem_cgroup_handle_over_high and the whole tree stalls indefinitely. A 12.3G
#     agent ugrep livelocked t3-serve@wizard (t3 down ~50min) exactly this way.
#     Cap-and-kill, never throttle-and-pray — see the post-mortem addendum.
#     BACKSTOP = earlyoom, NOT systemd-oomd. We first shipped systemd-oomd but it is
#     INERT with swap=0: its pressure-kill only acts on cgroups doing active reclaim
#     (pgscan rising), and a no-swap anon workload never reclaims — verified live, a
#     cgroup at 99% memory.pressure / pgscan=0 was never killed. earlyoom instead
#     watches FREE RAM (MemAvailable%) and SIGTERMs the biggest process at 5% / -k 3%,
#     swap-independent and reliable. It --avoids sshd/systemd/dockerd (your way in
#     stays alive) and --prefers the agent/browser hogs. earlyoom pkg = packages.txt
#     (§1). Per-cgroup MemoryMax is the PRIMARY guard; earlyoom is the aggregate net.
#     Post-mortem: docs/post-mortems/2026-06-22-devvm-mem-io-overload-containment.md
#
#     PER-PANE CAP (10a-bis, 2026-08-16) — the per-user 24G cap is a real ceiling
#     but it rarely BINDS FIRST: two users' caps total 48G on a 31.3 GiB box, so
#     the box-wide earlyoom threshold is reached long before either slice does.
#     In practice earlyoom was the only guard that ever fired, and its ranking
#     picked conversations: 100 kills in the 30 days to 2026-08-16 were 89
#     `claude`, 5 python3, 5 chrome, 1 an 18.6 GiB process — mean 600 MiB
#     reclaimed per kill, so it had to kill six times to claw back what one
#     correct victim would have. Capping each tmux PANE closes that gap: the
#     kernel then picks the victim from inside the pane, by raw RSS, so a
#     spawned build dies and the ~0.5 GiB claude that spawned it does not.
#     Design: docs/plans/2026-08-16-devvm-pane-memory-cap.md

# 10a) per-user caps + fair-share weights on EVERY user-<uid>.slice (ssh/tmux)
install -d -m 0755 /etc/systemd/system/user-.slice.d
cat > /etc/systemd/system/user-.slice.d/50-devvm-resource.conf <<'SLICE_EOF'
# Per-user containment for the shared devvm (setup-devvm.sh §10, 2026-06-22;
# MemoryHigh dropped 2026-07-02). Applies to EACH user-<uid>.slice = all of one
# user's ssh/tmux work. Mirrors the t3-serve@.service caps so a user is bounded
# in whichever surface they work in. MemoryHigh stays infinity: with swap=0 a
# hog plateauing in a high..max band livelocks the entire slice (every ssh/tmux
# session of that user) instead of dying — straight-to-OOM at MemoryMax is the
# containment (see post-mortem addendum 2026-07-02).
[Slice]
MemoryAccounting=yes
MemoryHigh=infinity
MemoryMax=24G
MemorySwapMax=0
CPUAccounting=yes
CPUWeight=100
IOAccounting=yes
IOWeight=100
SLICE_EOF

# 10a-bis) per-PANE cap (2026-08-16). tmux 3.4 links libsystemd and puts every
#      pane in its own transient `tmux-spawn-<uuid>.scope`, so one drop-in on the
#      `scope` UNIT TYPE caps each pane independently, for every user, with no
#      per-session wiring. A top-level `<type>.d/` drop-in applies to all units of
#      that type (systemd.unit(5)) and DOES reach transient units — verified on
#      this box: the value lands on a fresh pane AND on already-running panes at
#      the next `daemon-reload`, and reverts when the file is removed.
install -d -m 0755 /etc/systemd/user/scope.d
cat > /etc/systemd/user/scope.d/50-devvm-pane-cap.conf <<'PANE_EOF'
# Per-pane memory cap for the shared devvm (setup-devvm.sh §10a-bis, 2026-08-16).
#
# WHY PER PANE. A pane's cgroup holds the shell, its claude, and everything that
# claude spawns. At the cap the kernel OOM-kills the single highest-RSS task IN
# THAT PANE (`memory.oom.group=0`, so one task — not the pane), which is the
# spawned build/browser/test run, not the ~0.5 GiB claude above it. That is the
# ordering we want, and it needs no process-name matching: comm is unreliable
# here (the claude binary reports its version string `2.1.233`, t3-serve reports
# `MainThread`), so any regex-based scheme mis-ranks exactly the processes that
# matter. The kernel ranks by RSS and cannot be fooled that way.
#
# WHY 6G. Working panes measured 0.6-1.3 GB on 2026-08-16, so this is ~5x the
# busiest observed and leaves ~4.7 GB above a typical claude for legitimate
# builds, test suites and chrome. It bounds ONE pane, not the aggregate — nine
# capped panes are still 54G of headroom on a 31.3 GiB box, which is why the
# earlyoom net in 10b stays.
#
# MemoryMax ONLY, never MemoryHigh — with MemorySwapMax=0 inherited from the
# user slice, a soft band livelocks instead of killing (see the 2026-07-02
# post-mortem addendum). Cap-and-kill.
#
# Applies to every user scope, which includes the small `run-r*.scope` ttyd
# attach wrappers; those hold a tmux client of a few MB, so the cap is inert
# for them.
[Scope]
MemoryAccounting=yes
MemoryMax=6G

# OOMPolicy=continue is LOAD-BEARING — without it this whole drop-in is
# self-defeating. systemd defaults a scope to OOMPolicy=stop, so once the kernel
# has correctly killed ONE task, systemd stops the entire unit and takes the
# surviving claude down with it. `memory.oom.group=0` governs only the KERNEL's
# choice to group-kill; it says nothing about systemd's reaction afterwards.
# Proven end-to-end 2026-08-16: the kernel killed python3 (5.44 GiB) and left
# claude (457 MB) running exactly as intended, then systemd logged
# "Failed with result 'oom-kill'" and tore the pane down anyway. With
# OOMPolicy=continue the same test leaves the pane at "A process of this unit
# has been killed by the OOM killer" and the session keeps running.
# Same lesson t3-serve@.service learned on 2026-06-10.
OOMPolicy=continue
PANE_EOF

# 10b) earlyoom backstop config — RAM-threshold, swap-INDEPENDENT (see header note
#      on why systemd-oomd is inert with swap=0). The Debian unit reads /etc/default.
cat > /etc/default/earlyoom <<'EARLYOOM_EOF'
# devvm aggregate OOM backstop (setup-devvm.sh §10, 2026-06-22). Watches FREE RAM
# (MemAvailable%) and kills the biggest task before the box exhausts. Unlike
# systemd-oomd it needs NO swap/reclaim, so it works with our swap=0 work cgroups.
#   -m 5,3     SIGTERM the victim at MemAvailable<5%, SIGKILL at <3%
#   -s 100,100 ignore swap in the decision (RAM-only; work cgroups are swap=0)
#   --avoid    never the box's nervous system / your way back in
#   --prefer   target the agent/browser/build hogs that actually exhaust RAM
#   -r 3600    hourly memory report (the 60s default is log spam)
#
# `claude` was REMOVED from --prefer on 2026-08-16. --prefer adds 300 to a
# victim's oom_score, and on this box that outweighs an enormous amount of RSS:
# every tmux-hosted process inherits oom_score_adj=200 (systemd's
# DefaultOOMScoreAdjust on the user manager), which puts the baseline near 800
# and leaves RSS moving the score by only ~0.014/MB. Measured live: a 320 MB
# claude scored 804 and a 605 MB one 808. So on 2026-08-16 six ~500 MB
# conversations were killed at badness 1104-1168 while an 18,685 MiB process sat
# at 1068 and survived the round — the +300 bounty beat 18 GB of memory.
# Without it claude competes on raw score, and the biggest one goes first.
# It is deliberately NOT moved to --avoid: a leaked claude has to stay killable,
# or the box has no way out. The per-pane cap in 10a-bis is what should normally
# fire; this stays the aggregate net for consumers with no pane scope
# (t3-serve-hosted claudes in system-t3-serve.slice, docker, stray scripts).
#
# `[0-9]+\.[0-9]+\.[0-9]+` was ADDED the same day, and it is the pattern that
# matches the actual balloon. Claude Code spawns its search tools through its own
# binary, so the child keeps `exe=~/.local/share/claude/versions/<ver>` and the
# kernel records comm as the VERSION STRING while argv is the real tool. `ugrep`
# has been in this list since 2026-06-22 and never once matched, because the
# process the kernel sees is called `2.1.232`. Resolved from t3-cgroup-snap:
# across all rotations, every version-comm sample is a spawned search tool
# (114x ugrep, 25x bfs, 3x rg) and none is a session — one grew 10.1 -> 11.5 GiB
# in 33 s on 2026-08-14. This also identifies the unattributed `Comm='2.1.205'`
# balloon left open in addendum 3 of the 2026-06-22 post-mortem.
# A session started via the `claude` symlink reports comm `claude`, so the two
# stay distinguishable — recheck that if Claude Code changes how it spawns.
#
# The dot is written `[.]`, not `\.`: systemd's EnvironmentFile parser strips
# backslashes out of a double-quoted value, so `\.` reaches earlyoom as a bare
# `.` — an any-character wildcard that would also prefer a comm like
# `123a456b789`. Verified by reading the daemon's own /proc/<pid>/cmdline rather
# than this file. A bracket expression needs no escaping and survives intact.
EARLYOOM_ARGS="-m 5,3 -s 100,100 -r 3600 --avoid ^(systemd|systemd-.*|sshd|dockerd|containerd|init|t3-dispatch|tmux.*)$ --prefer ^(python3|node|chrome|chromium|ugrep|rg|go|[0-9]+[.][0-9]+[.][0-9]+)$"
EARLYOOM_EOF

# 10c) capped docker.slice (top-level sibling of system/user slices); daemon.json
#      cgroup-parent (10d) makes EVERY container land here under one bounded budget.
cat > /etc/systemd/system/docker.slice <<'DOCKER_SLICE_EOF'
# All docker containers live here (cgroup-parent in /etc/docker/daemon.json) so
# they share one bounded budget and a runaway container is capped at MemoryMax
# (cgroup-OOM'd locally) instead of escaping into the uncapped system.slice.
# setup-devvm.sh §10, 2026-06-22; MemoryHigh dropped 2026-07-02 — a container
# plateauing in the high..max band would throttle-livelock EVERY container in
# the slice (see post-mortem addendum); MemoryMax OOM is the containment.
[Unit]
Description=Docker containers slice (capped)
[Slice]
MemoryAccounting=yes
MemoryHigh=infinity
MemoryMax=8G
MemorySwapMax=0
CPUAccounting=yes
CPUWeight=100
IOAccounting=yes
IOWeight=100
DOCKER_SLICE_EOF

# 10d) point dockerd at docker.slice (idempotent JSON merge; flag a needed restart).
#      python preserves the rest of daemon.json (buildkit, nvidia runtime, etc.).
docker_restart=0
# if-condition form so the deliberate non-zero exit (10=changed) does NOT trip the
# script's `set -e`; $? in the else branch is the python exit code.
if python3 - <<'PY'
import json, os, sys
p = "/etc/docker/daemon.json"
try:
    d = json.load(open(p)) if os.path.exists(p) else {}
except Exception:
    sys.exit(2)                       # malformed -> don't touch
if d.get("cgroup-parent") == "docker.slice":
    sys.exit(0)                       # already correct -> no restart
d["cgroup-parent"] = "docker.slice"
json.dump(d, open(p, "w"), indent=4)
sys.exit(10)                          # changed -> restart needed
PY
then rc=0; else rc=$?; fi
case $rc in
  0) : ;;
  10) docker_restart=1 ;;
  *) log "WARN: could not patch /etc/docker/daemon.json — docker.slice NOT wired" ;;
esac

# 10e) t3-serve@ instances need no extra drop-in: their per-instance MemoryMax /
#      MemorySwapMax caps live in t3-serve@.service [Service]; earlyoom (10b) is the
#      box-wide net. (The earlier oomd slice-policing drop-in was removed — inert.)

# 10f) give system.slice a priority edge so sshd/services stay snappy under
#      contention (weights are work-conserving — users still get idle CPU/IO).
install -d -m 0755 /etc/systemd/system/system.slice.d
cat > /etc/systemd/system/system.slice.d/50-devvm-priority.conf <<'SYS_EOF'
# Keep the box's nervous system responsive under contention (setup-devvm.sh §10).
[Slice]
CPUAccounting=yes
CPUWeight=200
IOAccounting=yes
IOWeight=200
SYS_EOF

# 10g) activate: reload, arm earlyoom, restart dockerd ONLY if daemon.json changed.
systemctl daemon-reload
# The pane cap (10a-bis) lives under /etc/systemd/user, so the SYSTEM reload above
# does not reach it. A user manager started after this point reads it at startup;
# already-running ones need their own reload, which applies the cap to panes that
# are ALREADY open (verified 2026-08-16) — no session restart, nothing killed, as
# long as no live pane already sits above the cap.
while read -r _uid _user _rest; do
  [[ -n "${_user:-}" ]] || continue
  systemctl --user --machine="${_user}@.host" daemon-reload 2>/dev/null \
    || log "WARN: could not reload ${_user}'s user manager — pane cap applies to their NEW panes only"
done < <(loginctl list-users --no-legend 2>/dev/null)
# earlyoom reads /etc/default/earlyoom (10b); enable + restart so new args take effect
# even on a re-run where it was already running.
systemctl enable --now earlyoom.service >/dev/null 2>&1 \
  || log "WARN: earlyoom failed to enable — is the package installed? (packages.txt §1)"
systemctl restart earlyoom.service 2>/dev/null || true
# systemd-oomd is inert with swap=0 (see header) — ensure it isn't also running from
# an earlier iteration of this section. No-op if the package was never installed.
systemctl disable --now systemd-oomd.service >/dev/null 2>&1 || true
if [[ $docker_restart -eq 1 ]] && systemctl is-active --quiet docker; then
  log "restarting dockerd to apply cgroup-parent=docker.slice (running containers bounce briefly)"
  systemctl restart docker || log "WARN: docker restart failed"
fi
log "§10 resource containment: per-user 24G swap=0, per-pane 6G, earlyoom RAM backstop, docker.slice"

# Run one foreground reconcile while the admin Vault token borrowed in section 8
# is still available. This is what mints new roster users' isolated periodic
# Vault tokens; the hourly no-admin-token reconcile only maintains existing ones.
if [[ -n "${VAULT_TOKEN:-}" ]]; then
  /usr/local/bin/t3-provision-users || log "WARN: foreground provisioner failed; scoped Claude-auth tokens may need a retry"
fi

log "OK (idempotent)"
