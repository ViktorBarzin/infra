#!/usr/bin/env bash
# Reconcile per-user t3 Workstation instances from roster.yaml (the single source
# of truth). roster_engine.py derives the desired state (accounts, per-tier groups,
# sticky ports, /etc/ttyd-user-map, dispatch.json); this script APPLIES it.
#
# ADDITIVE-ONLY for existing users: never removes a group outside
# roster_engine.PRIVILEGED_GROUPS (docker, sudo, code-shared, codex-shared
# follow the roster since 2026-11-15), never replaces a home,
# never re-locks/re-chmods an existing account — so a routine (daily) reconcile is
# always safe for live users. Destructive offboarding (userdel) is a SEPARATE, gated
# path, never here. Runs daily at 04:30 as root via t3-provision-users.timer; root has no
# Vault token, so tier validation is best-effort (skipped when k8s_users is unreachable).
#
# DRY_RUN=1 prints actions without mutating. WORKSTATION_DIR overrides the roster/engine location.
set -euo pipefail
# The admin Vault token, if any, is taken out of the environment at the top
# (take_admin_vault_token, below the helpers).

WORKSTATION_DIR="${WORKSTATION_DIR:-/home/wizard/code/infra/scripts/workstation}"
ENGINE="$WORKSTATION_DIR/roster_engine.py"
ROSTER="$WORKSTATION_DIR/roster.yaml"
ENVDIR=/etc/t3-serve
# The shared ChatGPT login for codex (stage_shared_auth; the wrapper, group and
# directory are in playbooks/devvm.yml).
CODEX_SHARED_DIR="${CODEX_SHARED_DIR:-/opt/codex-shared}"
MAP=/etc/ttyd-user-map
# The browser-bridge server, for the per-user CLI token in 5d-quater. The
# public host rather than the in-cluster Service: the devvm is outside the
# cluster and the provisioning route carries a bearer, so it stays off the
# forward-auth router and survives the edge.
BB_BASE_URL="${BB_BASE_URL:-https://browser-bridge.viktorbarzin.me}"
# Who administers this box, one OS user per line, derived from roster.yaml's
# tier: admin. Read by terminal-lobby's act-as switch, which lets an admin work
# as another mapped user. Authentik groups cannot answer this — every devvm user
# is in "Home Server Admins", which is what gets them to the lobby host at all.
ADMINS=/etc/ttyd-admins
# The grant letting the service user become each other mapped user. Derived here
# since 2026-08-29; it was hand-maintained before, which meant it had no
# offboarding — a removed roster row left the grant behind. It is also the file
# that must never be installed unvalidated: a malformed one breaks sudo for
# everybody, so it goes through visudo on a temp path first.
TTYD_SUDOERS=/etc/sudoers.d/ttyd-users
DRY_RUN="${DRY_RUN:-0}"
# Public infra repo for the locked clone. It is public, so the clone needs no
# credentials.
INFRA_REMOTE="${INFRA_REMOTE:-https://github.com/ViktorBarzin/infra.git}"
# Canonical push target for non-admin infra clones (AGENTS.md "Non-admin
# workstation users"), and the base URLs for workspace-layout `repos` entries —
# those clone AS the user so their ~/.git-credentials PAT authenticates
# against private Forgejo repos. A plain `name` entry is viktor/<name>; an
# `owner/name` entry is that repo under FORGEJO_BASE.
FORGEJO_BASE="${FORGEJO_BASE:-https://forgejo.viktorbarzin.me}"
FORGEJO_INFRA_REMOTE="${FORGEJO_INFRA_REMOTE:-$FORGEJO_BASE/viktor/infra.git}"
REPO_REMOTE_BASE="${REPO_REMOTE_BASE:-$FORGEJO_BASE/viktor}"
# Forgejo's SSH host key, pinned (install_forgejo_known_hosts): a new box had
# none, so the first `git` over SSH asked to trust git.viktorbarzin.me (drill
# 5). The same RSA key every user here already trusts, checked against an
# ssh-keyscan on 2026-11-11. Forgejo has no other host key type.
FORGEJO_SSH_HOST_KEY="git.viktorbarzin.me ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCvYoLmdqeB/92oO1fpVtfGuV0XHr6DHMR/tM5Pl0vzK1rh3TXgEpS0zadC060V87eBZVFbH2FZ1Rgg/Ibsp7yTDfZYXF7H6aA+/DcMdrv6z8RQ7IfZ1Nl2jyqwVDTMJ+hihXQ0DLe0TrrNm+5f138LVuKLZMYGU/0a+OgZscPwP7KBbE5FpWOYSp1j+3ne+SdM7hWycbmMO5cFPQzBLGTD8QwM27ZbN/9iIUy3ikGh4CXW/BK7CatkxtZu7Q+duWJIafbB/IZfs8WoIhvNPu1dU5OhYEQYY7t1C8C6PShWSO2jZZmstzYT6aCwpV+E8sq2rb6yuUwvU0Jyy1DmBaAuQJXO6HrtH4bkfKqv9u1TSPPfPMsSa8gP5CUPXeNukYbp73YMbdtSxwRv3sPuLLy1qyCgpxOtheoIcUFqjejc+DFBwrGwAVszSwfVsAbGObLjkB299+VnWQAvABiIAQGNUBx8Els/hPpCxXTQsl85c268A6c6qu8Lryto8fPLsgx0011XuvAQ0KjjBjB35gY9bLW2RgOO5oS//g6KSMzW3JI7qIu42FEvMt0wQpU3wj8Kha/qa3IxHHu+FSumJ/tehjUlYS/uYOMJKi/Bk5j4Uw/KuvP4oRWb6wom5IMO3PvMqtXoYkyfGSh86YBPgMNpva4vLRhUa+dyimudWgOBHQ=="
# The live devvm's address. A drill VM has another, and must not act for the
# live box on shared devices (is_live_devvm).
LIVE_DEVVM_ADDR="${LIVE_DEVVM_ADDR:-10.0.10.10}"
# Per-user OIDC kubeconfig (kubelogin/PKCE; cluster server+CA copied from the admin kubeconfig).
OIDC_ISSUER="${OIDC_ISSUER:-https://authentik.viktorbarzin.me/application/o/kubernetes/}"
ADMIN_KUBECONFIG="${ADMIN_KUBECONFIG:-/home/wizard/.kube/config}"
# Per-user agent instructions, one file per person since 2026-09-22. Since
# 2026-11-03 each file is AGENTS.md at the root of that person's own PRIVATE
# Forgejo repo, named by their roster row's `agents_repo` (emo: ebarzin/agents),
# so one user cannot read another's. Until then they sat together under
# docs/agents/users/ in wizard's monorepo, which was dissolved. Not in this repo:
# a user's file carries personal detail and this repo is public. Step 5d-bis
# reads each file from its repo's master, never from a working tree.
# terminal-lobby's extension for pi, which the terminal-lobby package installs.
# Step 5d-quinquies links it into every roster user's ~/.pi/agent/extensions.
PI_EXTENSION="${PI_EXTENSION:-/usr/share/terminal-lobby/pi-extension.js}"
# The shared agent hooks (scripts/workstation/agent-hooks): hooks.json, the one
# list of which hook runs on which event for Claude Code, Pi and Codex, and the
# scripts it names. playbooks/devvm.yml installs them here and is the only
# writer of every machine-wide agent file (2026-12-19); this script links Pi to
# them and runs mcp_sync.py from here, and writes nothing in the directory.
AGENT_HOOKS_DIR="${AGENT_HOOKS_DIR:-/usr/local/libexec/agent-hooks}"
# Pi packages every roster user gets, as Claude Code users get the same
# built-in tools. pi-web-access is Pi's web search and fetch (Claude's
# WebSearch and WebFetch); its default search, Exa's MCP, needs no key.
# Installed once when absent by install_pi_packages; /usr/local/bin/pi-update
# keeps them current daily.
PI_BIN="${PI_BIN:-/usr/bin/pi}"
PI_SHARED_PACKAGES=(npm:pi-web-access)
# chezmoi release install_user_dotfiles installs when a user with `dotfiles`
# has none; the one the live devvm runs.
CHEZMOI_VERSION="${CHEZMOI_VERSION:-v2.69.3}"

log() { echo "[t3-provision] $*"; }
# A rebuild runs this script with an admin VAULT_TOKEN
# (docs/runbooks/devvm-credentials.md). runuser hands the caller's environment
# to the user's command, and a user can read the environment of any process
# running as them, so the token must not stay in this script's environment:
# every `runuser -u <user>` below would carry it into code that user controls
# (their ~/.profile, git config, claude). take_admin_vault_token moves it into
# a variable that is never exported, before anything runs as a user, and
# vault_admin hands it to the vault CLI alone, which runs as root.
take_admin_vault_token() {
  ADMIN_VAULT_TOKEN="${VAULT_TOKEN:-}"
  unset VAULT_TOKEN
}
vault_admin() {
  VAULT_TOKEN="$ADMIN_VAULT_TOKEN" vault "$@"
}
run() { if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] $*"; else "$@"; fi; }
take_admin_vault_token

# ---- writing inside a user's home -------------------------------------------
# Root never creates, writes, chowns or chmods a path inside a user's home. The
# user controls every name in it, so a directory or file they swapped for a
# symlink would make root act on whatever the link points at: root running
# `install -d -o <user> ~/.kube` would hand a linked /etc/sudoers.d to the user.
# The /etc/skel links found on 2026-09-22 were one case of this pattern. These
# helpers run the operation AS the user, so a planted link reaches only what that
# user could reach anyway, and it fails as a permission error, not an escalation.
mkdir_as() {  # mkdir_as USER MODE DIR...
  local user="$1" mode="$2"; shift 2
  runuser -u "$user" -- install -d -m "$mode" "$@"
}
write_as() {  # write_as USER MODE DEST < content: atomic, never world-readable
  local user="$1" mode="$2" dst="$3"
  runuser -u "$user" -- sh -c 'umask 077; t="$1.tmp.$$"
    if cat > "$t" && chmod "$2" "$t" && mv -f "$t" "$1"; then exit 0; fi
    rm -f "$t"; exit 1' _ "$dst" "$mode"
}

# Per-non-admin writable, git-crypt-LOCKED infra clone at ~/<subpath>. Keyless +
# filter=cat ⇒ code/docs are plaintext, git-crypt'd secret files stay ciphertext.
# Writable + ungated (push != apply; applies are admin-only). NEVER touches an
# existing target (so emo's symlink survives until the gated cutover). subpath
# is "code" (single layout) or "code/infra" (workspace layout).
install_locked_clone() {
  local user="$1" sub="$2" home dst
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0
  dst="$home/$sub"
  [[ -e "$dst" || -L "$dst" ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] locked infra clone -> $user:$dst"; return 0; fi
  log "clone locked infra -> $user:~/$sub"
  runuser -u "$user" -- git clone --quiet --no-checkout "$INFRA_REMOTE" "$dst"
  runuser -u "$user" -- git -C "$dst" config filter.git-crypt.smudge cat
  runuser -u "$user" -- git -C "$dst" config filter.git-crypt.clean cat
  runuser -u "$user" -- git -C "$dst" config filter.git-crypt.required false
  runuser -u "$user" -- git -C "$dst" checkout --quiet master
}

# Keep an EXISTING non-admin clone fresh (the admin's tree is never touched): fetch
# all remotes, then fast-forward master only when that is provably safe — on master,
# clean tree, upstream configured. Never rebases/merges; a non-ff master (local
# commits) is the user's to reconcile and is only WARNed about. Fetch failures
# (offline, missing credentials) are non-fatal: freshness is best-effort.
refresh_user_clone() {
  local user="$1" sub="$2" home dir
  home="$(getent passwd "$user" | cut -d: -f6)"
  dir="$home/$sub"
  [[ -n "$home" && -d "$dir/.git" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] refresh clone -> $user:$dir"; return 0; fi
  runuser -u "$user" -- env GIT_TERMINAL_PROMPT=0 git -C "$dir" fetch --all --prune --quiet 2>/dev/null \
    || { log "WARN: fetch failed for $user:$sub (offline/credentials?) — skipped"; return 0; }
  [[ "$(runuser -u "$user" -- git -C "$dir" symbolic-ref --short -q HEAD)" == master ]] \
    || { log "refresh skipped for $user:$sub (not on master)"; return 0; }
  # Untracked files never block a fast-forward that doesn't touch them, and
  # .beads/metadata.json is rewritten by install_beads (5d) on every run, so
  # neither counts as a local change. Counting them froze emo's clone from
  # 2026-06-13 (75 untracked screenshots and notes) until 2026-09-22, and nothing
  # logged why. An ff that would overwrite either still refuses, below.
  if [[ -n "$(runuser -u "$user" -- git -C "$dir" status --porcelain --untracked-files=no -- . ':(exclude).beads/metadata.json')" ]]; then
    log "refresh skipped for $user:$sub (uncommitted changes to tracked files)"; return 0
  fi
  runuser -u "$user" -- git -C "$dir" rev-parse --verify -q 'master@{upstream}' >/dev/null \
    || { log "refresh skipped for $user:$sub (no upstream)"; return 0; }
  runuser -u "$user" -- git -C "$dir" merge --ff-only 'master@{upstream}' >/dev/null 2>&1 \
    || log "WARN: $user:$sub master not fast-forwardable (local commits?) — left as-is"
}

# The account's full name (GECOS) follows roster.yaml's full_name, existing
# accounts included. agent-api's inbox shows its first word as the display
# name, so an agent told "ask Viktor" finds wizard in `homelab inbox contacts`
# (terminal-lobby spec 001-agent-inbox). A row without full_name ("-") leaves
# the field alone. getent finds no account on a dry run's new user.
sync_full_name() {  # sync_full_name USER FULL_NAME
  local user="$1" want="$2" have
  [[ -z "$want" || "$want" == "-" ]] && return 0
  have="$(getent passwd "$user" | cut -d: -f5)" || true
  [[ "$have" == "$want" ]] && return 0
  log "full name: $user -> $want"
  run usermod -c "$want" "$user"
}

# Every infra clone runs the tracked hooks in .githooks: the pre-commit refuses
# a git-crypt file staged unencrypted or encrypted twice, then each hook hands
# over to the clone's own .git/hooks (wizard's gitleaks shim, beads). The path
# is absolute, so a worktree on a branch from before .githooks existed still
# runs them. It is set only once the checkout has .githooks/pre-commit, since
# an older checkout would otherwise run no hooks at all, gitleaks included. A
# hooksPath the user chose is left alone. Runs for admins and non-admins.
wire_infra_hooks() {  # wire_infra_hooks USER SUBPATH
  local user="$1" sub="$2" home dir want have
  home="$(getent passwd "$user" | cut -d: -f6)"
  dir="$home/$sub"
  [[ -n "$home" && -d "$dir/.git" && -x "$dir/.githooks/pre-commit" ]] || return 0
  want="$dir/.githooks"
  # git config exits 1 for an unset key, which `set -e` would make fatal.
  have="$(runuser -u "$user" -- git -C "$dir" config --get core.hooksPath 2>/dev/null || true)"
  [[ "$have" == "$want" ]] && return 0
  if [[ -n "$have" ]]; then
    log "WARN: $user:~/$sub core.hooksPath is $have, not $want; left as-is"; return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] core.hooksPath -> $user:$want"; return 0; fi
  runuser -u "$user" -- git -C "$dir" config core.hooksPath "$want" \
    && log "set $user:~/$sub core.hooksPath -> $want" \
    || log "WARN: could not set core.hooksPath for $user:~/$sub"
}

# Non-admin infra clones are documented to carry a `forgejo` remote (the
# canonical push target) with master tracking forgejo/master — see AGENTS.md
# "Non-admin workstation users". Clones made before that contract only have
# the GitHub origin; wire the remote + upstream idempotently. Best-effort: an
# offline fetch leaves the upstream as-is.
wire_forgejo_remote() {
  local user="$1" sub="$2" home dir
  home="$(getent passwd "$user" | cut -d: -f6)"
  dir="$home/$sub"
  [[ -n "$home" && -d "$dir/.git" ]] || return 0
  if ! runuser -u "$user" -- git -C "$dir" remote get-url forgejo >/dev/null 2>&1; then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] add forgejo remote -> $user:$sub"; return 0; fi
    log "add forgejo remote -> $user:~/$sub"
    runuser -u "$user" -- git -C "$dir" remote add forgejo "$FORGEJO_INFRA_REMOTE"
  fi
  [[ "$DRY_RUN" == 1 ]] && return 0
  [[ "$(runuser -u "$user" -- git -C "$dir" rev-parse --abbrev-ref -q 'master@{upstream}' 2>/dev/null)" == forgejo/master ]] && return 0
  runuser -u "$user" -- env GIT_TERMINAL_PROMPT=0 git -C "$dir" fetch --quiet forgejo 2>/dev/null \
    || { log "WARN: forgejo fetch failed for $user — upstream left as-is"; return 0; }
  runuser -u "$user" -- git -C "$dir" branch --set-upstream-to=forgejo/master master >/dev/null 2>&1 \
    && log "set $user:~/$sub master upstream -> forgejo/master" \
    || log "WARN: could not set $user:~/$sub master upstream to forgejo/master"
}

# A non-admin's infra changes go through a fork (enforced-identity plan,
# 2026-11-15): CI applies every push to viktor/infra master as cluster admin,
# so only Viktor and the bots write there, and everyone else reads it. This
# adds a `fork` remote for <forgejo-user>/infra, forking viktor/infra with the
# user's own PAT when the fork is missing, and makes it the push default. So
# `git push` sends a branch to the fork; the pull request then goes from
# <forgejo-user>:<branch> to viktor/infra master. master still tracks
# forgejo/master, so the daily fast-forward is unchanged. The Forgejo user
# and PAT come from the user's ~/.git-credentials.
#
# A roster row with `infra_push: true` (on Forgejo's push list too, in
# stacks/forgejo-acl) keeps the fork remote but no push default, so a plain
# push goes to viktor/infra and lands on master.
wire_fork_remote() {
  local user="$1" sub="$2" home dir cred login tok url infra_push
  infra_push="$(jq -r --arg u "$user" '.accounts[$u].infra_push // false' "$desired_file")"
  home="$(getent passwd "$user" | cut -d: -f6)"
  dir="$home/$sub"
  [[ -n "$home" && -d "$dir/.git" && -s "$home/.git-credentials" ]] || return 0
  cred="$(grep -m1 -E "^https://[^:]+:[^@]+@${FORGEJO_BASE#https://}/?$" "$home/.git-credentials" 2>/dev/null)" || return 0
  login="$(sed -E 's#^https://([^:]+):.*#\1#' <<<"$cred")"
  tok="$(sed -E 's#^https://[^:]+:([^@]+)@.*#\1#' <<<"$cred")"
  [[ -n "$login" && -n "$tok" ]] || return 0
  url="$FORGEJO_BASE/$login/infra.git"
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] fork remote $url -> $user:$sub"; return 0; fi
  if ! curl -fsS -o /dev/null -H "Authorization: token $tok" "$FORGEJO_BASE/api/v1/repos/$login/infra" 2>/dev/null; then
    curl -fsS -o /dev/null -X POST -H "Authorization: token $tok" -H 'Content-Type: application/json' \
      -d '{}' "$FORGEJO_BASE/api/v1/repos/viktor/infra/forks" 2>/dev/null \
      && log "forked viktor/infra -> $login/infra" \
      || { log "WARN: could not fork viktor/infra for $login"; return 0; }
  fi
  if [[ "$(runuser -u "$user" -- git -C "$dir" remote get-url fork 2>/dev/null)" != "$url" ]]; then
    runuser -u "$user" -- git -C "$dir" remote remove fork >/dev/null 2>&1 || true
    runuser -u "$user" -- git -C "$dir" remote add fork "$url" && log "add fork remote $url -> $user:~/$sub"
  fi
  if [[ "$infra_push" == true ]]; then
    runuser -u "$user" -- git -C "$dir" config --unset remote.pushDefault 2>/dev/null \
      && log "$user:~/$sub pushes to viktor/infra (roster infra_push)"
    return 0
  fi
  [[ "$(runuser -u "$user" -- git -C "$dir" config --get remote.pushDefault 2>/dev/null)" == fork ]] \
    || runuser -u "$user" -- git -C "$dir" config remote.pushDefault fork
}

# Workspace layout: ~/code is a plain directory of per-project clones. A user
# still on the single layout (~/code IS the infra clone) is migrated by moving
# the whole clone — local branches, dirty files, untracked state all survive —
# to ~/code/infra. Running processes follow the moved inode, so live sessions
# keep working (their cwd lands inside ~/code/infra).
ensure_workspace_layout() {
  local user="$1" home tmp
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0
  if [[ -d "$home/code/.git" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] migrate $user:~/code (single clone) -> ~/code/infra"; return 0; fi
    log "migrate $user: ~/code (single infra clone) -> ~/code/infra"
    tmp="$home/.code-workspace-migrate.$$"
    runuser -u "$user" -- mv "$home/code" "$tmp" \
      && mkdir_as "$user" 0755 "$home/code" \
      && runuser -u "$user" -- mv "$tmp" "$home/code/infra" \
      || log "WARN: workspace migration for $user stopped part way; check ~/code and $tmp"
  elif [[ ! -e "$home/code" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] create workspace dir $user:~/code"; return 0; fi
    mkdir_as "$user" 0755 "$home/code" || log "WARN: could not create $user:~/code"
  fi
}

# Single-layout clones often accumulated nested project clones (the old layout
# gave users nowhere else to put them — e.g. ancamilea's tripit inside ~/code).
# After migration such a clone would sit buried at ~/code/infra/<repo>; hoist a
# roster repo to its workspace home instead of stranding it + cloning fresh.
# Only untracked git dirs move — content the infra repo tracks is never touched.
hoist_nested_repo() {
  local user="$1" repo="$2" home src dst
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0
  src="$home/code/infra/$repo"; dst="$home/code/$repo"
  [[ -d "$src/.git" && ! -e "$dst" ]] || return 0
  runuser -u "$user" -- git -C "$home/code/infra" ls-files --error-unmatch "$repo" >/dev/null 2>&1 && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] hoist nested $repo -> $user:$dst"; return 0; fi
  log "hoist nested $repo clone -> $user:~/code/$repo"
  mv "$src" "$dst"
}

# Extra per-project repos for workspace-layout users, cloned from Forgejo AS
# the user (their ~/.git-credentials PAT authenticates against private repos).
# A roster entry is `name` (viktor/<name>) or `owner/name`, such as the user's
# own ebarzin/agents; either clones to ~/code/<name>.
# A failed clone (no access yet, offline) is a WARN — the reconcile must never
# abort over a single repo; the next daily run retries.
repo_url() {  # repo_url <name|owner/name>
  if [[ "$1" == */* ]]; then echo "$FORGEJO_BASE/$1.git"; else echo "$REPO_REMOTE_BASE/$1.git"; fi
}
install_user_repo() {
  local user="$1" repo="$2" home dst url
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0
  dst="$home/code/${repo##*/}"; url="$(repo_url "$repo")"
  [[ -e "$dst" || -L "$dst" ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] clone $url -> $user:$dst"; return 0; fi
  log "clone $repo -> $user:~/code/${repo##*/}"
  runuser -u "$user" -- env GIT_TERMINAL_PROMPT=0 git clone --quiet "$url" "$dst" 2>/dev/null \
    || log "WARN: clone of $repo failed for $user (access/offline?) — skipped"
}

# tmux-persist (web-terminal session save/restore) is authored in-repo and its
# units exec /usr/local/bin/tmux-persist. Keep the deployed binary current from the
# repo each reconcile: it was previously only ever installed by a manual
# setup-devvm.sh run, so a committed edit could sit undeployed. bash -n gates a broken script; cmp avoids needless churn.
sync_tmux_persist() {
  local src="${TMUX_PERSIST_SRC:-$WORKSTATION_DIR/../tmux-persist.sh}" dst=/usr/local/bin/tmux-persist
  [[ -r "$src" ]] || return 0
  bash -n "$src" 2>/dev/null || { log "WARN: $src has a syntax error — tmux-persist sync skipped"; return 0; }
  cmp -s "$src" "$dst" 2>/dev/null && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] tmux-persist -> $dst"; return 0; fi
  install -m 0755 "$src" "$dst"
  log "deployed tmux-persist -> /usr/local/bin (repo copy changed)"
}

# Codex runs a hook as `$SHELL -c '<command>'` with the session's environment,
# or as `$SHELL -lc` when the turn has no shell of its own (codex-rs hooks
# command_runner.rs, build_command). The shell's startup files run first and
# write to the same stdout as the hook. If one of them prints, a hook's JSON
# answer is no longer the whole stdout: Codex then reads the text as model
# context, so a guard's deny (rm-guard, scan-guard) fails open for that user.
# Each Codex user's shell is started the same two ways with `true`, and a
# shell that prints is named in a WARN line. Only the byte count is logged,
# because startup output can hold anything.
check_codex_hook_shells() {
  local u home sh flag out
  for u in $(getent group codex-shared | cut -d: -f4 | tr , ' '); do
    IFS=: read -r _ _ _ _ _ home sh < <(getent passwd "$u") || continue
    for flag in -c -lc; do
      out="$(cd "$home" 2>/dev/null && timeout 10 runuser -u "$u" -- env -i HOME="$home" USER="$u" \
        LOGNAME="$u" SHELL="$sh" PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        "$sh" "$flag" true </dev/null 2>/dev/null || true)"
      out="${out//[[:space:]]/}"   # Codex trims stdout, so whitespace is harmless
      [[ -z "$out" ]] || log "WARN: $u's shell ($sh $flag) prints ${#out} bytes on startup; Codex hook answers fail open for $u until it is silent"
    done
  done
  return 0
}

# Per-user OIDC kubeconfig (kubelogin/PKCE — the `kubernetes` Authentik client is
# public, no secret). Identical for all users: identity comes from each user's own
# interactive OIDC login, which the apiserver maps (email claim) to their RBAC.
# Cluster server + CA are copied from the admin kubeconfig. If-absent, never clobber.
install_user_kubeconfig() {
  local user="$1" home kc server ca
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0
  kc="$home/.kube/config"
  [[ -f "$kc" ]] && return 0
  [[ -r "$ADMIN_KUBECONFIG" ]] || { log "WARN: $ADMIN_KUBECONFIG unreadable -> skip kubeconfig for $user"; return 0; }
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] OIDC kubeconfig -> $user:$kc"; return 0; fi
  server="$(KUBECONFIG="$ADMIN_KUBECONFIG" kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')"
  ca="$(KUBECONFIG="$ADMIN_KUBECONFIG" kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
  [[ -n "$server" && -n "$ca" ]] || { log "WARN: could not read cluster server/CA -> skip kubeconfig for $user"; return 0; }
  mkdir_as "$user" 0700 "$home/.kube" || { log "WARN: could not create $user:~/.kube"; return 0; }
  write_as "$user" 0600 "$kc" <<EOF || { log "WARN: could not write $user:~/.kube/config"; return 0; }
apiVersion: v1
kind: Config
clusters:
- name: homelab
  cluster:
    server: $server
    certificate-authority-data: $ca
contexts:
- name: oidc@homelab
  context:
    cluster: homelab
    user: oidc
current-context: oidc@homelab
users:
- name: oidc
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1beta1
      command: kubectl
      args:
      - oidc-login
      - get-token
      - --oidc-issuer-url=$OIDC_ISSUER
      - --oidc-client-id=kubernetes
      - --oidc-extra-scope=email
      - --oidc-extra-scope=profile
      - --oidc-extra-scope=groups
      - --oidc-extra-scope=offline_access
      interactiveMode: IfAvailable
EOF
  log "wrote OIDC kubeconfig -> $user:~/.kube/config"
}

# Hands-off kubectl for a headless agent. The user's own OIDC login needs a
# browser, so an agent session's kubectl cannot use it. For a user with a
# ServiceAccount of their own, install a DUAL-CONTEXT kubeconfig whose DEFAULT
# context authenticates with that SA's long-lived token, keeping the personal
# OIDC identity as the `oidc@homelab` named context
# (`kubectl --context oidc@homelab`). Two kinds, the browser one first when both
# exist, so `homelab browser` keeps working:
#   <user>-browser in chrome-service (stacks/chrome-service/rbac.tf): what
#     `homelab browser` port-forwards with, plus cluster read
#   <user>-agent in the namespace named <user>
#     (stacks/rbac/modules/rbac/agent-service-accounts.tf): the same rights as
#     the user's own namespace-owner sign-in
# TF (the SA's existence) is the source of truth for WHO gets this; there is no
# roster flag. Idempotent (cmp-guarded; SA tokens are stable) + best-effort
# (cluster/secret unreachable -> WARN, never aborts).
install_sa_kubeconfig() {
  local user="$1" home kc sa ns secret token server ca tmp
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0
  [[ -r "$ADMIN_KUBECONFIG" ]] || return 0
  # Gate: only users with one of the two SAs (TF-driven). Best-effort read.
  if KUBECONFIG="$ADMIN_KUBECONFIG" kubectl --request-timeout=10s -n chrome-service get serviceaccount "${user}-browser" >/dev/null 2>&1; then
    sa="${user}-browser"; ns=chrome-service
  elif KUBECONFIG="$ADMIN_KUBECONFIG" kubectl --request-timeout=10s -n "$user" get serviceaccount "${user}-agent" >/dev/null 2>&1; then
    sa="${user}-agent"; ns="$user"
  else
    return 0
  fi
  secret="${sa}-token"
  token="$(KUBECONFIG="$ADMIN_KUBECONFIG" kubectl --request-timeout=10s -n "$ns" get secret "$secret" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)"
  [[ -n "$token" ]] || { log "WARN: SA token not ready for $user (secret $ns/$secret) — skipped"; return 0; }
  server="$(KUBECONFIG="$ADMIN_KUBECONFIG" kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')"
  ca="$(KUBECONFIG="$ADMIN_KUBECONFIG" kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
  [[ -n "$server" && -n "$ca" ]] || { log "WARN: could not read cluster server/CA -> skip SA kubeconfig for $user"; return 0; }
  kc="$home/.kube/config"
  tmp="$(mktemp)"
  cat > "$tmp" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: homelab
  cluster:
    server: $server
    certificate-authority-data: $ca
contexts:
- name: ${sa}@homelab
  context:
    cluster: homelab
    user: $sa
- name: oidc@homelab
  context:
    cluster: homelab
    user: oidc
current-context: ${sa}@homelab
users:
- name: $sa
  user:
    token: $token
- name: oidc
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1beta1
      command: kubectl
      args:
      - oidc-login
      - get-token
      - --oidc-issuer-url=$OIDC_ISSUER
      - --oidc-client-id=kubernetes
      - --oidc-extra-scope=email
      - --oidc-extra-scope=profile
      - --oidc-extra-scope=groups
      - --oidc-extra-scope=offline_access
      interactiveMode: IfAvailable
EOF
  if cmp -s "$tmp" "$kc" 2>/dev/null; then rm -f "$tmp"; return 0; fi   # already current -> no churn
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] dual-context ($sa default + OIDC) kubeconfig -> $user:$kc"; rm -f "$tmp"; return 0; fi
  { mkdir_as "$user" 0700 "$home/.kube" && write_as "$user" 0600 "$kc" < "$tmp"; } \
    || { log "WARN: failed to write SA kubeconfig for $user"; rm -f "$tmp"; return 0; }
  rm -f "$tmp"
  log "wrote dual-context kubeconfig ($sa default + OIDC) -> $user:~/.kube/config"
  return 0
}

# Idempotently set KEY=VALUE in a t3-serve env file, PRESERVING other lines — so writing
# T3_PORT never clobbers an injected CLAUDE_CODE_OAUTH_TOKEN, and vice-versa. Mode 0600.
env_set() {
  local file="$1" key="$2" val="$3"
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] set $key -> $file"; return 0; fi
  install -d -m 0755 "$(dirname "$file")"
  if [[ -f "$file" ]] && grep -q "^${key}=" "$file"; then
    grep -qx "${key}=${val}" "$file" || sed -i "s|^${key}=.*|${key}=${val}|" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
  chmod 600 "$file"
}

env_unset() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  grep -q "^${key}=" "$file" || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] unset $key -> $file"; return 0; fi
  sed -i "/^${key}=.*/d" "$file"
  chmod 600 "$file"
  log "removed legacy shared $key -> $(basename "$file")"
}

# Install one user's isolated Claude credential renewal flow. The scoped periodic
# Vault token is minted only when this reconcile has admin Vault access (normal
# onboarding/deployment); routine token renewal is performed by the user service.
install_claude_auth_sync() {
  local user="$1" want="${2:-true}" home cfg token_file token policy
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -z "$home" ]] && return 0

  # roster.yaml `claude_auth: false` — the user has an account here but does
  # not use Claude on this box. The timer validates a credential that was
  # never created, so it fails every ~6h forever and raises
  # WorkstationClaudeAuthInvalid with nothing anyone can fix (ancamilea,
  # 2026-08-16: alerting since 2026-08-10). DISABLE rather than skip: this
  # reconcile runs daily against users who may already have it enabled, so a
  # bare `return` would leave a previously-enabled timer running forever.
  # Nothing else is touched — account, clone, t3-serve, Vault token and policy
  # all stay, so flipping the flag back to true re-enables on the next pass.
  if [[ "$want" != "true" ]]; then
    run systemctl disable --now "claude-auth-sync@$user.timer" >/dev/null 2>&1 || true
    run systemctl reset-failed "claude-auth-sync@$user.service" >/dev/null 2>&1 || true
    log "claude-auth-sync DISABLED for $user (roster claude_auth: false)"
    return 0
  fi
  cfg="$home/.config/claude-auth-sync"
  token_file="$cfg/vault-token"
  policy="workstation-claude-$user"

  # The service sandbox makes the rest of $HOME read-only. Pre-create every
  # writable path before systemd enters that sandbox; ReadWritePaths cannot
  # create a missing child beneath a read-only parent.
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry-run] ensure Claude-auth state dirs -> $user"
  else
    mkdir_as "$user" 0700 "$cfg" "$home/.local/state/claude-auth-sync" \
      || log "WARN: could not create the Claude-auth state dirs for $user"
  fi

  if [[ ! -s "$token_file" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "[dry-run] mint scoped Claude-auth Vault token -> $user"
    elif vault_admin token lookup >/dev/null 2>&1 && \
      token="$(vault_admin token create -orphan -period=768h -policy="$policy" \
        -display-name="devvm-claude-auth-$user" -field=token 2>/dev/null)"; then
      if mkdir_as "$user" 0700 "$cfg" && write_as "$user" 0600 "$token_file" <<<"$token"; then
        log "minted isolated Claude-auth Vault token -> $user"
        # Sync once now. On a rebuilt box the timer's first run fired during
        # the build, before this token existed, and the next is ~6 h away, so
        # Claude stayed "Not logged in" after the admin run (round-3 drill,
        # 2026-11-12). Only on a fresh mint: the daily run, which finds the
        # token already there, never starts it. --no-block so a slow Vault
        # does not hold up the rest of provisioning.
        run systemctl start --no-block "claude-auth-sync@$user.service" >/dev/null 2>&1 || true
      else
        log "WARN: minted a Claude-auth Vault token for $user but could not write $token_file"
      fi
    else
      log "WARN: scoped Claude-auth Vault token missing for $user (run provisioner with admin VAULT_TOKEN after vault stack apply)"
    fi
  fi
  run systemctl enable --now "claude-auth-sync@$user.timer" >/dev/null 2>&1 || true
}

# ---- a rebuilt box gets each user's own state back (2026-11-11) --------------
# docs/plans/2026-11-11-disposable-devvm.md: the devvm is rebuilt from code, and
# what a user made by hand comes back from a kept place. These three steps are
# that half for credentials, the Vault renewer and dotfiles. Each writes only
# what is absent, so on the live box they are no-ops.

# The user's hand-made credential files (SSH and GPG keys, Git PATs, gh, gcloud,
# docker, the admin kubeconfig) from Vault, secret/workstation/<user>/files,
# via workstation-creds. Reading those needs an admin Vault token, which the
# daily run does not have, so this restores only when the provisioner is run
# with one: on a rebuild, read from the admin's ~/.vault-token inside sudo and
# never passed on the sudo line, which sudo logs
# (docs/runbooks/devvm-credentials.md). A file already there is never replaced.
restore_user_credentials() {  # restore_user_credentials USER
  local user="$1"
  [[ -s "$CREDS_SRC" ]] || { log "WARN: $CREDS_SRC missing -> credential restore skipped for $user"; return 0; }
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] restore Vault-held credential files -> $user"; return 0; fi
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  if ! vault_admin token lookup >/dev/null 2>&1; then
    [[ -n "${CREDS_NO_VAULT_LOGGED:-}" ]] || log "credential restore skipped: no admin Vault token (expected on the scheduled run)"
    CREDS_NO_VAULT_LOGGED=1
    return 0
  fi
  local out
  if out="$(VAULT_TOKEN="$ADMIN_VAULT_TOKEN" bash "$CREDS_SRC" restore "$user" 2>&1)"; then
    log "$(tail -n 1 <<<"$out")"
  else
    log "WARN: credential restore failed for $user: $(tail -n 1 <<<"$out")"
  fi
}

# ---- each person's Forgejo PAT (2027-01-02) ---------------------------------
# A roster row with `forgejo_user` gets a PAT for that login in
# ~/.git-credentials carrying every scope in FORGEJO_PAT_SCOPES: write:repository
# for clones and pushes, write:issue for file-issue, write:user for `cloud new`,
# which creates a repo the person owns. PATs used to be minted by hand with
# whatever scopes the minter picked, so agents met 403s mid-task (emo had no
# issue scope, Anca no user scope). On an admin run this looks the PAT up among
# the login's tokens by its last eight characters; when it is missing, unknown
# or short of a scope, it mints a new one, writes it in place of the old line,
# stores the file in Vault (workstation-creds capture) and revokes the old
# token. The daily run has no admin Vault token and changes nothing.
#
# The Forgejo admin API needs an admin token, and none is kept: the first user
# that needs one mints a write:admin token for FORGEJO_ADMIN_USER through the
# Forgejo CLI in the pod (the admin kubeconfig), and the EXIT trap revokes it.
# It never goes on a command line: curl reads it from stdin.
FORGEJO_PAT_SCOPES="write:issue,write:repository,write:user"
FORGEJO_ADMIN_USER="${FORGEJO_ADMIN_USER:-viktor}"
FORGEJO_ADMIN_TOKEN=""
FORGEJO_ADMIN_TOKEN_NAME=""
FORGEJO_ADMIN_STATE=""   # "" not tried, ok, or off

forgejo_admin_begin() {  # 0 once FORGEJO_ADMIN_TOKEN holds a live admin token
  case "$FORGEJO_ADMIN_STATE" in ok) return 0 ;; off) return 1 ;; esac
  FORGEJO_ADMIN_STATE=off
  if ! vault_admin token lookup >/dev/null 2>&1; then
    log "Forgejo PAT check skipped: no admin Vault token (expected on the scheduled run)"
    return 1
  fi
  FORGEJO_ADMIN_TOKEN_NAME="devvm-provisioner-$(date -u +%Y%m%d%H%M%S)-$$"
  FORGEJO_ADMIN_TOKEN="$(KUBECONFIG="$ADMIN_KUBECONFIG" kubectl --request-timeout=30s -n forgejo \
    exec deploy/forgejo -- su -s /bin/sh git -c \
    "forgejo admin user generate-access-token --username $FORGEJO_ADMIN_USER --token-name $FORGEJO_ADMIN_TOKEN_NAME --scopes write:admin --raw" \
    2>/dev/null | tail -n 1)"
  if [[ ! "$FORGEJO_ADMIN_TOKEN" =~ ^[0-9a-f]{40}$ ]]; then
    FORGEJO_ADMIN_TOKEN=""
    log "WARN: could not mint a Forgejo admin token -> Forgejo PAT check skipped"
    return 1
  fi
  FORGEJO_ADMIN_STATE=ok
}

forgejo_admin_api() {  # forgejo_admin_api METHOD PATH [JSON]: the response body
  local args=(-fsS --max-time 30 -X "$1" "$FORGEJO_BASE/api/v1$2" -K -)
  [[ -n "${3:-}" ]] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  curl "${args[@]}" <<<"header = \"Authorization: token $FORGEJO_ADMIN_TOKEN\""
}

forgejo_admin_end() {  # revoke the run's admin token; called from the EXIT trap
  [[ "$FORGEJO_ADMIN_STATE" == ok ]] || return 0
  forgejo_admin_api DELETE "/admin/users/$FORGEJO_ADMIN_USER/tokens/$FORGEJO_ADMIN_TOKEN_NAME" >/dev/null \
    || log "WARN: could not revoke Forgejo token $FORGEJO_ADMIN_TOKEN_NAME of $FORGEJO_ADMIN_USER; delete it in Forgejo"
  FORGEJO_ADMIN_STATE="" FORGEJO_ADMIN_TOKEN=""
}

ensure_forgejo_pat() {  # ensure_forgejo_pat USER
  local user="$1" login home file host prefix creds="" tok="" tokens cur="" missing name new newtok out
  login="$(jq -r --arg u "$user" '.accounts[$u].forgejo_user // empty' "$desired_file")"
  [[ -n "$login" ]] || return 0
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] Forgejo PAT scopes ($FORGEJO_PAT_SCOPES) -> $user as $login"; return 0; fi
  forgejo_admin_begin || return 0
  file="$home/.git-credentials" host="${FORGEJO_BASE#https://}" prefix="https://$login:"
  [[ -f "$file" ]] && creds="$(runuser -u "$user" -- cat "$file" 2>/dev/null)"
  tok="$(awk -v p="$prefix" -v h="@$host" 'index($0, p) == 1 && (substr($0, length($0) - length(h) + 1) == h || substr($0, length($0) - length(h)) == h "/") {
    t = substr($0, length(p) + 1); sub(/@[^@]*$/, "", t); print t; exit }' <<<"$creds")"
  if ! tokens="$(forgejo_admin_api GET "/admin/users/$login/tokens?limit=50")"; then
    log "WARN: could not list the Forgejo tokens of $login -> PAT check skipped for $user"
    return 0
  fi
  [[ ${#tok} -ge 8 ]] && cur="$(jq -c --arg l8 "${tok: -8}" 'map(select(.token_last_eight == $l8)) | .[0] // empty' <<<"$tokens")"
  if [[ -n "$cur" ]]; then
    missing="$(jq -r --arg want "$FORGEJO_PAT_SCOPES" '($want | split(",")) - .scopes | join(",")' <<<"$cur")"
    [[ -z "$missing" ]] && return 0
    log "Forgejo PAT of $user ($login) lacks $missing -> minting a new one"
  else
    log "Forgejo PAT of $user ($login) is missing or unknown to Forgejo -> minting a new one"
  fi
  name="devvm-git-$(date -u +%Y%m%d%H%M%S)"
  new="$(forgejo_admin_api POST "/admin/users/$login/tokens" \
    "$(jq -nc --arg n "$name" --arg s "$FORGEJO_PAT_SCOPES" '{name: $n, scopes: ($s | split(","))}')")" || new=""
  newtok="$(jq -r '.sha1 // empty' <<<"$new" 2>/dev/null)"
  if [[ ! "$newtok" =~ ^[0-9a-f]{40}$ ]]; then
    log "WARN: could not mint a Forgejo PAT for $login"
    return 0
  fi
  if ! { awk -v p="$prefix" -v h="@$host" 'NF && !(index($0, p) == 1 && (substr($0, length($0) - length(h) + 1) == h || substr($0, length($0) - length(h)) == h "/"))' <<<"$creds"
         printf 'https://%s:%s@%s\n' "$login" "$newtok" "$host"; } | write_as "$user" 0600 "$file"; then
    log "WARN: could not write $user's ~/.git-credentials; revoking the new PAT $name"
    forgejo_admin_api DELETE "/admin/users/$login/tokens/$name" >/dev/null || true
    return 0
  fi
  log "wrote a Forgejo PAT $name ($FORGEJO_PAT_SCOPES) -> $user:~/.git-credentials"
  if out="$(VAULT_TOKEN="$ADMIN_VAULT_TOKEN" bash "$CREDS_SRC" capture "$user" .git-credentials 2>&1)"; then
    log "$(tail -n 1 <<<"$out")"
  else
    log "WARN: could not store $user's ~/.git-credentials in Vault: $(tail -n 1 <<<"$out")"
  fi
  if [[ -n "$cur" ]]; then
    forgejo_admin_api DELETE "/admin/users/$login/tokens/$(jq -r .id <<<"$cur")" >/dev/null \
      && log "revoked the old Forgejo PAT $(jq -r .name <<<"$cur") of $login" \
      || log "WARN: could not revoke the old Forgejo PAT $(jq -r .name <<<"$cur") of $login"
  fi
}

# vault-token-renew for every user it has a token scope for (vtr_resolve_config
# in the script itself decides that, so the two cannot disagree): the script in
# ~/.local/bin, its user units, linger so the timer fires logged out, and a
# first periodic token when ~/.vault-token is absent and this run holds admin
# Vault access. Installed by hand before 2026-11-11
# (docs/runbooks/vault-token-renew-devvm.md).
# Rootless Docker for an account outside the docker group (roster_engine
# rootless_docker). The user's own dockerd runs under their systemd user
# manager, so a container's root is that user: `-v /:/h` reads only what the
# user could. dockerd-rootless-setuptool.sh writes ~/.config/systemd/user/
# docker.service and makes the `rootless` context current, so `docker` finds
# it with no DOCKER_HOST. daemon.json carries the same in-cluster registry as
# the system daemon's /etc/docker/daemon.json. Ubuntu's AppArmor profile for
# /usr/bin/rootlesskit is what lets it make a user namespace.
install_rootless_docker() {  # install_rootless_docker USER
  local user="$1" home uid
  home="$(getent passwd "$user" | cut -d: -f6)"
  uid="$(id -u "$user" 2>/dev/null)" || return 0
  [[ -n "$home" && -d "$home" ]] || return 0
  command -v dockerd-rootless-setuptool.sh >/dev/null 2>&1 || { log "WARN: docker-ce-rootless-extras missing -> no rootless Docker for $user"; return 0; }
  grep -q "^$user:" /etc/subuid && grep -q "^$user:" /etc/subgid || { log "WARN: $user has no subuid/subgid range -> no rootless Docker"; return 0; }
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] rootless Docker -> $user"; return 0; fi
  mkdir_as "$user" 0700 "$home/.config/docker" || return 0
  local want='{ "insecure-registries": ["10.0.20.10:5000"], "features": { "buildkit": true } }'
  if [[ "$(cat "$home/.config/docker/daemon.json" 2>/dev/null)" != "$want" ]]; then
    write_as "$user" 0600 "$home/.config/docker/daemon.json" <<<"$want"
  fi
  [[ "$(loginctl show-user "$user" -p Linger 2>/dev/null)" == "Linger=yes" ]] || loginctl enable-linger "$user" >/dev/null 2>&1 || true
  local asu=(runuser -u "$user" -- env "HOME=$home" "XDG_RUNTIME_DIR=/run/user/$uid" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus" PATH=/usr/bin:/bin)
  if [[ ! -s "$home/.config/systemd/user/docker.service" ]]; then
    if "${asu[@]}" dockerd-rootless-setuptool.sh install >/dev/null 2>&1; then
      log "installed rootless Docker -> $user"
    else
      log "WARN: rootless Docker setup failed for $user"; return 0
    fi
  fi
  "${asu[@]}" systemctl --user is-active --quiet docker.service 2>/dev/null \
    || "${asu[@]}" systemctl --user enable --now docker.service >/dev/null 2>&1 \
    || log "WARN: could not start rootless Docker for $user"
}

install_vault_token_renew() {  # install_vault_token_renew USER
  local user="$1" home uid policies flags=() p token changed=0 f
  [[ -s "$VTR_SRC" && -s "$VTR_SERVICE" && -s "$VTR_TIMER" ]] || return 0
  if ! policies="$(bash -c 'source "$1"; vtr_resolve_config "$2" && echo "${VTR_MINT_POLICIES[*]}"' _ "$VTR_SRC" "$user" 2>/dev/null)"; then
    log "vault-token-renew: no token scope for $user in vault-token-renew.sh -> skipped"
    return 0
  fi
  home="$(getent passwd "$user" | cut -d: -f6)"
  uid="$(id -u "$user" 2>/dev/null)" || return 0
  [[ -n "$home" && -d "$home" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] vault-token-renew script + units + timer -> $user"; return 0; fi
  for f in "$home/.local/bin" "$home/.config/systemd/user"; do
    [[ -d "$f" ]] || mkdir_as "$user" 0755 "$f" || { log "WARN: could not create $f"; return 0; }
  done
  if ! cmp -s "$VTR_SRC" "$home/.local/bin/vault-token-renew"; then
    write_as "$user" 0755 "$home/.local/bin/vault-token-renew" < "$VTR_SRC" && changed=1
  fi
  for f in service timer; do
    p="VTR_${f^^}"
    if ! cmp -s "${!p}" "$home/.config/systemd/user/vault-token-renew.$f"; then
      write_as "$user" 0644 "$home/.config/systemd/user/vault-token-renew.$f" < "${!p}" && changed=1
    fi
  done
  [[ "$(loginctl show-user "$user" -p Linger 2>/dev/null)" == "Linger=yes" ]] || loginctl enable-linger "$user" >/dev/null 2>&1 || true
  local sysu=(runuser -u "$user" -- env "XDG_RUNTIME_DIR=/run/user/$uid" systemctl --user)
  if (( changed )) || ! "${sysu[@]}" is-enabled --quiet vault-token-renew.timer 2>/dev/null; then
    "${sysu[@]}" daemon-reload >/dev/null 2>&1 || true
    "${sysu[@]}" enable --now vault-token-renew.timer >/dev/null 2>&1 \
      || log "WARN: could not enable vault-token-renew.timer for $user (user manager not up?)"
    log "installed vault-token-renew -> $user"
  fi
  [[ -s "$home/.vault-token" ]] && return 0
  for p in $policies; do flags+=("-policy=$p"); done
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  if vault_admin token lookup >/dev/null 2>&1 && \
     token="$(vault_admin token create -orphan -period=768h "${flags[@]}" -display-name="devvm-$user" -field=token 2>/dev/null)" && \
     [[ -n "$token" ]] && write_as "$user" 0600 "$home/.vault-token" <<<"$token"; then
    log "minted periodic Vault token -> $user:~/.vault-token"
  else
    log "WARN: no ~/.vault-token for $user (run the provisioner with an admin VAULT_TOKEN to mint one)"
  fi
}

# The user's dotfiles: `chezmoi init` from the roster row's `dotfiles`
# Forgejo repo (wizard: viktor/dot_files, emo: ebarzin/dotfiles), then an
# apply, ONCE per box: an existing ~/.local/share/chezmoi is the user's live
# source and is never touched, since a whole-tree apply over a home that
# drifted from the repo would overwrite work. --exclude=encrypted skips the
# GPG-encrypted entries, which need a passphrase; on the devvm the files they
# hold (the admin kubeconfig among them) come from Vault through
# restore_user_credentials, which runs first.
#
# The regular files under ~/.claude and ~/.codex are never written from here:
# the session store restores them (step 4a), and its copy is the newer one. A
# chezmoi copy written first would be kept by the restore (tar
# --skip-old-files) and then sent back to the store by the ingest as the
# newest, which is how drill 5 got wizard's stale plugin lists. So the apply
# runs in two parts (dotfiles_apply): every other top-level entry whole, and
# those two directories with files excluded, so their links (CLAUDE.md,
# AGENTS.md, skills) and directories still come from the dotfiles.
# chezmoi itself is installed into ~/.local/bin, pinned, when absent.
install_user_dotfiles() {  # install_user_dotfiles USER REPO|-
  local user="$1" repo="$2" home uid bin src
  [[ -n "$repo" && "$repo" != "-" ]] || return 0
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  src="$home/.local/share/chezmoi"
  # A first init that failed (Forgejo or the network down) leaves an empty
  # source directory behind. rmdir removes only an empty one, so that case is
  # retried and a real source, which always has files, is left alone.
  if [[ -e "$src" || -L "$src" ]]; then
    [[ "$DRY_RUN" != 1 && ! -L "$src" ]] && runuser -u "$user" -- rmdir "$src" 2>/dev/null || return 0
    log "retrying dotfiles for $user: ~/.local/share/chezmoi was left empty"
  fi
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] chezmoi init --apply $repo -> $user"; return 0; fi
  bin="$home/.local/bin/chezmoi"
  if [[ ! -x "$bin" ]]; then
    runuser -u "$user" -- sh -c 'cd "$1" && curl -fsSL https://get.chezmoi.io | sh -s -- -b "$1/.local/bin" -t "$2"' \
      _ "$home" "$CHEZMOI_VERSION" >/dev/null 2>&1 || { log "WARN: could not install chezmoi for $user"; return 0; }
  fi
  # </dev/null throughout: this runs inside step 4's read loop, and a chezmoi
  # prompt reading stdin would eat the remaining users.
  if ! runuser -u "$user" -- env HOME="$home" "$bin" init --no-tty "$(repo_url "$repo")" </dev/null >/dev/null 2>&1; then
    log "WARN: chezmoi init --apply $repo for $user finished with errors (some entries may be missing)"
    runuser -u "$user" -- rmdir "$src" 2>/dev/null || true   # nothing cloned: let the next run retry
  elif dotfiles_apply "$user" "$home" "$bin"; then
    log "applied dotfiles $repo -> $user"
  else
    log "WARN: chezmoi apply of $repo for $user finished with errors (some entries may be missing)"
  fi
  uid="$(id -u "$user" 2>/dev/null)" && \
    runuser -u "$user" -- env "XDG_RUNTIME_DIR=/run/user/$uid" systemctl --user daemon-reload >/dev/null 2>&1 || true
}

# dotfiles_apply USER HOME BIN: apply the user's initialised chezmoi source in
# two parts, so the session store's files under ~/.claude and ~/.codex are never
# overwritten (install_user_dotfiles says why). Returns 1 when either part
# reported an error; --keep-going applies the rest regardless.
dotfiles_apply() {
  local user="$1" home="$2" bin="$3" t rc=0 rest=() agent=()
  local cz=(runuser -u "$user" -- env HOME="$home" "$bin")
  while IFS= read -r t; do
    case "$t" in
      ""|*/*) ;;
      .claude|.codex) agent+=("$home/$t") ;;
      *) rest+=("$home/$t") ;;
    esac
  done < <("${cz[@]}" managed --path-style=relative </dev/null 2>/dev/null | sort -u)
  if (( ${#rest[@]} )); then
    "${cz[@]}" apply --force --no-tty --keep-going --exclude=encrypted "${rest[@]}" </dev/null >/dev/null 2>&1 || rc=1
  fi
  if (( ${#agent[@]} )); then
    "${cz[@]}" apply --force --no-tty --keep-going --exclude=encrypted,files "${agent[@]}" </dev/null >/dev/null 2>&1 || rc=1
  fi
  return "$rc"
}

# The admin's own infra checkout at ~/code/infra. Non-admins get a locked clone
# from install_locked_clone; the admin's was made by hand, so on a new box there
# was none, and both the daily run (whose WORKSTATION_DIR is that checkout) and
# the rebuild command in docs/runbooks/devvm-credentials.md stopped at "roster/
# engine not under ...". The bootstrap's own run, from its clone in /opt, makes
# it. Cloned over HTTPS from Forgejo, where infra is public, as the admin; it
# stays git-crypt locked until a run with an admin token unlocks it
# (unlock_admin_infra_clone, below). An existing ~/code/infra, or a ~/code that
# is itself the clone, is never touched.
install_admin_infra_clone() {  # install_admin_infra_clone USER
  local user="$1" home dst
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  dst="$home/code/infra"
  [[ -e "$dst" || -L "$dst" || -e "$home/code/.git" ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] clone infra -> $user:~/code/infra"; return 0; fi
  if [[ ! -d "$home/code" ]]; then
    mkdir_as "$user" 2770 "$home/code" || { log "WARN: could not create $user:~/code"; return 0; }
    runuser -u "$user" -- chgrp code-shared "$home/code" 2>/dev/null || true
  fi
  log "clone infra -> $user:~/code/infra (locked; a run with an admin Vault token unlocks it)"
  if runuser -u "$user" -- env GIT_TERMINAL_PROMPT=0 git clone --quiet "$FORGEJO_INFRA_REMOTE" "$dst" 2>/dev/null; then
    runuser -u "$user" -- git -C "$dst" remote add forgejo "$FORGEJO_INFRA_REMOTE" 2>/dev/null || true
  else
    log "WARN: clone of infra failed for $user (offline?); the next run retries"
  fi
}

# The admin's ~/code/infra comes from install_admin_infra_clone git-crypt
# locked, and until round 3 of the disposable-devvm plan the admin unlocked it
# by hand on every rebuild. On a run whose admin Vault token reads secret/recovery/infra-git-crypt,
# this does it: the key (git_crypt_key_b64) goes through pipes into a 0600 file
# in a 0700 directory the admin owns, git-crypt unlocks the clone as the admin,
# and the directory is removed. The key is never on a command line, in an
# environment or in a log line. A clone that already holds its key
# (.git/git-crypt/keys/default) is not touched, so the live box's clone is left
# alone and nothing is ever locked again. Only on the live box's address: drills
# keep the key off throwaway disks, unless root opted the drill in with
# `touch $STATEDIR/drill-unlock-infra` (docs/runbooks/devvm-drill.md).
# The filters then get --key-file, as wizard's live clone has had since
# 2026-11-09: git-crypt 0.7.0 looks for its key under a linked worktree's own
# gitdir, so without it a plain `git worktree add` (T3 worktree threads) fails
# in the smudge filter.
unlock_admin_infra_clone() {  # unlock_admin_infra_clone USER
  local user="$1" home dst kf d b64 out
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  dst="$home/code/infra"
  [[ -d "$dst/.git" && ! -L "$dst" ]] || return 0
  kf="$dst/.git/git-crypt/keys/default"
  [[ -e "$kf" || -L "$kf" ]] && return 0
  if ! is_live_devvm && [[ ! -e "$STATEDIR/drill-unlock-infra" ]]; then
    log "not the live devvm: $user:~/code/infra stays locked (a drill opts in with: touch $STATEDIR/drill-unlock-infra)"
    return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] git-crypt unlock $user:~/code/infra with secret/recovery/infra-git-crypt git_crypt_key_b64"; return 0; fi
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  if ! vault_admin token lookup >/dev/null 2>&1; then
    log "infra unlock skipped: no admin Vault token (expected on the scheduled run)"
    return 0
  fi
  command -v git-crypt >/dev/null || { log "WARN: git-crypt is not installed -> $user:~/code/infra stays locked"; return 0; }
  if ! b64="$(vault_admin kv get -field=git_crypt_key_b64 secret/recovery/infra-git-crypt 2>/dev/null)" || [[ -z "$b64" ]]; then
    log "infra unlock skipped: this Vault token cannot read secret/recovery/infra-git-crypt git_crypt_key_b64 (the bootstrap's cannot; the admin run unlocks)"
    return 0
  fi
  if ! d="$(runuser -u "$user" -- mktemp -d "${INFRA_UNLOCK_TMP:-/tmp}/infra-unlock.XXXXXX")"; then
    unset b64; log "WARN: no key directory for $user -> ~/code/infra stays locked"; return 0
  fi
  if ! printf '%s' "$b64" | base64 -d 2>/dev/null | write_as "$user" 0600 "$d/key"; then
    log "WARN: could not write the git-crypt key for $user -> ~/code/infra stays locked"
  elif ! out="$(runuser -u "$user" -- env HOME="$home" sh -c 'cd "$1" && git-crypt unlock "$2"' _ "$dst" "$d/key" </dev/null 2>&1)"; then
    log "WARN: git-crypt unlock of $user:~/code/infra failed: $(head -n 1 <<<"$out")"
  else
    runuser -u "$user" -- env HOME="$home" git -C "$dst" config filter.git-crypt.smudge "\"git-crypt\" smudge --key-file $kf" &&
      runuser -u "$user" -- env HOME="$home" git -C "$dst" config filter.git-crypt.clean "\"git-crypt\" clean --key-file $kf" &&
      runuser -u "$user" -- env HOME="$home" git -C "$dst" config diff.git-crypt.textconv "\"git-crypt\" diff --key-file $kf" ||
      log "WARN: could not add --key-file to $user:~/code/infra's git-crypt filters (worktrees will not decrypt)"
    log "unlocked $user:~/code/infra with secret/recovery/infra-git-crypt git_crypt_key_b64"
  fi
  unset b64
  runuser -u "$user" -- rm -rf "$d"
  return 0
}

# Shared logins that live outside any home (setup-devvm.sh section 8, which a
# rebuilt box never ran): the one ChatGPT login every codex user shares, at
# /opt/codex-shared/auth.json (codex-auth-backup keeps secret/workstation
# codex_shared_auth_json current), and each person's chrome hub config,
# /etc/t3-serve/chrome-hub-<user>.json, which install_chrome_hub copies into
# their home. Only with an admin Vault token, and only what is missing: the
# live Codex file is newer than Vault between two backups.
stage_shared_auth() {
  local need=0 u auth t out   # need: 2 = the Codex login, 1 = a hub config
  [[ -s "$CODEX_SHARED_DIR/auth.json" ]] || need=2
  if [[ -s "$HUBS_MAP" ]]; then
    for u in $(jq -r 'keys[]' "$HUBS_MAP" 2>/dev/null); do
      [[ -s "$ENVDIR/chrome-hub-$u.json" ]] || { need=$((need | 1)); break; }
    done
  fi
  (( need )) || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] stage the shared Codex login and chrome hub configs from Vault"; return 0; fi
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  if ! vault_admin token lookup >/dev/null 2>&1; then
    log "shared login staging skipped: no admin Vault token (expected on the scheduled run)"
    return 0
  fi
  if (( need & 2 )); then
    if auth="$(vault_admin kv get -field=codex_shared_auth_json secret/workstation 2>/dev/null)" && [[ -n "$auth" ]]; then
      getent group codex-shared >/dev/null 2>&1 || groupadd codex-shared
      install -d -m 2770 "$CODEX_SHARED_DIR" && chgrp codex-shared "$CODEX_SHARED_DIR" && chmod 2770 "$CODEX_SHARED_DIR"
      # Group members can write in this directory, so the temp file is made
      # with mktemp (exclusive create) rather than a name they could plant.
      if t="$(mktemp "$CODEX_SHARED_DIR/.auth.json.XXXXXX")" && printf '%s\n' "$auth" > "$t" &&
         chgrp codex-shared "$t" && chmod 0660 "$t" && mv -f "$t" "$CODEX_SHARED_DIR/auth.json"; then
        log "staged the shared Codex login -> $CODEX_SHARED_DIR/auth.json"
      else
        rm -f "$t"; log "WARN: could not write $CODEX_SHARED_DIR/auth.json"
      fi
    else
      log "WARN: secret/workstation codex_shared_auth_json unreadable -> shared Codex login not staged"
    fi
  fi
  if (( need & 1 )) && [[ -s "$HUBS_SRC" ]]; then
    if out="$(VAULT_TOKEN="$ADMIN_VAULT_TOKEN" CHROME_HUBS_MAP="$HUBS_MAP" CHROME_HUBS_OUT="$ENVDIR" bash "$HUBS_SRC" 2>&1)"; then
      log "chrome hub configs: $(grep -c 'staged' <<<"$out") staged"
    else
      log "WARN: chrome hub staging failed: $(tail -n 1 <<<"$out")"
    fi
  fi
  return 0
}

# Re-deploy the managed per-user Claude launcher to ~/start-claude.sh. /etc/skel only
# seeds it at account creation (setup-devvm.sh), so without this a launcher edit never
# reaches EXISTING users — they keep running a stale copy. Copy-if-changed from the repo's
# skel/, owned by the user, 0755. (We deliberately do NOT re-copy .tmux.conf: terminal-lobby
# appends a managed persistence section to each user's ~/.tmux.conf that a re-copy would clobber.)
deploy_user_launcher() {
  local user="$1" home src dst
  src="${LAUNCHER_SRC:-$WORKSTATION_DIR/skel/start-claude.sh}"
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" && -f "$src" ]] || return 0
  dst="$home/start-claude.sh"
  cmp -s "$src" "$dst" 2>/dev/null && return 0          # already current -> no churn
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] deploy launcher -> $dst"; return 0; fi
  write_as "$user" 0755 "$dst" < "$src" || { log "WARN: could not deploy start-claude.sh -> $user"; return 0; }
  log "deployed start-claude.sh -> $user"
}

# Ensure the per-user NATIVE claude install (the recommended runtime: ~user/.local/bin/claude,
# self-updating) — used by BOTH the terminal launcher AND the user's t3-serve instance. We do
# NOT npm-install claude system-wide (npm/npx isn't the recommended runtime); each user gets
# their own native install. Idempotent: skip if already present. Runs the official native
# installer AS the user (into their ~/.local). Best-effort: a failure WARNs and retries next
# reconcile (start-claude.sh also self-bootstraps the terminal path).
install_user_claude_native() {
  local user="$1" home
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  [[ -x "$home/.local/bin/claude" ]] && return 0          # already native -> done
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] native claude install -> $user"; return 0; fi
  if runuser -u "$user" -- bash -lc 'curl -fsSL https://claude.ai/install.sh | bash' >/dev/null 2>&1; then
    log "installed native claude -> $user"
  else
    log "WARN: native claude install failed for $user (retries next reconcile)"
  fi
}

# Per-user playwright-mcp browser MCP — ALL tiers incl. admin. Idempotent, so a
# routine reconcile never disturbs a live user: (1) the user's chrome hub config;
# (2) record when the user's Claude `playwright` entry first names tl-browser;
# (3) retire the old hand-made user units; (4) `enable --now` the system template
# instances (idempotent — does NOT restart an already-running server). Needs
# PLAYWRIGHT_PORT already in the per-user playwright env (written by the
# section-5c loop) + the token staged by setup-devvm.sh (section 8c).
#
# The `playwright` MCP entry itself comes from the `defaults` of
# agent-hooks/mcp-policy.json: mcp_sync.py (sync_user_mcp) adds it to each
# user's ~/.agents/mcp.json once, and copies it to Claude, Codex and Pi. It is
# terminal-lobby's /usr/local/bin/tl-browser, a stdio launcher that gives each
# session its own browser, which the person can watch and take over from the
# lobby, and which is shut when the agent is done (terminal-lobby ADR-0035).
# Until 2026-12-18 this step wrote the entry with `claude mcp add`, and before
# tl-browser existed it was an http entry for the shared per-user
# playwright-mcp@ server on PLAYWRIGHT_PORT. That http form has no default:
# the port differs per user, which a machine-wide policy cannot say, and the
# playbook installs terminal-lobby on every devvm. The policy's `superseded`
# list makes mcp_sync.py replace an old http://localhost:<port>/mcp entry with
# tl-browser, and `retired` removes the old `playwright-shared` entry for the
# same server. The shared server stays up only while a Claude process that
# read an old http entry is still running, see playwright_stdio_settled.
install_playwright() {
  local user="$1" home port
  local tl_browser="${TL_BROWSER_BIN:-/usr/local/bin/tl-browser}"
  local since_file="$STATEDIR/playwright-stdio-$user.since" entry
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  port="$(grep -oE 'PLAYWRIGHT_PORT=[0-9]+' "$ENVDIR/playwright-$user.env" 2>/dev/null | cut -d= -f2 || true)"
  [[ -n "$port" ]] || { log "WARN: no PLAYWRIGHT_PORT for $user -> skip playwright"; return 0; }

  # (1) the user's own hub config (snapshot + write-back URLs and tokens)
  install_chrome_hub "$user" "$home"

  # (2) the moment the user's Claude entry first named tl-browser, recorded
  #     once in a root-owned file. Read as root from ~/.claude.json, which is
  #     never written here.
  if [[ "$DRY_RUN" != 1 && -x "$tl_browser" && ! -s "$since_file" ]]; then
    entry="$(jq -r '.mcpServers.playwright.command // empty' "$home/.claude.json" 2>/dev/null)" || entry=""
    if [[ "$entry" == "$tl_browser" ]]; then
      date +%s > "$since_file.tmp" && mv -f "$since_file.tmp" "$since_file" \
        && log "recorded the playwright stdio switch for $user"
    fi
  fi

  # (3) retire the hand-made `systemd --user` units the template unit replaced.
  #     Enabling the system instance is NOT enough on a box that predates it:
  #     the old user unit keeps running with its own HARDCODED --port, the new
  #     one cannot bind, and it crash-loops on EADDRINUSE forever. Found
  #     2026-08-14 with all three users broken and 184k-187k restarts each,
  #     wizard's and ancamilea's ports cross-wired (each holding the other's).
  #     The unit file is renamed rather than deleted so the retirement is
  #     visible and reversible.
  retire_legacy_playwright_units "$user"

  # (4) enable the system template instances. `enable --now` is idempotent and
  #     does NOT restart a running unit, so a live user is undisturbed.
  if [[ "${2:-false}" == "true" ]]; then
    # roster `parked: true` — stop the per-user browser MCP rather than skip it,
    # for the same reason as claude-auth-sync: this reconcile also runs against
    # users who already have it enabled, so a bare skip leaves it running.
    run systemctl disable --now "playwright-mcp@$user.service" >/dev/null 2>&1 || true
    run systemctl disable --now "playwright-snapshot-refresh@$user.timer" >/dev/null 2>&1 || true
    run systemctl reset-failed "playwright-mcp@$user.service" >/dev/null 2>&1 || true
    run systemctl reset-failed "playwright-snapshot-refresh@$user.service" >/dev/null 2>&1 || true
    log "playwright MCP DISABLED for $user (roster parked: true)"
    return 0
  fi
  # The snapshot-refresh timer keeps the shared storage state fresh, and
  #     tl-browser's host reads that same file, so it stays on either way.
  run systemctl enable --now "playwright-snapshot-refresh@$user.timer" >/dev/null 2>&1 || true
  if [[ -x "$tl_browser" ]] && playwright_stdio_settled "$user" "$since_file"; then
    if systemctl is-enabled --quiet "playwright-mcp@$user.service" 2>/dev/null; then
      run systemctl disable --now "playwright-mcp@$user.service" >/dev/null 2>&1 || true
      log "playwright-mcp@$user retired: every Claude session of $user uses tl-browser now"
    fi
    return 0
  fi
  run systemctl enable --now "playwright-mcp@$user.service" >/dev/null 2>&1 || true
}

# Copy USER's staged hub config (stage-chrome-hubs.sh) to ~/.config/chrome-hub/
# hub.json whenever it differs, so a token rotation reaches the user on the next
# reconcile. A user with no staged file has no hub: nothing is written, and the
# snapshot refresh and every browser's write-back stay off for them.
install_chrome_hub() {
  local user="$1" home="$2" staged="$ENVDIR/chrome-hub-$1.json" dest
  dest="$home/.config/chrome-hub/hub.json"
  [[ -r "$staged" ]] || return 0
  if ! cmp -s "$staged" "$dest" 2>/dev/null; then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] install chrome hub config -> $user"; return 0; fi
    if mkdir_as "$user" 0700 "$home/.config/chrome-hub" \
       && write_as "$user" 0600 "$dest" < "$staged"; then
      log "installed chrome hub config -> $user"
    else
      log "WARN: could not install the chrome hub config for $user"
      return 0
    fi
  fi
  # The T3 browser sync (units from the devvm playbook). enable --now is
  # idempotent and never restarts a running unit.
  if [[ -f /etc/systemd/system/t3-browser-cookies@.timer ]]; then
    run systemctl enable --now "t3-browser-cookies@$user.timer" >/dev/null 2>&1 || true
  fi
}

# True once USER's playwright entry has been switched to tl-browser (SINCE_FILE
# holds the epoch second it happened) AND every claude process USER has running
# started after that second. Claude reads ~/.claude.json at launch, so a session
# started before the switch still talks to the shared http server; stopping that
# server under it would break its browser tools mid-task.
playwright_stdio_settled() {
  local user="$1" since_file="$2" since now etimes comm
  [[ -s "$since_file" ]] || return 1
  since="$(cat "$since_file")"
  [[ "$since" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)"
  while read -r etimes comm; do
    [[ "$comm" == claude && "$etimes" =~ ^[0-9]+$ ]] || continue
    (( now - etimes > since )) || return 1
  done < <(ps -u "$user" -o etimes=,comm= 2>/dev/null)
  return 0
}

# Stop + disable + rename the pre-template per-user playwright units, if present.
# Idempotent: a user who never had them, or was already migrated, is a no-op.
retire_legacy_playwright_units() {
  local user="$1" home uid unit f
  home="$(getent passwd "$user" | cut -d: -f6)" || return 0
  uid="$(id -u "$user" 2>/dev/null)" || return 0
  for unit in playwright-mcp.service playwright-snapshot-refresh.timer playwright-snapshot-refresh.service; do
    f="$home/.config/systemd/user/$unit"
    [[ -f "$f" ]] || continue
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] retire legacy $unit -> $user"; continue; fi
    runuser -u "$user" -- env "XDG_RUNTIME_DIR=/run/user/$uid" \
      systemctl --user disable --now "$unit" >/dev/null 2>&1 || true
    mv "$f" "$f.superseded-by-system-unit"
    log "retired legacy user unit $unit for $user (superseded by the system template)"
  done
}

# --- shared beads task DB (all users) ---------------------------------------
# `bd` in a user's ~/code needs .beads/metadata.json pointing at the SHARED
# Dolt server, carrying the shared project's identity. Left to itself, `bd`
# self-initialises a NEW project on a local port, and that config can never
# reach the team's issues.
#
# Found on emo 2026-09-02 (infra#31, PRD task 2.3): his metadata read
# host=127.0.0.1 port=23209 database="in" with its own project_id, so `bd list`
# died with "Dolt server unreachable ... auto-start is suppressed". Repointing
# it at the shared server then failed a second, better check — PROJECT IDENTITY
# MISMATCH — because a locally-initialised project_id cannot open a database
# belonging to another project. Both have to match, which is why this writes
# the identity too and not just the address.
#
# The shared facts come from scripts/workstation/beads/metadata.json in this
# repo, read from origin/master by step 0a ($BEADS_SRC). Until 2026-11-03 they
# were read from wizard's ~/code/.beads/metadata.json, which the ~/code monorepo
# tracked; the monorepo was dissolved, so the copy here is now the source and
# wizard's own ~/code/.beads is written from it too (install_admin_beads). If
# the source is missing this is skipped with a warning rather than guessing.
#
# A non-admin's metadata sits in their infra clone's .beads/, which infra tracks
# with a local-project default: ~/code/.beads on the single layout, and
# ~/code/infra/.beads on the workspace layout, where the migration moved it.
# Both are pointed when present; neither is created.
install_beads() {
  local user="$1" home admin_meta dir
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home/code" ]] || return 0
  admin_meta="$BEADS_SRC/metadata.json"
  [[ -r "$admin_meta" ]] || { log "WARN: no beads metadata at $BEADS_SRC -> skip beads for $user"; return 0; }
  if [[ "$user" == "wizard" ]]; then install_admin_beads "$home"; return 0; fi
  for dir in "$home/code" "$home/code/infra"; do
    [[ -f "$dir/.beads/metadata.json" && ! -L "$dir/.beads" ]] || continue
    point_user_beads "$user" "$dir" "$admin_meta"
  done
  return 0
}

# point_user_beads <user> <dir> <source metadata>: <dir>/.beads/metadata.json.
point_user_beads() {
  local user="$1" dir="$2" admin_meta="$3" user_meta="$2/.beads/metadata.json"
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry-run] point $user's beads ($dir) at the shared Dolt server + project identity"
    return 0
  fi

  # Rewrite only the server + identity keys; everything else in their metadata
  # is theirs to keep. Idempotent: a correct file is left byte-identical.
  # Root reads the committed copy and hands its JSON over in the environment;
  # the rewrite itself runs AS the user.
  local admin_json
  admin_json="$(cat "$admin_meta")" || { log "WARN: cannot read $admin_meta"; return 0; }
  runuser -u "$user" -- env ADMIN_META="$admin_json" python3 - "$user_meta" <<'PYEOF' || { log "WARN: beads metadata rewrite failed for $user"; return 0; }
import json, os, sys
target = sys.argv[1]
a = json.loads(os.environ["ADMIN_META"])
t = json.load(open(target))
keys = ("dolt_mode", "dolt_server_host", "dolt_server_port",
        "dolt_server_user", "dolt_database", "project_id")
before = {k: t.get(k) for k in keys}
for k in keys:
    if k in a:
        t[k] = a[k]
if {k: t.get(k) for k in keys} != before:
    json.dump(t, open(target, "w"), indent=2)
    print("changed")
PYEOF
  runuser -u "$user" -- chmod 700 "$dir/.beads" 2>/dev/null || true
  # bd refuses to write without a role. contributor, not maintainer: a
  # non-admin should not be closing other people's issues by default.
  runuser -u "$user" -- sh -c 'git -C "$1" config beads.role >/dev/null 2>&1 || git -C "$1" config beads.role contributor' _ "$dir" 2>/dev/null || true
  log "beads pointed at the shared Dolt server -> $user:$dir"
}

# wizard's ~/code/.beads holds the four files bd reads in the admin workspace:
# metadata.json (the shared Dolt server and project identity), config.yaml,
# and the .gitignore and README.md bd init wrote (kept here as `gitignore`, so
# it does not act as a .gitignore inside this repo). Each is written as wizard
# from $BEADS_SRC when it differs, so a rebuilt box gets them back and an
# unchanged one is left byte-identical. Runtime files (dolt/, backup/, the
# credential key, logs) are bd's own and never touched. Best-effort: returns 0.
install_admin_beads() {
  local home="$1" dir f dst
  dir="$home/code/.beads"
  [[ -L "$dir" ]] && { log "WARN: $dir is a symlink -> wizard's beads files skipped"; return 0; }
  for f in metadata.json config.yaml gitignore README.md; do
    dst="$f"; [[ "$f" == gitignore ]] && dst=.gitignore
    [[ -s "$BEADS_SRC/$f" ]] || continue
    cmp -s "$BEADS_SRC/$f" "$dir/$dst" 2>/dev/null && continue
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] beads $dst -> wizard:$dir"; continue; fi
    [[ -d "$dir" ]] || mkdir_as wizard 0700 "$dir" || { log "WARN: could not create $dir"; return 0; }
    if write_as wizard 0640 "$dir/$dst" < "$BEADS_SRC/$f"; then log "beads $dst -> wizard (source changed)"
    else log "WARN: could not write $dir/$dst"; fi
  done
  return 0
}

# Per-user browser-bridge CLI token -> ~/.config/browser-bridge/token, 0600.
#
# Every one of the 30 `homelab browser bridge` commands reads that file before
# it touches the network, so without it the whole verb exits 2 with "no
# browser-bridge token at ...". Nothing wrote it: the server's only minting
# route was POST /v1/admin/tokens, which sits behind Authentik forward-auth,
# and the outpost answers a request with no SSO cookie with a 302 to a login
# page. A script on this box has no cookie and cannot get one, so the only way
# to mint a token was a human hand-crafting a curl out of their own browser
# session.
#
# POST /v1/provision/tokens is the machine half. One bearer, from Vault, on
# the router that runs no forward-auth.
#
# The minted token is written BACK to Vault under
# secret/browser-bridge/tokens, keyed by OS user, because the server returns
# it once and never again: without that copy a rebuilt devvm would mint a
# second token per user and leave the first live in Redis forever.
#
# Best-effort throughout. browser-bridge is one service among many and a
# server that is down, unreachable or not yet deployed must not stop the
# daily reconcile.
install_browser_bridge_token() {
  local user="$1" home dir dst authentik_user
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  dir="$home/.config/browser-bridge"
  dst="$dir/token"

  # Already provisioned. The file is the contract; nothing re-mints over it.
  [[ -s "$dst" ]] && return 0

  authentik_user="$2"
  [[ -n "$authentik_user" && "$authentik_user" != "-" ]] || {
    log "WARN: no authentik_user for $user -> skip browser-bridge token"; return 0; }

  if [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry-run] mint + install browser-bridge CLI token -> $dst"
    return 0
  fi

  local token=""
  # 1) A token this box (or its predecessor) already minted for this user.
  token="$(vault_admin kv get -field="$user" secret/browser-bridge/tokens 2>/dev/null || true)"

  # 2) Otherwise mint one, and keep the copy.
  if [[ -z "$token" ]]; then
    local provision_token
    provision_token="$(vault_admin kv get -field=provision_token secret/browser-bridge 2>/dev/null || true)"
    [[ -n "$provision_token" ]] || {
      log "WARN: secret/browser-bridge has no provision_token -> no browser-bridge token for $user"; return 0; }

    local body
    body="$(curl -fsS --max-time 15 \
      -H "Authorization: Bearer $provision_token" \
      -H 'Content-Type: application/json' \
      -X POST "$BB_BASE_URL/v1/provision/tokens" \
      -d "$(jq -cn --arg o "$user" --arg a "$authentik_user" '{osUser:$o,authentikUser:$a}')" 2>/dev/null || true)"
    token="$(printf '%s' "$body" | jq -r '.token // empty' 2>/dev/null || true)"
    [[ -n "$token" ]] || {
      log "WARN: browser-bridge did not mint a token for $user (server down, or not deployed yet) -- retries next reconcile"
      return 0; }

    # patch, never put: the path is one secret holding every user's token.
    vault_admin kv patch "secret/browser-bridge/tokens" "$user=$token" >/dev/null 2>&1 \
      || vault_admin kv put "secret/browser-bridge/tokens" "$user=$token" >/dev/null 2>&1 \
      || log "WARN: minted a browser-bridge token for $user but could not store it in Vault"
  fi

  # write_as holds umask 077 for the whole write: the token must never exist
  # world-readable, not even for the instant before its mode is set.
  if mkdir_as "$user" 0700 "$dir" && printf '%s\n' "$token" | write_as "$user" 0600 "$dst"; then
    log "browser-bridge CLI token installed -> $user"
  else
    log "WARN: could not write the browser-bridge CLI token for $user"
  fi
  return 0  # best-effort tail must never return non-zero under set -euo pipefail
}

# The agent-tool keys of each user: MEMORY_API_KEY for homelab memory and
# PAGES_API_KEY for page publishing, each that user's entry in the map its
# service checks (secret/claude-memory and secret/pages-publish, api_keys).
# They live in ~/.config/agents/keys.env, mode 0600, which homelab reads
# itself, so Claude Code, Pi and Codex find them alike; claude-command-scope
# and agent-shell also export the file into the commands they run, for
# skills that check the variable (docs/plans/2026-12-19-agent-setup-simplify.md,
# P3). The file is one NAME=value per line.
#
# mint_api_key PATH USER: print USER's key from PATH#api_keys, minting one
# first when the map has none. Each service reads its map from an
# ExternalSecret (refreshInterval 1h; force a sync to skip the wait) and takes
# a new key once its pod restarts on the synced secret (claude-memory: about
# 80 s with Reloader, and every user's memory is down for it). What a user
# can read is decided by the service: for memory, their own memories and what
# is shared with them (claude-memory ADR-0008).
#
# The write is a check-and-set on the version just read, so a concurrent edit
# of the map is never overwritten; a lost race is retried once on a fresh read.
# A map that is not a JSON object is left alone. The key reaches jq and vault
# through the environment and stdin, never argv or the log. stdout carries the
# key and nothing else, since the caller captures it: every log line in here
# goes to stderr, where log() would otherwise print to stdout.
mint_api_key() {  # mint_api_key PATH USER
  local path="$1" user="$2" doc version keys key
  # The services refuse these ids (claude-memory api/auth.py), so a key for one would not work.
  [[ -n "$user" && "$user" != group:* && "$user" != *,* ]] || return 1
  for _ in 1 2; do
    doc="$(vault_admin kv get -format=json "$path" 2>/dev/null)" || return 1
    version="$(jq -r '.data.metadata.version // empty' <<< "$doc")"
    keys="$(jq -r '.data.data.api_keys // "{}"' <<< "$doc")"
    [[ "$version" =~ ^[0-9]+$ ]] || return 1
    jq -e 'type == "object"' <<< "$keys" >/dev/null 2>&1 || { log "WARN: $path api_keys is not a JSON object; no key minted for $user" >&2; return 1; }
    key="$(jq -r --arg u "$user" '.[$u] // empty | if type == "object" then .key else . end' <<< "$keys")"
    if [[ -n "$key" ]]; then printf '%s' "$key"; return 0; fi
    key="$(openssl rand -hex 32)" || return 1
    if KEY="$key" jq -c --arg u "$user" '. + {($u): env.KEY}' <<< "$keys" \
         | vault_admin kv patch -cas="$version" "$path" api_keys=- >/dev/null 2>&1; then
      log "minted a key for $user in $path; it works once the service's pod restarts on the synced secret" >&2
      printf '%s' "$key"
      return 0
    fi
  done
  log "WARN: could not mint a key for $user in $path (Vault refused the write twice)" >&2
  return 1
}
mint_memory_key() { mint_api_key secret/claude-memory "$1"; }  # mint_memory_key USER

# install_agent_keys USER: fill ~/.config/agents/keys.env and empty the old
# copies out of ~/.claude/settings.json's env block, which held the keys until
# 2026-12-19. In this order, all as the user, with no value in argv or the log:
#   1. copy each key settings.json has and keys.env lacks (MEMORY_API_KEY
#      from MEMORY_API_KEY or CLAUDE_MEMORY_API_KEY, MEMORY_API_URL likewise,
#      PAGES_API_KEY), write keys.env 0600 and read it back;
#   2. only when keys.env then holds every one of those values, and every
#      reader of the old copies reads keys.env (keys_env_readers_live), remove
#      the five names from settings.json; a value that differs keeps them all,
#      with a WARN, so no key is ever lost;
#   3. with an admin Vault token, fill a key still missing from Vault,
#      minting it when the map has none. The 04:30 run has no token, so
#      steps 1 and 2 never need one.
# A value already in keys.env is never replaced. Best-effort tail: returns 0.
AGENT_KEYS_PY='
import json, os, re, sys
home, strip, add = sys.argv[1], sys.argv[2] == "1", json.load(sys.stdin)
kpath = os.path.join(home, ".config", "agents", "keys.env")
spath = os.path.join(home, ".claude", "settings.json")
OLD = {"MEMORY_API_KEY": "MEMORY_API_KEY", "CLAUDE_MEMORY_API_KEY": "MEMORY_API_KEY",
       "MEMORY_API_URL": "MEMORY_API_URL", "CLAUDE_MEMORY_API_URL": "MEMORY_API_URL",
       "PAGES_API_KEY": "PAGES_API_KEY"}
NAME = re.compile(r"[A-Z_][A-Z0-9_]*")
def read_keys():
    if os.path.islink(kpath):
        sys.exit("keys.env is a symlink")
    try:
        lines = open(kpath, encoding="utf-8").read().splitlines()
    except FileNotFoundError:
        return [], {}
    vals = {}
    for line in lines:
        n, sep, v = line.strip().partition("=")
        if sep and NAME.fullmatch(n):
            vals[n] = v
    return lines, vals
lines, keys = read_keys()
settings, env = None, {}
if os.path.isfile(spath) and not os.path.islink(spath) and os.path.getsize(spath) > 0:
    settings = json.load(open(spath, encoding="utf-8"))
    if isinstance(settings, dict) and isinstance(settings.get("env"), dict):
        env = settings["env"]
want = {}
for old, new in OLD.items():
    v = env.get(old)
    if isinstance(v, str) and v and not keys.get(new) and new not in want:
        want[new] = v
for n, v in add.items():
    if NAME.fullmatch(n) and isinstance(v, str) and v and "\n" not in v and not keys.get(n):
        want.setdefault(n, v)
if want:
    os.makedirs(os.path.dirname(kpath), mode=0o700, exist_ok=True)
    if not lines:
        lines = ["# Agent-tool keys for homelab, written by t3-provision-users. Keep it 0600."]
    lines = [l for l in lines if l.strip().partition("=")[0] not in want] + [f"{n}={v}" for n, v in want.items()]
    tmp = kpath + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, kpath)
    lines, keys = read_keys()
    if any(keys.get(n) != v for n, v in want.items()):
        sys.exit("keys.env did not read back as written")
    print("added " + " ".join(want))
if os.path.exists(kpath) and os.stat(kpath).st_mode & 0o077:
    os.chmod(kpath, 0o600)
    print("chmod keys.env 600")
old = [n for n in OLD if n in env]
if old:
    short = [n for n in old if keys.get(OLD[n]) != env[n]]
    if short:
        print("keep " + " ".join(short))
    elif not strip:
        print("wait " + " ".join(old))
    else:
        for n in old:
            del env[n]
        mode = os.stat(spath).st_mode & 0o777
        tmp = spath + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(settings, fh, indent=2)
            fh.write("\n")
        os.chmod(tmp, mode & 0o700 or 0o600)
        os.replace(tmp, spath)
        print("stripped " + " ".join(old))
missing = [n for n in ("MEMORY_API_KEY", "PAGES_API_KEY") if not keys.get(n)]
if missing:
    print("missing " + " ".join(missing))
'

# agent_keys_step USER HOME STRIP < json: run AGENT_KEYS_PY as the user; prints its lines.
agent_keys_step() {
  runuser -u "$1" -- sh -c 'umask 077 && exec python3 -c "$1" "$2" "$3"' _ "$AGENT_KEYS_PY" "$2" "$3"
}

# keys_env_readers_live: 0 when everything that read the keys from
# settings.json reads ~/.config/agents/keys.env: the homelab binary (asked with
# an empty home, it names keys.env in its missing-key error, before any network
# call), claude-command-scope, agent-shell and auto-learn.py. The playbook
# installs all but homelab, and the 04:30 run can self-deploy this script before
# an admin applies the playbook; until then settings.json keeps its keys.
keys_env_readers_live() {
  local bin="${HOMELAB_BIN:-/usr/local/bin/homelab}" f out tmp
  for f in "${CLAUDE_COMMAND_SCOPE:-/usr/local/bin/claude-command-scope}" \
           "$AGENT_HOOKS_DIR/agent-shell" "$AGENT_HOOKS_DIR/auto-learn.py"; do
    grep -qF 'config/agents/keys.env' "$f" 2>/dev/null || return 1
  done
  [[ -x "$bin" ]] || return 1
  tmp="$(mktemp -d)" || return 1
  out="$(timeout 10 env -i HOME="$tmp" PATH=/usr/bin:/bin "$bin" memory recall probe 2>&1 </dev/null)"
  rm -rf "$tmp"
  [[ "$out" == *"config/agents/keys.env"* ]]
}

install_agent_keys() {  # install_agent_keys USER
  local user="$1" home out line missing="" add mem="" pages=""
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] agent keys -> $user (~/.config/agents/keys.env)"; return 0; fi
  [[ -L "$home/.config" || -L "$home/.config/agents" ]] && { log "WARN: $user's ~/.config/agents is a symlink -> agent keys skipped"; return 0; }
  # Steps 1 and 2: no Vault.
  local strip=0
  keys_env_readers_live && strip=1
  out="$(echo '{}' | agent_keys_step "$user" "$home" "$strip" 2>&1)" || { log "WARN: agent keys for $user: $(tail -n 1 <<<"$out")"; return 0; }
  while IFS= read -r line; do
    case "$line" in
      "added "*) log "agent keys -> $user:~/.config/agents/keys.env (${line#added })" ;;
      "stripped "*) log "agent keys moved out of $user:~/.claude/settings.json (${line#stripped })" ;;
      "keep "*) log "WARN: $user's settings.json and keys.env disagree on ${line#keep }; settings.json keeps its keys" ;;
      "wait "*) log "$user's settings.json keeps ${line#wait } until the playbook installs the keys.env readers" ;;
      "chmod "*) log "$user:~/.config/agents/keys.env was readable by others; made 0600" ;;
      "missing "*) missing="${line#missing }" ;;
    esac
  done <<<"$out"
  [[ -n "$missing" ]] || return 0
  # Step 3: Vault, admin token only.
  if ! vault_admin token lookup >/dev/null 2>&1; then
    for line in $missing; do log "WARN: $user has no $line — it comes on a run with the admin Vault token"; done
    return 0
  fi
  if [[ " $missing " == *" MEMORY_API_KEY "* ]]; then
    mem="$(vault_admin kv get -field=api_keys secret/claude-memory 2>/dev/null | jq -r --arg u "$user" '.[$u] // empty | if type == "object" then .key else . end' 2>/dev/null)" || mem=""
    [[ -n "$mem" ]] || mem="$(mint_api_key secret/claude-memory "$user")" || mem=""
  fi
  if [[ " $missing " == *" PAGES_API_KEY "* ]]; then
    pages="$(vault_admin kv get -field=api_keys secret/pages-publish 2>/dev/null | jq -r --arg u "$user" '.[$u] // empty' 2>/dev/null)" || pages=""
    [[ -n "$pages" ]] || pages="$(mint_api_key secret/pages-publish "$user")" || pages=""
  fi
  add="$(jq -cn --arg m "$mem" --arg p "$pages" '(if $m != "" then {MEMORY_API_KEY: $m} else {} end) + (if $p != "" then {PAGES_API_KEY: $p} else {} end)')"
  [[ "$add" != "{}" ]] || return 0
  out="$(printf '%s' "$add" | agent_keys_step "$user" "$home" 0 2>&1)" || { log "WARN: agent keys for $user: $(tail -n 1 <<<"$out")"; return 0; }
  while IFS= read -r line; do
    case "$line" in "added "*) log "agent keys from Vault -> $user:~/.config/agents/keys.env (${line#added })" ;; esac
  done <<<"$out"
  return 0
}

# Per-user homelab-memory setup. The memory hooks run machine-wide from
# agent-hooks/hooks.json, which the playbook installs. This step writes the
# per-user MEMORY_API_KEY and PAGES_API_KEY to ~/.config/agents/keys.env
# (install_agent_keys). The one-line forwarders that replaced each user's old hook
# copies in ~/.claude/hooks on 2026-12-18 stay: a Claude session started
# before then still calls them, and each exits 0 when its target is gone.
# Never clobbers `env` or the user's own hooks.
install_memory() {
  local user="$1" home
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  local settings="$home/.claude/settings.json"

  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] memory: agent API keys -> $user"; return 0; fi

  [[ -f "$settings" ]] && runuser -u "$user" -- chmod 600 "$settings" || true

  # The agent-tool keys: keys.env, moved out of settings.json, filled from
  # Vault on a run with the admin token (install_agent_keys).
  install_agent_keys "$user"
  return 0  # best-effort tail must never return non-zero, else set -euo pipefail aborts the whole reconcile
}

# fetch_user_agents <os_user> <owner/name>: refresh $AGENTS_SRC_DIR/<os_user>.md
# from AGENTS.md on master of that Forgejo repo, the user's own private one.
#
# The fetch lands in one bare repository per user under $AGENTS_FETCH_DIR, a
# directory owned by $agents_owner (resolve_agents_owner: the admin infra
# checkout's owner, wizard) and closed to everyone else. Every git command runs
# as that owner, like step 0a's fetch, so it authenticates with that owner's
# Forgejo credential (viktor, a collaborator on each user's repo) and root
# never runs git in a repository it does not own. Root only writes what `git
# show` prints, into a 0700 directory. Only committed master is read; no
# working tree is involved. A fetch repository owned by anyone else is a cache
# from an earlier run with another owner, and is made again.
#
# Fail safe: a failed fetch, or a master with no AGENTS.md, keeps the last good
# copy, so the user keeps the instructions they already have, and says so in
# the journal. Best-effort tail: must return 0.
fetch_user_agents() {
  local user="$1" repo="$2" mirror dest sha owner="${agents_owner:-$clone_owner}" had
  mirror="$AGENTS_FETCH_DIR/$user.git"; dest="$AGENTS_SRC_DIR/$user.md"
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] fetch agent instructions for $user from $repo master"; return 0; fi
  install -d -m 0700 "$AGENTS_SRC_DIR"   # root only: one user's file is not another's to read
  install -d -m 0700 -o "$owner" "$AGENTS_FETCH_DIR" || { log "WARN: cannot create $AGENTS_FETCH_DIR -> agent instructions for $user unchanged"; return 0; }
  # Drill 5: the first-boot run, from root's /opt clone, made this as root,
  # and every daily fetch after it, as wizard, failed on FETCH_HEAD.
  if [[ -d "$mirror" ]] && had="$(stat -c %U "$mirror" 2>/dev/null)" && [[ "$had" != "$owner" ]]; then
    rm -rf "$mirror" && log "agent instructions fetch for $user was owned by $had, not $owner -> made again"
  fi
  if [[ ! -d "$mirror" ]] && ! runuser -u "$owner" -- git init --quiet --bare "$mirror" >/dev/null 2>&1; then
    log "WARN: cannot create $mirror -> agent instructions for $user unchanged"; return 0
  fi
  if ! runuser -u "$owner" -- env GIT_TERMINAL_PROMPT=0 git --git-dir="$mirror" \
       fetch --quiet --no-tags "$FORGEJO_BASE/$repo.git" +refs/heads/master:refs/heads/master 2>/dev/null; then
    log "WARN: fetch of $repo failed -> agent instructions for $user unchanged"; return 0
  fi
  sha="$(runuser -u "$owner" -- git --git-dir="$mirror" rev-parse --short master 2>/dev/null)"
  if runuser -u "$owner" -- git --git-dir="$mirror" show master:AGENTS.md > "$dest.tmp" 2>/dev/null \
     && [[ -s "$dest.tmp" ]]; then
    mv -f "$dest.tmp" "$dest"
    log "agent instructions for $user: $repo master ($sha)"
  else
    rm -f "$dest.tmp"
    log "WARN: no AGENTS.md on $repo master -> agent instructions for $user unchanged"
  fi
  return 0
}

# prune_user_agents <managed os_users, one per line>: a user whose roster row
# no longer names an agents_repo stops being managed. Their home keeps the last
# file it received and nothing overwrites it afterwards; the cached copy and the
# fetch are dropped here.
prune_user_agents() {
  local f u
  for f in "$AGENTS_SRC_DIR"/*.md "$AGENTS_FETCH_DIR"/*.git; do
    [[ -e "$f" ]] || continue
    u="$(basename "$f")"; u="${u%.md}"; u="${u%.git}"
    grep -qxF -- "$u" <<<"$1" && continue
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] drop $f ($u has no agents_repo)"; continue; fi
    rm -rf "$f" && log "agent instructions no longer managed for $u -> dropped $f"
  done
  return 0
}

# Each user's own agent instructions -> ~/.agents/AGENTS.md, linked from both
# harnesses: ~/.claude/CLAUDE.md (Claude Code) and ~/.codex/AGENTS.md (Codex).
# Replaced install_shared_rules on 2026-09-22, when one shared set copied into
# every home gave way to one file per person. Only users whose roster row names
# an agents_repo are touched (fetch_user_agents below); wizard's comes from his
# dotfiles and is left alone. The file is installed byte for byte as it is on
# that repo's master.
#
# Every write into the home runs AS THE USER (runuser), never as root, so a
# symlink the user planted cannot turn this into a root write elsewhere: the
# /etc/skel case found 2026-09-22 was exactly that, `install -d -o <user>`
# following a link into another user's home.
#
# A user's lasting rules go in their agents repo. Until 2026-12-22 this also
# created ~/.claude/rules/99-personal.md, whose text invited agents to keep
# rules there; emo's grew to 11 KB outside his repo. An existing one is left alone.
# Best-effort tail: must return 0 or set -euo pipefail aborts the whole reconcile.
install_user_agents() {
  local user="$1" home src hub f
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  src="$AGENTS_SRC_DIR/$user.md"
  [[ -s "$src" ]] || return 0
  hub="$home/.agents/AGENTS.md"
  for f in "$home/.agents" "$home/.claude" "$home/.claude/rules"; do
    # A link here would aim every write below somewhere else (the /etc/skel
    # links pointed .claude/rules into the admin's home). Refuse rather than follow.
    [[ -L "$f" ]] && { log "WARN: $f is a symlink -> agent instructions for $user skipped"; return 0; }
  done
  if [[ "$DRY_RUN" == 1 ]]; then
    cmp -s "$src" "$hub" 2>/dev/null || echo "[dry-run] agent instructions -> $user"
    return 0
  fi
  runuser -u "$user" -- mkdir -p "$home/.agents" "$home/.claude/rules" || return 0
  if ! cmp -s "$src" "$hub" 2>/dev/null; then
    # root opens the source (its directory is 0700), the user writes the file,
    # and the rename makes a session starting mid-copy see the old or new text.
    # Read-only for the user, so an agent editing it fails loudly instead of
    # having its edit reverted within the hour. The place to change it is the
    # user's own clone of their agents_repo (~/code/agents for emo).
    if runuser -u "$user" -- sh -c 'cat > "$1.tmp" && chmod 0444 "$1.tmp" && mv -f "$1.tmp" "$1"' _ "$hub" < "$src"; then
      log "agent instructions -> $user (source changed)"
    else
      log "WARN: could not write $hub"; return 0
    fi
  fi
  link_agents_file "$user" "$home/.claude/CLAUDE.md"
  [[ -d "$home/.codex" ]] && link_agents_file "$user" "$home/.codex/AGENTS.md"

  return 0
}

# link_agents_file <user> <path> [target]: make <path> a symlink to <target>, as
# the user. The default, ../.agents/AGENTS.md, suits a file one directory below
# the home (~/.claude/CLAUDE.md, ~/.codex/AGENTS.md); pi's ~/.pi/agent/AGENTS.md
# sits one deeper and passes ../../.agents/AGENTS.md. A regular file there is
# the old hand-edited CLAUDE.md or the old Codex mirror, whose content now lives
# in the user's agents_repo, or one the user wrote for pi before the link existed. Either
# way it is kept beside the link as <path>.pre-agents-md.
link_agents_file() {
  local user="$1" path="$2" want="${3:-../.agents/AGENTS.md}"
  [[ -L "$path" && "$(readlink "$path")" == "$want" ]] && return 0
  if [[ -e "$path" && ! -L "$path" ]]; then
    runuser -u "$user" -- mv -f "$path" "$path.pre-agents-md" || { log "WARN: could not move $path aside"; return 0; }
  fi
  if runuser -u "$user" -- ln -sfn "$want" "$path"; then log "linked $path -> $want"
  else log "WARN: could not link $path for $user"; fi
  return 0
}

# Pi, the third harness in terminal-lobby since 2026-09-25, reads each user's
# files from ~/.pi/agent. Two links go there, both made as the user:
#
#   extensions/terminal-lobby.js -> $PI_EXTENSION, for every roster user. It
#     reports pi's state to the lobby and appends /etc/pi/org-policy.md to
#     pi's system prompt. Pi skips a dangling link without a word, so the link
#     is made even before the terminal-lobby package has installed the file.
#   AGENTS.md -> ../../.agents/AGENTS.md, for users whose instructions
#     install_user_agents manages, decided by the same test it uses. wizard's
#     comes from his dotfiles instead.
#
# A file a user put in the extension's place is theirs, and so is a link
# pointing outside the terminal-lobby package directory, such as one into a
# checkout they are working on. The one link this replaces is ours: a link into
# that directory that points somewhere other than the current file. The
# AGENTS.md link goes through link_agents_file, like the Claude Code and Codex
# links.
#
# Directories this creates are 0700, because pi keeps its sign-in and session
# transcripts under ~/.pi and would otherwise create it with the umask of
# whatever runs first. Existing directories keep their mode.
# Best-effort tail: must return 0 or set -euo pipefail aborts the whole reconcile.
install_pi_links() {
  local user="$1" home pi ext cur action f
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  pi="$home/.pi/agent"; ext="$pi/extensions/terminal-lobby.js"
  for f in "$home/.pi" "$pi" "$pi/extensions"; do
    # Same refusal as install_user_agents: a link here would aim the writes
    # below somewhere else.
    [[ -L "$f" ]] && { log "WARN: $f is a symlink -> pi links for $user skipped"; return 0; }
  done
  if [[ -L "$ext" ]]; then
    cur="$(readlink "$ext")"
    if [[ "$cur" == "$PI_EXTENSION" ]]; then action=current
    elif [[ "$cur" == "${PI_EXTENSION%/*}/"* ]]; then action=repoint
    else action=theirs; fi
  elif [[ -e "$ext" ]]; then action=theirs
  else action=create; fi
  if [[ "$DRY_RUN" == 1 ]]; then
    case "$action" in
      create|repoint) echo "[dry-run] pi extension link ($action) -> $user:$ext" ;;
      theirs) echo "[dry-run] pi extension: $user:$ext is theirs, left alone" ;;
    esac
    if [[ -s "$AGENTS_SRC_DIR/$user.md" ]] \
       && ! [[ -L "$pi/AGENTS.md" && "$(readlink "$pi/AGENTS.md")" == ../../.agents/AGENTS.md ]]; then
      echo "[dry-run] pi AGENTS.md link -> $user:$pi/AGENTS.md"
    fi
    return 0
  fi
  runuser -u "$user" -- sh -c 'umask 077 && mkdir -p "$1"' _ "$pi/extensions" \
    || { log "WARN: could not create $pi/extensions for $user"; return 0; }
  case "$action" in
    create|repoint)
      if runuser -u "$user" -- ln -sfn "$PI_EXTENSION" "$ext"; then log "linked $ext -> $PI_EXTENSION"
      else log "WARN: could not link $ext for $user"; fi ;;
    theirs) log "pi extension: $ext is $user's own, left alone" ;;
  esac
  if [[ -s "$AGENTS_SRC_DIR/$user.md" ]]; then
    link_agents_file "$user" "$pi/AGENTS.md" ../../.agents/AGENTS.md
  fi
  return 0
}

# link_claude_skills <user>: one skills folder for every harness. Pi and Codex
# read ~/.agents/skills themselves; Claude Code reads only ~/.claude/skills, so
# each skill there gets a link ~/.claude/skills/<name> -> ../../.agents/skills/<name>.
#
#   A real skill folder found only in ~/.claude/skills (emo's own, Ivan's
#     upstream set from before the updater installed for both agents, or a
#     lobby install) moves into ~/.agents/skills and is linked back. When
#     ~/.agents/skills already has that name, both stay and the clash is
#     logged: nothing is overwritten or deleted.
#   A link of ours (../../.agents/skills/<name>) whose skill is gone is
#     dropped; any other link or file is the user's and stays.
#
# Every write runs as the user, and a symlinked ~/.agents, ~/.agents/skills,
# ~/.claude or ~/.claude/skills stops it, as in install_user_agents. A user with
# no ~/.claude has no Claude Code yet and is skipped. Plan P5,
# docs/plans/2026-12-19-agent-setup-simplify.md.
# Best-effort tail: must return 0 or set -euo pipefail aborts the whole reconcile.
link_claude_skills() {
  local user="$1" home ag cl f path name
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home/.claude" ]] || return 0
  ag="$home/.agents/skills"; cl="$home/.claude/skills"
  for f in "$home/.agents" "$ag" "$home/.claude" "$cl"; do
    [[ -L "$f" ]] && { log "WARN: $f is a symlink -> skill links for $user skipped"; return 0; }
  done
  for path in "$cl"/*; do
    name="${path##*/}"
    [[ -d "$path" && ! -L "$path" && -f "$path/SKILL.md" ]] || continue
    if [[ -e "$ag/$name" || -L "$ag/$name" ]]; then
      log "WARN: $name is in both ~/.claude/skills and ~/.agents/skills for $user; both kept, Pi and Codex read the second"
      continue
    fi
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] move ~/.claude/skills/$name to ~/.agents/skills for $user"; continue; fi
    if runuser -u "$user" -- mkdir -p "$ag" && runuser -u "$user" -- mv -T "$path" "$ag/$name"; then
      log "moved ~/.claude/skills/$name to ~/.agents/skills for $user"
    else
      log "WARN: could not move ~/.claude/skills/$name for $user"
    fi
  done
  for path in "$ag"/*; do
    name="${path##*/}"
    [[ -f "$path/SKILL.md" ]] || continue
    [[ -e "$cl/$name" || -L "$cl/$name" ]] && continue
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] link ~/.claude/skills/$name for $user"; continue; fi
    if runuser -u "$user" -- mkdir -p "$cl" && runuser -u "$user" -- ln -s "../../.agents/skills/$name" "$cl/$name"; then
      log "linked ~/.claude/skills/$name for $user"
    else
      log "WARN: could not link ~/.claude/skills/$name for $user"
    fi
  done
  for path in "$cl"/*; do
    name="${path##*/}"
    [[ -L "$path" && ! -e "$path" && "$(readlink "$path")" == "../../.agents/skills/$name" ]] || continue
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] drop ~/.claude/skills/$name for $user"; continue; fi
    runuser -u "$user" -- rm -f "$path" && log "dropped ~/.claude/skills/$name for $user (its skill is gone)"
  done
  return 0
}

# Pi's starting model, the same one Claude Code starts every user on: Opus 5.5
# at medium effort, which pi calls anthropic/claude-opus-5-5 at thinking level
# medium. Asked for 2026-09-26 at high; medium since 2026-12-27 (Viktor), with
# Claude Code and T3, because the effort eval found medium as good as high at
# about two thirds of the cost. Pi's own default for Anthropic is
# claude-opus-4-8 at medium.
#
# Pi has no machine-wide settings file, only ~/.pi/agent/settings.json and a
# project's .pi/settings.json, so this writes the user's file. IF-ABSENT: pi writes these keys itself when someone saves a
# choice (a /model pick it persists, a thinking level they set), and that choice
# is theirs. The model and its provider are one choice, written together or not
# at all, so a user's own defaultModel is never paired with our provider.
#
# Runs after install_pi_links, which creates ~/.pi/agent at 0700.
# Best-effort tail: must return 0 or set -euo pipefail aborts the whole reconcile.
install_pi_defaults() {
  local user="$1" home pi added
  home="$(getent passwd "$user" | cut -d: -f6)"
  pi="$home/.pi/agent"
  [[ -n "$home" && -d "$pi" && ! -L "$home/.pi" && ! -L "$pi" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] pi defaults (opus 5.5, medium) -> $user"; return 0; fi

  added="$(runuser -u "$user" -- sh -c 'umask 077 && exec python3 - "$1"' _ "$pi/settings.json" <<'PYEOF'
import json, os, sys

path = sys.argv[1]
if os.path.islink(path):
    sys.exit(0)
if os.path.exists(path) and os.path.getsize(path) > 0:
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (json.JSONDecodeError, OSError) as e:
        print(f"ERROR: cannot read {path}: {e}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict):
        sys.exit(0)
else:
    data = {}

added = []
if "defaultModel" not in data and "defaultProvider" not in data:
    data["defaultProvider"] = "anthropic"
    data["defaultModel"] = "claude-opus-5-5"
    added.append("defaultModel")
if "defaultThinkingLevel" not in data:
    data["defaultThinkingLevel"] = "medium"
    added.append("defaultThinkingLevel")
if added:
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
    print(" ".join(added))
PYEOF
  )" || { log "WARN: pi defaults failed for $user (retries next reconcile)"; return 0; }

  [[ -n "$added" ]] && log "pi default set -> $user ($added)"
  return 0
}

# install_t3_defaults <user>: the machine's T3 baseline in the user's
# ~/.t3/userdata/settings.json, so every T3 server on this box starts the same
# way (Viktor, 2026-12-23). T3 has no machine-wide settings file and watches
# this one, applying a change live.
#   - Labs: thread groups and guest sharing on (both off in T3 by default).
#   - New threads start on Opus 5.5 at medium effort, as Claude Code does.
#   - Pi offered as a provider. Codex is left out: it runs on one shared
#     account with a budget (`homelab codex budget`).
# IF-ABSENT, per key: a value the user set in T3's Settings is theirs and stays,
# so a later change here reaches only users who never set that key. The model
# selection and the Pi provider are each one choice, written whole or not at all.
# Runs before the user's T3 first starts, so a new server starts with the baseline.
# Best-effort: must return 0 or set -euo pipefail aborts the whole reconcile.
install_t3_defaults() {
  local user="$1" home dir added
  home="$(getent passwd "$user" | cut -d: -f6)"
  dir="$home/.t3/userdata"
  [[ -n "$home" && ! -L "$home/.t3" && ! -L "$dir" ]] || return 0
  # A T3 data volume listed in fstab but not mounted: writing would leave a file
  # under the mount point (docs/runbooks/devvm-t3-data.md).
  if findmnt --fstab -n "$dir" >/dev/null 2>&1 && ! mountpoint -q "$dir"; then return 0; fi
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] t3 defaults -> $user"; return 0; fi

  added="$(runuser -u "$user" -- sh -c 'umask 077 && mkdir -p "$1" && exec python3 - "$1/settings.json"' _ "$dir" <<'PYEOF'
import json, os, sys

path = sys.argv[1]
if os.path.islink(path):
    sys.exit(0)
if os.path.exists(path) and os.path.getsize(path) > 0:
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (json.JSONDecodeError, OSError) as e:
        print(f"ERROR: cannot read {path}: {e}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict):
        sys.exit(0)
else:
    data = {}

added = []
for key in ("threadGroupsEnabled", "guestSharingEnabled"):
    if key not in data:
        data[key] = True
        added.append(key)
if "defaultModelSelection" not in data:
    data["defaultModelSelection"] = {
        "instanceId": "claudeAgent",
        "model": "claude-opus-5-5",
        "options": [{"id": "effort", "value": "medium"}],
    }
    added.append("defaultModelSelection")
instances = data.get("providerInstances")
if instances is None:
    instances = data["providerInstances"] = {}
if isinstance(instances, dict) and "pi" not in instances:
    instances["pi"] = {"driver": "pi", "enabled": True, "config": {"binaryPath": "/usr/bin/pi"}}
    added.append("providerInstances.pi")
if added:
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
    print(" ".join(added))
PYEOF
  )" || { log "WARN: t3 defaults failed for $user (retries next reconcile)"; return 0; }

  [[ -n "$added" ]] && log "t3 defaults set -> $user ($added)"
  return 0
}

# install_pi_packages <user>: each package in PI_SHARED_PACKAGES that the
# user's ~/.pi/agent/settings.json does not list (as a string or as an object's
# source) is installed with `pi install`, run as the user in the user's home,
# which also adds it to that file. A package already listed is left alone, so a
# user's own filter on it stands. Pi itself installs a listed package that is
# missing on disk at its next start.
# Best-effort tail: must return 0 or set -euo pipefail aborts the whole reconcile.
install_pi_packages() {
  local user="$1" home pi src f
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" && -x "$PI_BIN" ]] || return 0
  pi="$home/.pi/agent"
  for f in "$home/.pi" "$pi" "$pi/settings.json"; do
    [[ -L "$f" ]] && { log "WARN: $f is a symlink -> pi packages for $user skipped"; return 0; }
  done
  for src in "${PI_SHARED_PACKAGES[@]}"; do
    jq -e --arg s "$src" '(.packages // []) | map(if type == "object" then .source else . end) | index($s) != null' \
      "$pi/settings.json" >/dev/null 2>&1 && continue
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] pi install $src for $user"; continue; fi
    if runuser -u "$user" -- env HOME="$home" timeout 300 "$PI_BIN" install "$src" >/dev/null 2>&1; then
      log "pi package $src installed for $user"
    else
      log "WARN: pi install $src failed for $user"
    fi
  done
  return 0
}

# The shared agent hooks in Pi, for every roster user. Runs after
# install_pi_links, which creates ~/.pi/agent/extensions at 0700.
#
#   extensions/agent-hooks.js -> $AGENT_HOOKS_DIR/pi-extension.js. It runs the
#     hooks.json hooks assigned to Pi's extension (the fixer reminder, presence
#     heartbeat and release, auto-learn). Same rule as terminal-lobby's link: a
#     link into $AGENT_HOOKS_DIR is ours and is repointed; any other link, or a
#     file, is the user's and is left alone.
#   "shellPath": "$AGENT_HOOKS_DIR/agent-shell" in ~/.pi/agent/settings.json.
#     Every Pi shell command then passes scan-guard and rm-guard and runs in
#     its own 6G scope, Pi subagents and runs without extensions included,
#     since they read the same settings. Enforced every run like a managed
#     setting, and logged when changed, but only once agent-shell is
#     installed: a shellPath naming a missing file would stop every command.
#   $AGENT_HOOKS_DIR/pi-subagent-extension.js in the same file's
#     subagents.defaultSubagentOnlyExtensions (pi-subagents' setting). A
#     foreground child runs inside the parent Pi and loads none of its
#     extensions, so without it a GPT child of a Claude parent would run on the
#     shared Codex account ungated (pi-extension.js header). Added when absent,
#     to a list of the user's own too; never removed, and only once the file is
#     installed: a missing path would fail every child launch.
# Best-effort tail: must return 0 or set -euo pipefail aborts the whole reconcile.
install_pi_agent_hooks() {
  local user="$1" home pi ext target cur action f shell="$AGENT_HOOKS_DIR/agent-shell" changes line
  local subagent_ext="$AGENT_HOOKS_DIR/pi-subagent-extension.js" want_shell="" want_subagent=""
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  pi="$home/.pi/agent"; ext="$pi/extensions/agent-hooks.js"; target="$AGENT_HOOKS_DIR/pi-extension.js"
  for f in "$home/.pi" "$pi" "$pi/extensions"; do
    [[ -L "$f" ]] && { log "WARN: $f is a symlink -> pi agent hooks for $user skipped"; return 0; }
  done
  if [[ -L "$ext" ]]; then
    cur="$(readlink "$ext")"
    if [[ "$cur" == "$target" ]]; then action=current
    elif [[ "$cur" == "$AGENT_HOOKS_DIR/"* ]]; then action=repoint
    else action=theirs; fi
  elif [[ -e "$ext" ]]; then action=theirs
  else action=create; fi
  if [[ "$DRY_RUN" == 1 ]]; then
    case "$action" in
      create|repoint) echo "[dry-run] pi agent-hooks extension link ($action) -> $user:$ext" ;;
    esac
    [[ -x "$shell" && "$(jq -r '.shellPath // empty' "$pi/settings.json" 2>/dev/null)" != "$shell" ]] \
      && echo "[dry-run] pi shellPath -> $shell for $user"
    [[ -f "$subagent_ext" ]] && ! jq -e --arg p "$subagent_ext" \
      '.subagents.defaultSubagentOnlyExtensions // [] | index($p)' "$pi/settings.json" >/dev/null 2>&1 \
      && echo "[dry-run] pi subagents.defaultSubagentOnlyExtensions += $subagent_ext for $user"
    return 0
  fi
  runuser -u "$user" -- sh -c 'umask 077 && mkdir -p "$1"' _ "$pi/extensions" \
    || { log "WARN: could not create $pi/extensions for $user"; return 0; }
  case "$action" in
    create|repoint)
      if runuser -u "$user" -- ln -sfn "$target" "$ext"; then log "linked $ext -> $target"
      else log "WARN: could not link $ext for $user"; fi ;;
  esac
  [[ -x "$shell" ]] && want_shell="$shell"
  [[ -f "$subagent_ext" ]] && want_subagent="$subagent_ext"
  if [[ -n "$want_shell$want_subagent" ]]; then
    changes="$(runuser -u "$user" -- sh -c 'umask 077 && exec python3 - "$1" "$2" "$3"' _ "$pi/settings.json" \
      "$want_shell" "$want_subagent" <<'PYEOF'
import json, os, sys

path, want_shell, want_subagent = sys.argv[1:4]
if os.path.islink(path):
    sys.exit(0)
data = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (json.JSONDecodeError, OSError) as e:
        print(f"ERROR: cannot read {path}: {e}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict):
        sys.exit(0)
changes = []
if want_shell and data.get("shellPath") != want_shell:
    was = data.get("shellPath")
    data["shellPath"] = want_shell
    changes.append(f"shellPath {was if isinstance(was, str) and was else 'unset'}")
if want_subagent:
    subagents = data.get("subagents")
    if subagents is None:
        subagents = data["subagents"] = {}
    if isinstance(subagents, dict):
        current = subagents.get("defaultSubagentOnlyExtensions")
        if current is None:
            current = subagents["defaultSubagentOnlyExtensions"] = []
        if isinstance(current, list) and want_subagent not in current:
            current.append(want_subagent)
            changes.append("subagents")
if changes:
    mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o600
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, path)
print("\n".join(changes))
PYEOF
    )" || { log "WARN: could not update the pi settings for $user (retries next reconcile)"; changes=""; }
    while IFS= read -r line; do
      case "$line" in
        "shellPath "*) log "pi shellPath -> $shell for $user (was ${line#shellPath })" ;;
        subagents) log "pi subagents.defaultSubagentOnlyExtensions += $subagent_ext for $user" ;;
      esac
    done <<<"$changes"
  fi
  return 0
}

# Each user's MCP server list: ~/.agents/mcp.json is the source, and
# ~/.claude.json, the [mcp_servers.*] tables of ~/.codex/config.toml and the
# ~/.pi/agent/mcp.json symlink are copies made by
# $AGENT_HOOKS_DIR/mcp_sync.py, which also imports a server added in a harness
# and adds the mcp-policy.json defaults once (docs/architecture/multi-tenancy.md).
# Run here, as the user with an emptied environment (no admin VAULT_TOKEN
# reaches it), on every change of the source by the agent-mcp-sync@USER.path
# unit enabled below, and hourly by the agent-mcp-sync@USER.timer enabled with
# it, which picks up a server added through `claude mcp add` or `codex mcp add`. It waits for the session-store
# restore (step 4a), whose --skip-old-files would otherwise keep a
# ~/.claude.json written before it and drop the store's copy, and runs after
# fill_mcp_secrets (4a2), so the secrets it puts back are imported.
# A home step 4a rebuilt from the store (its marker says "restored", not
# "already ingesting") holds those files without their MCP secrets until an
# admin pass fills them (the 4a2 marker). The sync waits for that, path unit
# included: run before it, it would import the stripped entries into
# ~/.agents/mcp.json, and the sync after the fill would then write them back
# over the filled secrets, which the once-only fill never restores again.
# Best-effort tail: must return 0.
sync_user_mcp() {
  local user="$1" home out rc=0 sync="$AGENT_HOOKS_DIR/mcp_sync.py" line restored_how=""
  local unit="${AGENT_MCP_SYNC_UNIT:-/etc/systemd/system/agent-mcp-sync@.path}"
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" && -f "$sync" ]] || return 0
  agent_state_restored "$user" || return 0
  { [[ -f "$CLAUDE_SESSIONS_RESTORED_DIR/$user" ]] && read -r restored_how _ < "$CLAUDE_SESSIONS_RESTORED_DIR/$user"; } || true
  if [[ "$restored_how" == restored && ! -e "$CLAUDE_SESSIONS_MCP_FILLED_DIR/$user" ]]; then
    log "$user: MCP sync waits for an admin pass to fill the MCP secrets of the restored ~/.claude.json and config.toml"
    return 0
  fi
  local args=(--home "$home")
  [[ "$DRY_RUN" == 1 ]] && args+=(--dry-run)
  out="$(cd "$home" && timeout 600 runuser -u "$user" -- env -i HOME="$home" USER="$user" LOGNAME="$user" \
    PATH="$home/.local/bin:/usr/local/bin:/usr/bin:/bin" LANG=C.UTF-8 python3 "$sync" "${args[@]}" 2>&1)" || rc=$?
  while IFS= read -r line; do [[ -n "$line" ]] && log "$user: mcp: $line"; done <<<"$out"
  (( rc == 0 )) || log "WARN: MCP sync failed for $user (rc=$rc; retries next run)"
  [[ -f "$unit" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] enable agent-mcp-sync@$user.path and .timer"; return 0; fi
  systemctl enable --now "agent-mcp-sync@$user.path" >/dev/null 2>&1 \
    || log "WARN: could not enable agent-mcp-sync@$user.path"
  [[ -f "${unit%.path}.timer" ]] || return 0
  systemctl enable --now "agent-mcp-sync@$user.timer" >/dev/null 2>&1 \
    || log "WARN: could not enable agent-mcp-sync@$user.timer"
  return 0
}

# install_agent_pool USER true|false (specs/003-agent-pool, key.delivery and
# switch.per-user; docs/architecture/agent-pool.md). On: the user's Client key
# goes to ~/.config/agent-pool/client-key (0600), read from Vault
# secret/agent-pool#client_key_<user> only when the file is missing and the
# run has an admin token, so the scheduled run never needs one; then
# agent_pool_client.py points Claude Code (settings.json env + apiKeyHelper)
# and pi (models.json baseUrl + auth.json key) at the Pool. With the
# playbook's agent-pool-fallback@.service installed, the user's Fallback
# proxy and its daily canary timer are enabled first, and the clients point at
# the proxy (http://127.0.0.1:<27000+uid>) once it answers /healthz and every
# listener on that port runs as the user, else at the Pool, so a proxy that is
# down never cuts a user off (fallback.unit, fallback.clients). The owner
# check matters because any local user can bind the port while the proxy is
# down, and the clients would hand that listener the Client key and prompts
# and run the tool calls it returns. Off: the helper takes out only what it wrote, for either
# URL, then both units stop, and the key file goes, so the user's own
# setup-token (CLAUDE_CODE_OAUTH_TOKEN) signs in again. Claude Code reloads
# settings.json while it runs, so running sessions follow on their next
# request either way; nothing is restarted. All as the user.
AGENT_POOL_URL="${AGENT_POOL_URL:-https://ai.viktorbarzin.me}"
install_agent_pool() {
  local user="$1" on="$2" home keyfile key helper uid port local_url url unit=0 listeners
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  helper="$STATEDIR/agent_pool_client.committed.py"
  [[ -s "$helper" ]] || helper="$WORKSTATION_DIR/agent_pool_client.py"
  keyfile="$home/.config/agent-pool/client-key"
  uid="$(id -u "$user")"
  port=$(( 27000 + uid ))
  local_url="http://127.0.0.1:$port"
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] agent pool $on -> $user (and its Fallback proxy units)"; return 0; fi
  # Before the playbook ships the unit, the user stays on the Pool directly.
  systemctl cat agent-pool-fallback@.service >/dev/null 2>&1 && unit=1
  if [[ "$on" != true ]]; then
    # Settings first, so no running session is left pointing at a stopped proxy.
    runuser -u "$user" -- python3 "$helper" remove "$home" "$AGENT_POOL_URL" "$local_url" \
      || log "WARN: agent pool settings removal failed for $user (retries next reconcile)"
    if (( unit )); then
      systemctl disable --now "agent-pool-fallback@$user.service" >/dev/null 2>&1 \
        || log "WARN: could not disable agent-pool-fallback@$user.service"
      systemctl disable --now "agent-pool-fallback-canary@$user.timer" >/dev/null 2>&1 \
        || log "WARN: could not disable agent-pool-fallback-canary@$user.timer"
    fi
    if [[ -e "$keyfile" ]]; then
      runuser -u "$user" -- rm -f "$keyfile" && log "agent pool OFF -> $user (Client key removed)"
    fi
    return 0
  fi
  if [[ ! -s "$keyfile" ]]; then
    export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
    if ! key="$(vault_admin kv get -field="client_key_${user//-/_}" secret/agent-pool 2>/dev/null)" || [[ -z "$key" ]]; then
      log "agent pool for $user waits for an admin run: no Client key on disk and none readable from Vault"
      return 0
    fi
    mkdir_as "$user" 0700 "$home/.config/agent-pool" || { log "WARN: cannot create $user:~/.config/agent-pool"; return 0; }
    printf '%s\n' "$key" | write_as "$user" 0600 "$keyfile" || { log "WARN: cannot write $user's Client key"; return 0; }
    log "agent pool Client key written -> $user"
  fi
  url="$AGENT_POOL_URL"
  if (( unit )); then
    systemctl enable --now "agent-pool-fallback@$user.service" >/dev/null 2>&1 \
      || log "WARN: could not enable agent-pool-fallback@$user.service"
    systemctl enable --now "agent-pool-fallback-canary@$user.timer" >/dev/null 2>&1 \
      || log "WARN: could not enable agent-pool-fallback-canary@$user.timer"
    # A fresh start needs a moment to bind; give it about 5 s.
    for _ in {1..10}; do
      if [[ "$(curl -s -o /dev/null -w '%{http_code}' --noproxy '*' --max-time 1 "$local_url/healthz" 2>/dev/null)" == 200 ]]; then
        url="$local_url"; break
      fi
      sleep 0.5
    done
    if [[ "$url" != "$local_url" ]]; then
      log "WARN: Fallback proxy for $user does not answer $local_url/healthz; clients stay on the Pool"
    else
      # ss prints uid:N per listener and omits it for root, so a listener
      # without uid:<uid> (another user's, or root's) sends the clients back
      # to the Pool.
      listeners="$(ss -Hltne "sport = :$port" 2>/dev/null)"
      if [[ -z "$listeners" ]] || grep -qvE "(^| )uid:$uid( |$)" <<<"$listeners"; then
        url="$AGENT_POOL_URL"
        log "WARN: a listener on 127.0.0.1:$port is not $user's own Fallback proxy; clients stay on the Pool"
      fi
    fi
  fi
  if runuser -u "$user" -- python3 "$helper" apply "$home" "$url"; then
    return 0
  fi
  log "WARN: agent pool settings failed for $user (retries next reconcile)"
  return 0
}

# install_session_viewer USER true|false (specs/006-session-viewer,
# sources.per-user-switch and sources.devvm-*; docs/architecture/session-viewer.md).
# The recorders are machine-wide: managed Claude Code and Codex hooks
# (agent-hooks/hooks.json, langfuse-*; playbooks/devvm.yml); each sends nothing
# without the user's keys. On: an admin run reads the user's Langfuse
# project keys from Vault secret/langfuse#public_key_<user>/secret_key_<user>
# and session_viewer_client.py writes them for Claude Code
# (~/.claude/langfuse.json, never the settings.json env), pi
# (~/.pi/agent/langfuse.json) and Codex (~/.codex/langfuse.json), 0600. Keys that are not in Vault yet are skipped
# with a log line; a scheduled run has no token and leaves written keys as they
# are. pi's Langfuse package is installed as the user, pinned, once the keys
# are written. Off: the helper
# takes out only what it wrote and the pi package is removed. The Claude Code
# and Codex hooks read their file on every run, so running sessions follow; pi
# reads its file at start. All as the user.
SESSION_VIEWER_URL="${SESSION_VIEWER_URL:-https://langfuse-ingest.viktorbarzin.me}"
PI_LANGFUSE_PACKAGE="${PI_LANGFUSE_PACKAGE:-npm:@langfuse/pi-observability-plugin@0.1.2}"
install_session_viewer() {
  local user="$1" on="$2" home helper pk sk pi f pi_ok=1 listed=1 was_on=1 keyed
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  helper="$STATEDIR/session_viewer_client.committed.py"
  [[ -s "$helper" ]] || helper="$WORKSTATION_DIR/session_viewer_client.py"
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] session viewer $on -> $user"; return 0; fi
  # The pi package list is read as root, so a symlinked path is not followed
  # (install_pi_packages does the same).
  pi="$home/.pi/agent"
  [[ -x "$PI_BIN" ]] || pi_ok=0
  for f in "$home/.pi" "$pi" "$pi/settings.json"; do
    [[ -L "$f" ]] && { log "WARN: $f is a symlink -> pi Langfuse package for $user skipped"; pi_ok=0; }
  done
  if (( pi_ok )); then
    jq -e --arg s "$PI_LANGFUSE_PACKAGE" \
      '(.packages // []) | map(if type == "object" then .source else . end) | index($s) != null' \
      "$pi/settings.json" >/dev/null 2>&1 || listed=0
  fi
  runuser -u "$user" -- python3 "$helper" applied "$home" "$SESSION_VIEWER_URL" || was_on=0

  if [[ "$on" != true ]]; then
    runuser -u "$user" -- python3 "$helper" remove "$home" "$SESSION_VIEWER_URL" \
      || log "WARN: session viewer settings removal failed for $user (retries next reconcile)"
    if (( pi_ok && listed )); then
      runuser -u "$user" -- env HOME="$home" timeout 300 "$PI_BIN" remove "$PI_LANGFUSE_PACKAGE" >/dev/null 2>&1 \
        || log "WARN: pi remove $PI_LANGFUSE_PACKAGE failed for $user"
    fi
    (( was_on || (pi_ok && listed) )) && log "session viewer OFF -> $user"
    return 0
  fi

  keyed=$was_on
  if [[ -n "${ADMIN_VAULT_TOKEN:-}" ]]; then
    export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
    if pk="$(vault_admin kv get -field="public_key_${user//-/_}" secret/langfuse 2>/dev/null)" && [[ -n "$pk" ]] \
      && sk="$(vault_admin kv get -field="secret_key_${user//-/_}" secret/langfuse 2>/dev/null)" && [[ -n "$sk" ]]; then
      if printf '%s\n%s\n' "$pk" "$sk" \
        | runuser -u "$user" -- python3 "$helper" apply "$home" "$user" "$SESSION_VIEWER_URL"; then
        keyed=1
        (( was_on )) || log "session viewer ON -> $user"
      else
        log "WARN: session viewer settings failed for $user (retries next reconcile)"
      fi
    else
      log "session viewer for $user waits for keys: none in Vault secret/langfuse (public_key_${user//-/_}, secret_key_${user//-/_})"
    fi
  elif (( ! was_on )); then
    log "session viewer for $user waits for an admin run: its keys are read from Vault only with an admin token"
  fi

  # The package only once there are keys: without them it shows
  # "langfuse: off (no keys)" in pi's status line.
  if (( keyed && pi_ok && ! listed )); then
    if runuser -u "$user" -- env HOME="$home" timeout 300 "$PI_BIN" install "$PI_LANGFUSE_PACKAGE" >/dev/null 2>&1; then
      log "pi package $PI_LANGFUSE_PACKAGE installed for $user"
    else
      log "WARN: pi install $PI_LANGFUSE_PACKAGE failed for $user"
    fi
  fi
  return 0
}

# ---- first boot of a rebuilt box (drill 5 gaps, 2026-11-11) ------------------

# check_workstation_inputs: 0 when the roster and engine are there; 1 when the
# infra checkout they live in does not exist yet; 2 when it exists without
# them. 1 is a box still being built: the daily timer fires during the
# playbook, before the bootstrap's own run has cloned ~/code/infra, and that
# run used to fail the unit once on every new box (drills 3 and 5).
check_workstation_inputs() {
  [[ -d "$WORKSTATION_DIR" ]] || return 1
  [[ -f "$ROSTER" && -f "$ENGINE" ]] || return 2
  return 0
}

# resolve_agents_owner CLONE_OWNER ADMINS: who runs the agent-instruction
# fetches (fetch_user_agents). The infra checkout's owner, unless that is
# root: the bootstrap's run reads its roster from a root-owned clone in /opt,
# and fetches made as root are ones the admin's daily runs cannot write to.
# Then the first admin (ADMINS: /etc/ttyd-admins text) with an account, and
# root only when there is none.
resolve_agents_owner() {
  local u
  if [[ "$1" != root ]]; then echo "$1"; return 0; fi
  while IFS= read -r u; do
    [[ -z "$u" || "$u" == \#* ]] && continue
    if id "$u" >/dev/null 2>&1; then echo "$u"; return 0; fi
  done <<<"$2"
  echo root
}

# install_forgejo_known_hosts USER: FORGEJO_SSH_HOST_KEY in ~/.ssh/known_hosts
# when no entry for the host is there (hashed or plain), written as the user.
install_forgejo_known_hosts() {
  local user="$1" home kh
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  kh="$home/.ssh/known_hosts"
  runuser -u "$user" -- ssh-keygen -F git.viktorbarzin.me -f "$kh" </dev/null >/dev/null 2>&1 && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] Forgejo SSH host key -> $user:~/.ssh/known_hosts"; return 0; fi
  if [[ ! -d "$home/.ssh" ]]; then
    mkdir_as "$user" 0700 "$home/.ssh" || { log "WARN: could not create $user:~/.ssh"; return 0; }
  fi
  if runuser -u "$user" -- sh -c 'umask 022; printf "%s\n" "$2" >> "$1"' _ "$kh" "$FORGEJO_SSH_HOST_KEY"; then
    log "Forgejo SSH host key -> $user:~/.ssh/known_hosts"
  else
    log "WARN: could not write $user:~/.ssh/known_hosts"
  fi
  return 0
}

# start_skills_update_once OS_USER...: start claude-skills-update once per box,
# as soon as every listed user who has an account has had their agent state
# restored (step 4a brings back ~/.agents/.skill-lock.json, which the updater
# installs from). Its timer fires at 05:45, so a rebuilt box had no skills
# until the next morning (drill 5). The marker in $STATEDIR makes it once.
start_skills_update_once() {
  local marker="$STATEDIR/skills-update.started" u
  [[ -e "$marker" ]] && return 0
  for u in "$@"; do
    id "$u" >/dev/null 2>&1 || continue
    [[ -e "$CLAUDE_SESSIONS_RESTORED_DIR/$u" ]] || return 0
  done
  systemctl cat claude-skills-update.service >/dev/null 2>&1 || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] start claude-skills-update once"; return 0; fi
  if systemctl start --no-block claude-skills-update.service >/dev/null 2>&1; then
    : > "$marker"
    log "started claude-skills-update once (skills without waiting for its 05:45 timer)"
  else
    log "WARN: could not start claude-skills-update.service"
  fi
  return 0
}

# is_live_devvm: this box holds the live devvm's address. Same test as the
# session-store ingest's ExecCondition.
is_live_devvm() {
  ip -4 -o addr show scope global 2>/dev/null | grep -qF " ${LIVE_DEVVM_ADDR:-10.0.10.10}/"
}

# install_ios_rig_units USER TIER: the iOS test rig's on-demand user unit
# (docs/runbooks/ios-test-rig.md), which only `homelab ios bootstrap
# --units-only` writes, so a rebuilt box lacked it (drill 5). Run as the
# user, with an empty environment and their own ~/.vault-token, for an admin
# whose Vault token reads secret/ios-rig (the rig is configured), when the
# unit is absent, and only on the live box's address: a drill must not talk
# to the phone beside the live box.
install_ios_rig_units() {
  local user="$1" tier="$2" home="" uid="" bin="${HOMELAB_BIN:-/usr/local/bin/homelab}" vault_bin out
  [[ "$tier" == admin ]] || return 0
  IFS=: read -r _ _ uid _ _ home _ < <(getent passwd "$user") || return 0
  [[ -n "$home" && -n "$uid" && -d "$home" && -x "$bin" ]] || return 0
  [[ -e "$home/.config/systemd/user/ios-rig-wifi.service" ]] && return 0
  is_live_devvm || return 0
  [[ -s "$home/.vault-token" ]] || return 0
  vault_bin="$(command -v vault)" || return 0
  local envu=(env -i HOME="$home" USER="$user" LOGNAME="$user" PATH=/usr/local/bin:/usr/bin:/bin
              XDG_RUNTIME_DIR="/run/user/$uid" VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}")
  timeout 30 runuser -u "$user" -- "${envu[@]}" "$vault_bin" kv get -format=json secret/ios-rig </dev/null >/dev/null 2>&1 || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] homelab ios bootstrap --units-only -> $user"; return 0; fi
  if out="$(timeout 120 runuser -u "$user" -- "${envu[@]}" "$bin" ios bootstrap --units-only </dev/null 2>&1)"; then
    log "iOS rig units restored -> $user"
  else
    log "WARN: homelab ios bootstrap --units-only failed for $user: $(tail -n 1 <<<"$out")"
  fi
  return 0
}

[[ $EUID -eq 0 ]] || { echo "t3-provision-users: must run as root" >&2; exit 1; }
for bin in python3 jq; do command -v "$bin" >/dev/null || { echo "missing $bin" >&2; exit 1; }; done
inputs_rc=0; check_workstation_inputs || inputs_rc=$?
if (( inputs_rc == 1 )); then
  log "the infra checkout at ${WORKSTATION_DIR%/scripts/workstation} is not there yet (a box still being built) -> nothing to reconcile"
  exit 0
fi
(( inputs_rc == 0 )) || { echo "roster/engine not under $WORKSTATION_DIR" >&2; exit 1; }

# 0a) run what is COMMITTED, not what happens to be in a working tree.
#
# $WORKSTATION_DIR is the admin's own checkout. refresh_user_clone runs only for
# tier != admin and bails on any dirty tree, so a pushed change to the roster, to
# this script, or to the engine reached this box only when someone synced the file
# by hand. With membership driven from Authentik through a CI commit, that gap
# would stop the chain with no error anywhere: CI reports success, the box keeps
# the previous state, and a removed user stays provisioned.
#
# So fetch once, as the checkout's owner (their git credentials, not root's), and
# materialise the three inputs from origin/master. EVERY failure path falls back
# to the working-tree copy — today's behaviour — because a network blip must
# degrade to "slightly stale" rather than to "no users at all". The re-exec flag
# skips the fetch on the second pass, so a self-deploy costs one fetch, not two.
STATEDIR="${STATEDIR:-/var/lib/t3-provision}"
if [[ "$DRY_RUN" != 1 ]]; then install -d -m 0755 "$STATEDIR"; fi
clone_root="$(cd "$WORKSTATION_DIR/../.." && pwd)"
clone_owner="$(stat -c %U "$clone_root" 2>/dev/null || echo root)"
gitc=(-c filter.git-crypt.smudge=cat -c filter.git-crypt.clean=cat -c filter.git-crypt.required=false)
committed() {  # committed <repo-path> <dest>; 0 when dest now holds origin/master's copy
  local src="$1" dst="$2"
  runuser -u "$clone_owner" -- git -C "$clone_root" "${gitc[@]}" show "origin/master:$src" > "$dst.tmp" 2>/dev/null \
    && [[ -s "$dst.tmp" ]] && mv "$dst.tmp" "$dst" && return 0
  rm -f "$dst.tmp"; return 1
}
# The homelab CLI's source tree, for step 0b. A whole directory, so it comes
# out of `git archive` into a temp directory and replaces the last copy only
# once it is complete; a failure keeps the last good tree.
committed_cli() {  # committed_cli <dest>; 0 when dest now holds origin/master's cli/
  local dst="$1" tmp
  tmp="$(mktemp -d "$dst.XXXXXX")" || return 1
  if runuser -u "$clone_owner" -- git -C "$clone_root" "${gitc[@]}" archive --format=tar origin/master cli 2>/dev/null \
       | tar -x -C "$tmp" 2>/dev/null && [[ -s "$tmp/cli/VERSION" ]]; then
    rm -rf "$dst" && mv "$tmp/cli" "$dst" && rm -rf "$tmp" && return 0
  fi
  rm -rf "$tmp"; return 1
}
if [[ -z "${T3_PROVISION_SELF_DEPLOYED:-}" ]]; then
  if runuser -u "$clone_owner" -- env GIT_TERMINAL_PROMPT=0 git -C "$clone_root" "${gitc[@]}" \
       fetch --quiet origin master 2>/dev/null; then
    committed scripts/t3-provision-users.sh "$STATEDIR/t3-provision-users.committed.sh" || true
    committed scripts/workstation/roster_engine.py "$STATEDIR/roster_engine.committed.py" || true
    if committed scripts/workstation/roster.yaml "$STATEDIR/roster.committed.yaml" &&
       python3 -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1])) or {}; sys.exit(0 if d.get("users") else 1)' \
         "$STATEDIR/roster.committed.yaml" 2>/dev/null; then
      cmp -s "$STATEDIR/roster.committed.yaml" "$ROSTER" || log "roster: using origin/master (working tree differs)"
    else
      log "WARN: no usable roster from origin/master — falling back to $ROSTER"
      rm -f "$STATEDIR/roster.committed.yaml"
    fi
  else
    log "WARN: git fetch failed — running from the working tree at $WORKSTATION_DIR"
  fi
fi
# The rest of what this script deploys comes from origin/master too, so
# nothing it installs depends on the admin's working tree being current. That
# tree was kept current by an hourly `git pull` in wizard's crontab until
# 2026-11-11, when the disposable-devvm plan dropped it. Like cli/ below, these
# are extracted on both passes: the pass that self-deploys a new copy of this
# script skips the fetch above, and a file only the new copy knows about would
# otherwise come from the working tree until the next daily run.
# origin/master is whatever the last fetch brought, which is committed content
# either way.
committed scripts/workstation/workstation-creds.sh "$STATEDIR/workstation-creds.committed.sh" || true
committed scripts/vault-token-renew.sh "$STATEDIR/vault-token-renew.committed.sh" || true
committed scripts/vault-token-renew.service "$STATEDIR/vault-token-renew.committed.service" || true
committed scripts/vault-token-renew.timer "$STATEDIR/vault-token-renew.committed.timer" || true
committed scripts/tmux-persist.sh "$STATEDIR/tmux-persist.committed.sh" || true
committed scripts/workstation/skel/start-claude.sh "$STATEDIR/start-claude.committed.sh" || true
committed scripts/workstation/stage-chrome-hubs.sh "$STATEDIR/stage-chrome-hubs.committed.sh" || true
committed scripts/workstation/chrome-hubs.json "$STATEDIR/chrome-hubs.committed.json" || true
committed scripts/workstation/agent_pool_client.py "$STATEDIR/agent_pool_client.committed.py" || true
committed scripts/workstation/session_viewer_client.py "$STATEDIR/session_viewer_client.committed.py" || true
[[ "$DRY_RUN" == 1 ]] || install -d -m 0755 "$STATEDIR/beads.committed"
for f in metadata.json config.yaml gitignore README.md; do
  committed "scripts/workstation/beads/$f" "$STATEDIR/beads.committed/$f" || true
done
if [[ "$DRY_RUN" != 1 ]]; then
  committed_cli "$STATEDIR/cli.committed" || log "WARN: could not extract cli/ from origin/master"
  # The agent hooks and managed settings came from here until 2026-12-19,
  # when the playbook became their only installer.
  rm -rf "$STATEDIR/claude-hooks.committed" "$STATEDIR/agent-hooks.committed" \
    "$STATEDIR/managed-settings.committed.json"
fi
# Point the three inputs at whatever we managed to materialise; each falls back
# independently, so a partial failure still runs with the rest committed.
[[ -s "$STATEDIR/roster.committed.yaml" ]] && ROSTER="$STATEDIR/roster.committed.yaml"
[[ -s "$STATEDIR/roster_engine.committed.py" ]] && ENGINE="$STATEDIR/roster_engine.committed.py"
# Each user's agent instructions are an input too (fetch_user_agents, step
# 5d-bis): the last good copy of each is $AGENTS_SRC_DIR/<user>.md, and the
# bare fetches they come from are under $AGENTS_FETCH_DIR.
AGENTS_SRC_DIR="$STATEDIR/agents"
AGENTS_FETCH_DIR="$STATEDIR/agent-repos"
# The shared beads facts (install_beads) are an input like the roster. Each of
# the four files falls back to the working tree independently of the others.
BEADS_SRC="$WORKSTATION_DIR/beads"
[[ -s "$STATEDIR/beads.committed/metadata.json" ]] && BEADS_SRC="$STATEDIR/beads.committed"
# The deployed files, each falling back to the working tree on its own.
pick() { if [[ -s "$STATEDIR/$1" ]]; then echo "$STATEDIR/$1"; else echo "$2"; fi; }
CREDS_SRC="$(pick workstation-creds.committed.sh "$WORKSTATION_DIR/workstation-creds.sh")"
VTR_SRC="$(pick vault-token-renew.committed.sh "$WORKSTATION_DIR/../vault-token-renew.sh")"
VTR_SERVICE="$(pick vault-token-renew.committed.service "$WORKSTATION_DIR/../vault-token-renew.service")"
VTR_TIMER="$(pick vault-token-renew.committed.timer "$WORKSTATION_DIR/../vault-token-renew.timer")"
TMUX_PERSIST_SRC="$(pick tmux-persist.committed.sh "$WORKSTATION_DIR/../tmux-persist.sh")"
LAUNCHER_SRC="$(pick start-claude.committed.sh "$WORKSTATION_DIR/skel/start-claude.sh")"
HUBS_SRC="$(pick stage-chrome-hubs.committed.sh "$WORKSTATION_DIR/stage-chrome-hubs.sh")"
HUBS_MAP="$(pick chrome-hubs.committed.json "$WORKSTATION_DIR/chrome-hubs.json")"

# 0) self-deploy: the repo is the authoring surface (like deploy_user_launcher
#    below). Historically nothing else redeployed
#    /usr/local/bin (only the manual setup-devvm.sh did) — so a committed edit
#    silently never reached the daily run (the homelab-memory rollout sat
#    undeployed for a day); this step + the homelab CLI rebuild in 0b close that.
#    If the repo copy differs, install it and re-exec the fresh binary. Guarded:
#    re-exec flag (no loop), bash -n (never deploy a broken script), DRY_RUN (no
#    mutation), cmp (no churn when unchanged).
SELF_SRC="$WORKSTATION_DIR/../t3-provision-users.sh"
# Prefer origin/master's copy (0a) so landing a change to this script is
# enough to deploy it; the working tree remains the fallback.
[[ -s "$STATEDIR/t3-provision-users.committed.sh" ]] && SELF_SRC="$STATEDIR/t3-provision-users.committed.sh"
SELF_DST=/usr/local/bin/t3-provision-users
if [[ -z "${T3_PROVISION_SELF_DEPLOYED:-}" && -r "$SELF_SRC" ]] && ! cmp -s "$SELF_SRC" "$SELF_DST"; then
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "[dry-run] self-deploy $SELF_DST from repo (changed)"
  elif bash -n "$SELF_SRC" 2>/dev/null; then
    install -m 0755 "$SELF_SRC" "$SELF_DST"
    log "self-deployed $SELF_DST from repo (changed) — re-exec"
    # The fresh copy takes the admin token again at its top. Exported here,
    # into root's own exec, rather than as an env argument, which ps shows.
    [[ -z "$ADMIN_VAULT_TOKEN" ]] || export VAULT_TOKEN="$ADMIN_VAULT_TOKEN"
    exec env T3_PROVISION_SELF_DEPLOYED=1 "$SELF_DST" "$@"
  else
    log "WARN: repo t3-provision-users.sh fails 'bash -n' — keeping deployed copy"
  fi
fi

# 0b) homelab CLI: rebuild /usr/local/bin/homelab from the repo's cli/ when the
#     deployed binary's stamped version differs from cli/VERSION (or is absent).
#     The agent hooks the playbook installs call this binary
#     with current flags/verbs (recall --json, store --link, get) — hooks and
#     CLI must ride the SAME daily deploy clock or a newer hook degrades
#     against an older binary. Before 0b only a manual
#     setup-devvm.sh run ever rebuilt the binary. Version-compare keeps the
#     daily run cheap: no go compile unless cli/VERSION moved. -buildvcs=false:
#     root building in the admin-owned clone must not depend on git ownership
#     checks; the version is stamped via -ldflags from cli/VERSION anyway.
# Built from origin/master's cli/ (extracted in 0a), like the other inputs, and
# from the working tree only until a first extraction succeeds. Building from
# the shared checkout kept /usr/local/bin/homelab on the Oct 21 build until
# 2026-10-30: that checkout fast-forwards only while it is clean, and an
# uncommitted edit to one file held it behind origin/master.
homelab_cli_src() {
  if [[ -s "$STATEDIR/cli.committed/VERSION" ]]; then
    echo "$STATEDIR/cli.committed"
  else
    echo "$WORKSTATION_DIR/../../cli"
  fi
}
# restart_inbox_delivery: the agent inbox's delivery watchers
# (agent-inbox-deliver, `homelab inbox deliver`) run for as long as their user
# manager does, so after a rebuild each running one is restarted onto the new
# binary. try-restart leaves stopped ones stopped.
restart_inbox_delivery() {
  local unit uid name
  for unit in $(systemctl list-units --type=service --state=running --no-legend --plain 'user@*.service' | awk '{print $1}'); do
    uid="${unit#user@}"; uid="${uid%.service}"
    name="$(getent passwd "$uid" | cut -d: -f1)"
    [[ -n "$name" ]] || continue
    systemctl --user -M "$name@" try-restart agent-inbox-deliver.service >/dev/null 2>&1 || true
  done
}
build_homelab_cli() {
  local src dst=/usr/local/bin/homelab
  src="$(homelab_cli_src)"
  local semver srchash want have="" tmp
  semver="$(cat "$src/VERSION" 2>/dev/null || true)"
  [[ -n "$semver" ]] || { log "WARN: $src/VERSION unreadable -> skip homelab CLI rebuild"; return 0; }
  # The rebuild trigger is a HASH OF THE SOURCE, not the hand-written VERSION.
  # Gating on VERSION alone meant a code change with an unbumped file silently
  # never reached anyone's PATH -- master looked correct, tests passed, and the
  # box kept running the old binary. That bit us three times on 2026-08-15
  # alone, the last found only when a test agent ran a flag the machine did not
  # have. A content hash cannot be forgotten, so VERSION goes back to being
  # what it should be: a human-facing label, free to lag without breaking
  # deployment.
  #
  # The hash covers the EMBEDDED ASSETS too, not just the Go sources. Half the
  # binary's behaviour is //go:embed content -- browser_runner.js,
  # browser_stealth.js, the two message_*.js, and the whole ios_assets tree --
  # and hashing only *.go reproduced the exact bug this comment describes, one
  # file type over. Measured 2026-09-19: appending a line to browser_runner.js
  # left the hash at 9c21f82614a1, so the browser fix for infra #98 would have
  # sat on master and never reached a single PATH. The rule is now the honest
  # one: if it goes into the binary, it goes into the hash.
  srchash="$( { cat "$src"/*.go "$src"/*.js "$src"/go.mod "$src"/go.sum 2>/dev/null
                find "$src/ios_assets" -type f -print0 2>/dev/null | sort -z | xargs -0 cat 2>/dev/null
              } | sha256sum | cut -c1-12 )"
  [[ -n "$srchash" ]] || { log "WARN: cannot hash $src -> skip homelab CLI rebuild"; return 0; }
  want="${semver}+${srchash}"
  [[ -x "$dst" ]] && have="$("$dst" --version 2>/dev/null | awk '{print $2}')" || true
  [[ "$have" == "$want" ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] rebuild homelab CLI (${have:-absent} -> $want)"; return 0; fi
  if ! command -v go >/dev/null; then
    log "WARN: go absent -> cannot rebuild homelab CLI (${have:-absent} -> $want); memory hooks degrade until setup-devvm runs"
    return 0
  fi
  tmp="$(mktemp /usr/local/bin/.homelab.XXXXXX)" || { log "WARN: mktemp failed -> skip homelab CLI rebuild"; return 0; }
  # build to a same-fs temp then rename: a mid-flight caller never sees a torn binary
  # Build entirely off /tmp and off $HOME. Both bite here (found 2026-08-16):
  #   * /tmp is a 2 GB tmpfs SHARED BY EVERY USER on this box, and it sat at 99%
  #     full -- go writes its work tree there, so every rebuild died with
  #     "no space left on device" while the root filesystem had 29 GB free. The
  #     script swallows build output, so this surfaced only as the generic
  #     "build failed" warning and the box quietly kept an old binary for a day.
  #   * systemd runs this unit with HOME=[], so an unqualified `go build` cannot
  #     resolve its module/build caches either (`go env GOCACHE` reports "off").
  # Pinning all three to root-owned paths on disk makes the daily run and a
  # manual run build identically, and immune to whatever else fills /tmp.
  mkdir -p /var/cache/homelab-go/{build,mod,tmp} 2>/dev/null || true
  if (cd "$src" && HOME=/root TMPDIR=/var/cache/homelab-go/tmp \
        GOCACHE=/var/cache/homelab-go/build \
        GOMODCACHE=/var/cache/homelab-go/mod \
        go build -buildvcs=false -ldflags "-X main.version=$want" -o "$tmp" .) \
      && chmod 0755 "$tmp" && mv -f "$tmp" "$dst"; then
    log "homelab CLI rebuilt (${have:-absent} -> $want)"
    restart_inbox_delivery
  else
    rm -f "$tmp"
    log "WARN: homelab CLI build failed (${have:-absent} -> $want); keeping deployed binary"
  fi
  return 0
}
build_homelab_cli

install -d -m 0755 "$ENVDIR"

# 1) current sticky ports from existing .env files -> {os_user: port}
ports_file="$(mktemp)"; pw_ports_file="$(mktemp)"
trap 'forgejo_admin_end; rm -f "$ports_file" "$pw_ports_file" "${desired_file:-}"' EXIT
{ echo "{}"; for f in "$ENVDIR"/*.env; do
    [[ -e "$f" ]] || continue
    case "$(basename "$f")" in playwright-*) continue;; esac   # not a t3-serve env (handled below)
    # `|| true`: grep returns non-zero on no-match, which would abort under `set -e -o pipefail`.
    u="$(basename "$f" .env)"; p="$(grep -oE 'T3_PORT=[0-9]+' "$f" | cut -d= -f2 || true)"
    [[ -n "$p" ]] && jq -n --arg u "$u" --argjson p "$p" '{($u): $p}'
  done; } | jq -s 'add' > "$ports_file"
# sticky PLAYWRIGHT ports from playwright-<os_user>.env (skipped by the loop above).
# Seeds roster_engine so the live per-user assignments stick across reconciles.
{ echo "{}"; for f in "$ENVDIR"/playwright-*.env; do
    [[ -e "$f" ]] || continue
    u="$(basename "$f" .env)"; u="${u#playwright-}"
    p="$(grep -oE 'PLAYWRIGHT_PORT=[0-9]+' "$f" | cut -d= -f2 || true)"
    [[ -n "$p" ]] && jq -n --arg u "$u" --argjson p "$p" '{($u): $p}'
  done; } | jq -s 'add' > "$pw_ports_file"

# 2) tier validation vs live k8s_users (best-effort; aborts only on a real conflict)
if command -v vault >/dev/null; then
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  if k8s_raw="$(vault_admin kv get -field=k8s_users secret/platform 2>/dev/null)"; then
    k8s_file="$(mktemp)"; echo "$k8s_raw" | jq -c 'map_values(.role)' > "$k8s_file"
    if ! python3 "$ENGINE" validate --roster "$ROSTER" --k8s-users-json "$k8s_file"; then
      rm -f "$k8s_file"; echo "[t3-provision] ABORT: roster tier conflicts with k8s_users" >&2; exit 1
    fi
    rm -f "$k8s_file"
  else
    log "WARN: k8s_users unreachable (no Vault token?) -> skipping tier validation"
  fi
fi

# 3) derive desired state
desired_file="$(mktemp)"
python3 "$ENGINE" derive --roster "$ROSTER" --ports-json "$ports_file" --playwright-ports-json "$pw_ports_file" > "$desired_file"
jq -e . "$desired_file" >/dev/null || { echo "[t3-provision] derive produced invalid JSON" >&2; exit 1; }

# 3b) the org policy and the agent hooks for Claude Code, Codex and Pi are
#     playbooks/devvm.yml's (2026-12-19). This only warns about a Codex
#     user's shell that would corrupt the hooks' answers.
check_codex_hook_shells
# 3c) machine-wide tmux-persist binary (repo -> /usr/local/bin; units enabled in step 5b)
sync_tmux_persist

# 3d) credentials from Vault for every account that already exists, before the
#     loop below: the admin's restored kubeconfig is what step 4 copies the
#     cluster address into every other user's from, and the restored Git PATs
#     are what their clones authenticate with. Only with an admin Vault token;
#     the daily run logs one skip line.
for u in $(jq -r '.accounts[].os_user' "$desired_file"); do
  id "$u" >/dev/null 2>&1 && restore_user_credentials "$u"
done
# 3e) the shared Codex login and the chrome hub configs, from Vault when absent
#     (admin token only), before step 4 adds users to codex-shared and step 5c
#     copies each hub config into its home.
stage_shared_auth

# 4) per-account: create-if-absent + ADDITIVE tier groups (never strip) + locked clone
# NB: empty @tsv fields collapse under tab-IFS read (tab is IFS whitespace), so
# the jq below emits "-" for empty groups/repos and we map it back here.
while IFS=$'\t' read -r os_user tier shell groups_csv code_layout repos_csv claude_auth dotfiles revoked_csv rootless_docker full_name; do
  [[ "$groups_csv" == "-" ]] && groups_csv=""
  [[ "$revoked_csv" == "-" ]] && revoked_csv=""
  [[ "$repos_csv" == "-" ]] && repos_csv=""
  if ! id "$os_user" >/dev/null 2>&1; then
    log "create account: $os_user (shell $shell)"
    run useradd -m -s "$shell" "$os_user"
    run passwd -l "$os_user"           # SSO/t3 only — no local password
    run chmod 700 "/home/$os_user"
    restore_user_credentials "$os_user"    # an existing account was done in 3d
  fi
  sync_full_name "$os_user" "$full_name"
  install_user_dotfiles "$os_user" "$dotfiles"
  install_forgejo_known_hosts "$os_user"
  ensure_forgejo_pat "$os_user"              # before the clones, which authenticate with it
  [[ "$tier" == admin ]] && install_admin_infra_clone "$os_user"
  [[ "$tier" == admin ]] && unlock_admin_infra_clone "$os_user"
  [[ "$tier" == admin ]] && wire_infra_hooks "$os_user" code/infra
  [[ "$tier" == admin ]] && wire_infra_hooks "$os_user" code   # single layout: ~/code is the clone
  if [[ -n "$groups_csv" ]]; then
    current="$(id -nG "$os_user" 2>/dev/null | tr ' ' '\n')"
    IFS=',' read -ra want <<< "$groups_csv"
    for g in "${want[@]}"; do
      grep -qx "$g" <<< "$current" && continue         # already a member -> skip
      getent group "$g" >/dev/null 2>&1 || continue     # group must exist
      log "add $os_user -> group $g"; run gpasswd -a "$os_user" "$g" >/dev/null
    done
  fi
  # The one exception to additive groups: PRIVILEGED_GROUPS (roster_engine)
  # follow the roster, so a docker or sudo membership granted by hand, or left
  # from an older tier, is taken away. The user's running sessions keep the
  # group until they log in again.
  if [[ -n "$revoked_csv" ]]; then
    IFS=',' read -ra drop <<< "$revoked_csv"
    for g in "${drop[@]}"; do
      id -nG "$os_user" 2>/dev/null | tr ' ' '\n' | grep -qx "$g" || continue
      log "remove $os_user <- group $g (not given by the roster)"; run gpasswd -d "$os_user" "$g" >/dev/null
    done
  fi
  [[ "$rootless_docker" == true ]] && install_rootless_docker "$os_user"
  if [[ "$tier" != admin ]]; then            # non-admins: locked clone(s) (kept fresh) + kubeconfig
    if [[ "$code_layout" == workspace ]]; then
      ensure_workspace_layout "$os_user"
      install_locked_clone "$os_user" code/infra
      wire_forgejo_remote  "$os_user" code/infra   # before refresh: ff targets the canonical upstream same-pass
      wire_fork_remote     "$os_user" code/infra
      refresh_user_clone   "$os_user" code/infra
      wire_infra_hooks     "$os_user" code/infra   # after refresh: the ff brings .githooks
      IFS=',' read -ra extra_repos <<< "$repos_csv"
      for repo in "${extra_repos[@]}"; do
        [[ -n "$repo" ]] || continue
        hoist_nested_repo  "$os_user" "${repo##*/}"
        install_user_repo  "$os_user" "$repo"
        refresh_user_clone "$os_user" "code/${repo##*/}"
      done
    else
      install_locked_clone "$os_user" code
      wire_forgejo_remote  "$os_user" code         # before refresh: ff targets the canonical upstream same-pass
      wire_fork_remote     "$os_user" code
      refresh_user_clone   "$os_user" code
      wire_infra_hooks     "$os_user" code
    fi
    install_user_kubeconfig "$os_user"
    install_sa_kubeconfig "$os_user"         # headless kubectl from the user's own SA (no-op unless they have one)
    deploy_user_launcher "$os_user"          # keep ~/start-claude.sh current (skel only seeds new accounts)
  fi
  install_user_claude_native "$os_user"      # all tiers — per-user native claude (terminal + t3); no npm/npx
  install_claude_auth_sync "$os_user" "$claude_auth"   # all tiers unless roster claude_auth: false
  install_vault_token_renew "$os_user"       # every user vault-token-renew.sh has a token scope for
  install_ios_rig_units "$os_user" "$tier"   # admins, live box only, when the rig is configured
done < <(jq -r '.accounts[] | [.os_user, .tier, .shell, (if (.groups|length)==0 then "-" else (.groups|join(",")) end), .code_layout, (if (.repos|length)==0 then "-" else (.repos|join(",")) end), (.claude_auth|tostring), (.dotfiles // "-"), (if (.revoked_groups|length)==0 then "-" else (.revoked_groups|join(",")) end), (.rootless_docker|tostring), (.full_name // "-")] | @tsv' "$desired_file")

# --- session-store (disposable devvm, 2026-11-11) ---
# 4a) agent state from the session store. On a rebuilt box, each user's
# ~/.claude, ~/.codex and ~/.pi/agent come back from the claude-sessions ClickHouse once,
# here, before step 5 starts their T3 serve and before the ingest takes the
# user on (it waits for this step's marker). `restore --rebuild` writes as the
# user through runuser and tar --skip-old-files, then records the restored
# files in the ingest state as already sent. A user this box already ingests,
# such as everyone on the live devvm, gets only the marker; every later pass is
# a no-op that does not touch the database. A failure leaves no marker, so the
# next pass tries again (docs/runbooks/restore-claude-sessions.md).
restore_agent_state() {  # restore_agent_state USER
  local user="$1" out bin="${HOMELAB_BIN:-/usr/local/bin/homelab}"
  [[ -x "$bin" ]] || { log "WARN: no $bin -> agent state restore skipped for $user"; return 0; }
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] restore ~/.claude, ~/.codex and ~/.pi/agent from the session store -> $user"; return 0; fi
  if out="$("$bin" claude-sessions restore --user "$user" --rebuild 2>&1)"; then
    grep -q 'already restored' <<<"$out" || while IFS= read -r l; do log "$user: $l"; done <<<"$out"
  else
    log "WARN: agent state restore failed for $user: $(tail -n 1 <<<"$out")"
  fi
}
# agent_state_restored USER: step 4a has finished for USER on this box (its
# marker exists). Step 5 starts a user's T3 serve only then: a user who ran
# claude before the restore would make a new history.jsonl, which restore
# keeps (--skip-old-files) and the ingest then stores as the newest copy.
CLAUDE_SESSIONS_RESTORED_DIR="${CLAUDE_SESSIONS_RESTORED_DIR:-/var/lib/claude-sessions-ingest/restored}"
agent_state_restored() {  # agent_state_restored USER
  [[ "$DRY_RUN" == 1 || -e "$CLAUDE_SESSIONS_RESTORED_DIR/$1" ]]
}
# Every account with a home under /home, not only the roster's: the ingest
# reads every home (breakglass too), and waits for each one's marker.
for u in $( { jq -r '.accounts[].os_user' "$desired_file"; for h in /home/*/; do basename "$h"; done; } | sort -u); do
  [[ -d "/home/$u" ]] && id "$u" >/dev/null 2>&1 && restore_agent_state "$u"
done
# 4a1) holes in the store (infra#394). Until 2026-12-27 a session that moved
# back from a worktree project directory lost the lines of the ingest's next
# batch, and the ingest only reads forward, so it never sends them again.
# `claude-sessions refill` sends them from the live files, once per box: only
# on the box that ingests (it has ingest.env), and the marker is written only
# after a run that met no store error. A hole whose file is gone is reported
# and stays.
CLAUDE_SESSIONS_REFILLED="${CLAUDE_SESSIONS_REFILLED:-/var/lib/claude-sessions-ingest/refilled}"
CLAUDE_SESSIONS_INGEST_ENV="${CLAUDE_SESSIONS_INGEST_ENV:-/etc/claude-sessions/ingest.env}"
refill_store_holes() {
  local out bin="${HOMELAB_BIN:-/usr/local/bin/homelab}"
  [[ -e "$CLAUDE_SESSIONS_REFILLED" || ! -r "$CLAUDE_SESSIONS_INGEST_ENV" || ! -x "$bin" ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] refill the session store's holes from the live transcripts"; return 0; fi
  if out="$("$bin" claude-sessions refill 2>&1)"; then
    while IFS= read -r l; do log "$l"; done <<<"$out"
    printf '%s\n' "$out" > "$CLAUDE_SESSIONS_REFILLED"
  else
    log "WARN: session store refill failed: $(tail -n 1 <<<"$out")"
  fi
}
refill_store_holes
# --- end session-store ---

# --- claude-state (disposable devvm, 2026-11-11) ---
# 4a2) MCP server secrets from Vault. The store keeps ~/.claude.json and
# ~/.codex/config.toml without their MCP secrets (header values, env keys,
# the ha server's secret URL path); `mcp-secrets fill` puts them back from
# secret/workstation/<user>/mcp into an entry that is exactly the store's
# redacted copy of the Vault one, so the live box's files are never touched.
# Admin token only (the daily run skips this quietly); prints nothing when
# there is nothing to fill. The token reaches homelab in its environment, and
# homelab writes as the user with that environment emptied.
# Once per user per box: a marker in CLAUDE_SESSIONS_MCP_FILLED_DIR records a
# fill that ran, so a later pass cannot put back a secret the user removed
# since (dropping just an API key leaves the stripped form fill matches).
# A failed fill leaves no marker and runs again on the next admin pass.
CLAUDE_SESSIONS_MCP_FILLED_DIR="${CLAUDE_SESSIONS_MCP_FILLED_DIR:-/var/lib/claude-sessions-ingest/mcp-filled}"
fill_mcp_secrets() {  # fill_mcp_secrets USER
  local user="$1" out bin="${HOMELAB_BIN:-/usr/local/bin/homelab}"
  [[ -x "$bin" ]] || return 0
  agent_state_restored "$user" || return 0
  [[ -e "$CLAUDE_SESSIONS_MCP_FILLED_DIR/$user" ]] && return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] fill MCP server secrets from Vault -> $user"; return 0; fi
  vault_admin token lookup >/dev/null 2>&1 || return 0
  if out="$(VAULT_TOKEN="$ADMIN_VAULT_TOKEN" "$bin" claude-sessions mcp-secrets fill --user "$user" 2>&1)"; then
    [[ -z "$out" ]] || while IFS= read -r l; do log "$user: $l"; done <<<"$out"
    mkdir -p -m 0700 "$CLAUDE_SESSIONS_MCP_FILLED_DIR" && date -u +%FT%TZ > "$CLAUDE_SESSIONS_MCP_FILLED_DIR/$user"
  else
    log "WARN: MCP secret fill failed for $user: $(tail -n 1 <<<"$out")"
  fi
}
# 4a3) The home-local programs a restored MCP config starts. The session
# store brings back ~/.claude.json and ~/.codex/config.toml, but not the
# programs they name under ~/.local: wizard's google_workspace server runs
# ~/.local/bin/uvx, his Codex phpipam server a venv in
# ~/.local/share/phpipam-mcp. Each is installed, as the user and pinned, only
# when a config names it and it is absent, so a live home is never touched.
# Their OAuth files come from Vault with the other credential files
# (workstation-creds). No admin token needed; quiet when there is nothing to do.
MCP_UV_VERSION="0.11.19"   # the version wizard's live ~/.local/bin/uv is, and the playbook's ios_rig_uv_version
MCP_UV_SHA256="7035608168e106375b36d0c818d537a889c51a8625fe7f8f7cad5e62b947c368"
MCP_PHPIPAM_VERSION="0.2.1"
# The live venv's packages, exact: 0.2.1 pins mcp but not what mcp pulls in,
# and a fresh resolve (Nov 2026) gets versions its import fails on.
MCP_PHPIPAM_PINS="annotated-types==0.7.0 anyio==4.13.0 attrs==26.1.0 certifi==2026.2.25 charset-normalizer==3.4.7 click==8.3.2 h11==0.16.0 httpcore==1.0.9 httpx==0.28.1 httpx-sse==0.4.3 idna==3.11 jsonschema==4.26.0 jsonschema-specifications==2025.9.1 mcp==1.14.1 pydantic==2.12.5 pydantic-core==2.41.5 pydantic-settings==2.13.1 python-dotenv==1.2.2 python-multipart==0.0.25 referencing==0.37.0 requests==2.32.5 rpds-py==0.30.0 sse-starlette==3.3.4 starlette==1.0.0 typing-extensions==4.15.0 typing-inspection==0.4.2 urllib3==2.6.3 uvicorn==0.44.0"
# google_workspace runs `uvx workspace-mcp` with no version, so a fresh box
# would resolve whatever PyPI has newest. A uv tool install of the version
# wizard's live servers run (from his uv cache, Nov 2026) holds it: uvx uses
# an installed tool before it resolves one. Skipped in a home whose uv cache
# already has workspace-mcp, so the live box keeps what it runs.
MCP_WORKSPACE_VERSION="2.4.2"
MCP_WORKSPACE_PYTHON="3.14.5"
MCP_WORKSPACE_PINS="aiofile==3.12.3 annotated-doc==0.0.6 annotated-types==0.8.0 anyio==4.16.0 attrs==26.1.0 authlib==1.9.5 beartype==0.23.1 cachetools==8.0.0 caio==0.12.10 certifi==2026.10.23 cffi==2.1.1 charset-normalizer==3.5.2 click==8.5.1 cryptography==50.0.2 cyclopts==5.4.1 defusedxml==0.7.1 dnspython==2.9.2 docstring_parser==0.18.0 email-validator==2.3.0 exceptiongroup==1.3.1 fastapi==0.162.5 fastmcp==4.1.8 fastmcp-slim==4.1.8 google-api-core==2.44.0 google-api-python-client==2.202.0 googleapis-common-protos==1.76.0 google-auth==2.62.2 google-auth-httplib2==0.4.4 google-auth-oauthlib==1.5.0 griffelib==2.4.1 h11==0.16.0 httpcore==1.0.9 httpcore2==2.16.0 httplib2==0.32.1 httpx==0.28.1 httpx2==2.16.0 idna==3.20 joserfc==1.8.0 jsonref==1.1.0 jsonschema==4.26.0 jsonschema-path==0.5.0 jsonschema-specifications==2025.9.1 markdown-it-py==4.3.0 mcp==2.3.0 mcp-types==2.3.0 mdurl==0.1.2 oauthlib==4.0.1 openapi-pydantic==0.6.0 opentelemetry-api==1.45.2 packaging==26.3 pathable==0.6.0 platformdirs==4.14.5 protobuf==7.36.2 proto-plus==1.29.0 pyasn1==0.6.5 pyasn1_modules==0.4.2 pycparser==3.12 pydantic==2.14.3 pydantic_core==2.50.4 pydantic-settings==2.16.2 pygments==2.21.0 pyjwt==2.15.1 py-key-value-aio==0.4.6 pyparsing==3.3.3 pypdf==7.0.1 pyperclip==1.11.0 python-dotenv==1.2.4 python-multipart==0.0.33 pytz==2026.6 pyyaml==6.0.3 referencing==0.37.0 requests==2.34.2 requests-oauthlib==2.0.0 rich==15.0.0 rich-rst==2.2.0 rpds-py==2026.9.1 sse-starlette==3.7.0 starlette==1.10.0 truststore==0.10.5 typing_extensions==4.16.0 typing-inspection==0.4.5 tzdata==2026.6 uncalled-for==0.6.1 uritemplate==4.2.0 urllib3==2.8.0 uvicorn==0.54.0 watchfiles==1.3.0 websockets==17.4"
install_mcp_tools() {  # install_mcp_tools USER
  local user="$1" home cfgs=() f uv ipam
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" && -d "$home" ]] || return 0
  agent_state_restored "$user" || return 0
  for f in "$home/.claude.json" "$home/.codex/config.toml"; do [[ -f "$f" && ! -L "$f" ]] && cfgs+=("$f"); done
  # The shared servers (agent-mcp-<server>@USER, playbooks/devvm.yml) run the
  # same programs, and the harness configs name only their URL: the user's
  # settings file for a server (a restored credential file) calls for it.
  local shared="$home/.config/agents/mcp" ws_env=0 ipam_env=0
  [[ -f "$shared/google_workspace.env" ]] && ws_env=1
  [[ -f "$shared/phpipam.env" ]] && ipam_env=1
  (( ${#cfgs[@]} || ws_env || ipam_env )) || return 0
  (( ${#cfgs[@]} )) || cfgs=(/dev/null)
  uv="$home/.local/bin/uvx" ipam="$home/.local/share/phpipam-mcp/bin/phpipam-mcp-server"
  local sane=(env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$home" LANG=C.UTF-8)
  local need_uv=0 need_ipam=0
  [[ ! -x "$uv" ]] && grep -qF '.local/bin/uv' "${cfgs[@]}" 2>/dev/null && need_uv=1
  [[ ! -x "$ipam" ]] && { (( ipam_env )) || grep -qF '.local/share/phpipam-mcp/bin/phpipam-mcp-server' "${cfgs[@]}" 2>/dev/null; } && need_ipam=1
  # The phpipam venv is made with uv.
  (( need_ipam )) && [[ ! -x "$home/.local/bin/uv" ]] && need_uv=1
  # google_workspace: a pinned uv tool, unless uvx already ran it here. The
  # shared server runs the tool's ~/.local/bin/workspace-mcp, which uvx's
  # cache does not provide.
  local need_ws=0
  [[ ! -d "$home/.local/share/uv/tools/workspace-mcp" ]] && { (( ws_env )) || { grep -qF '"workspace-mcp"' "${cfgs[@]}" 2>/dev/null \
    && ! compgen -G "$home/.cache/uv/archive-v0/*/lib/python*/site-packages/workspace_mcp-*.dist-info" >/dev/null; }; } && need_ws=1
  (( need_ws )) && [[ ! -x "$home/.local/bin/uv" ]] && need_uv=1
  if (( need_uv )); then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] install uv $MCP_UV_VERSION -> $user ~/.local/bin"
    elif runuser -u "$user" -- "${sane[@]}" sh -c 'set -e; umask 022; d="$(mktemp -d)"; trap "rm -rf \"$d\"" EXIT
        curl -fsSL -o "$d/uv.tgz" "$1"; echo "$2  $d/uv.tgz" | sha256sum -c --quiet
        tar -xzf "$d/uv.tgz" -C "$d" --strip-components=1; mkdir -p "$HOME/.local/bin"
        for b in uv uvx; do [ -e "$HOME/.local/bin/$b" ] || cp "$d/$b" "$HOME/.local/bin/$b"; done' \
        _ "https://github.com/astral-sh/uv/releases/download/$MCP_UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz" "$MCP_UV_SHA256" \
        </dev/null >/dev/null 2>&1; then
      log "$user: installed uv $MCP_UV_VERSION into ~/.local/bin for the restored MCP config"
    else
      log "WARN: could not install uv for $user (the MCP servers that run ~/.local/bin/uvx will not start)"
    fi
  fi
  if (( need_ws )); then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] install workspace-mcp $MCP_WORKSPACE_VERSION -> $user ~/.local/share/uv/tools"
    elif runuser -u "$user" -- "${sane[@]}" sh -c 'set -e; d="$(mktemp -d)"; trap "rm -rf \"$d\"" EXIT; py="$1" r="$2"; shift 2
        printf "%s\n" "$@" > "$d/constraints.txt"
        "$HOME/.local/bin/uv" tool install --quiet --python "$py" -c "$d/constraints.txt" "$r"' _ "$MCP_WORKSPACE_PYTHON" "workspace-mcp==$MCP_WORKSPACE_VERSION" $MCP_WORKSPACE_PINS \
        </dev/null >/dev/null 2>&1; then
      log "$user: installed workspace-mcp $MCP_WORKSPACE_VERSION as a uv tool for the restored MCP config"
    else
      log "WARN: could not install workspace-mcp for $user (google_workspace will resolve the newest release on its first start)"
    fi
  fi
  if (( need_ipam )); then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] install phpipam-mcp-server $MCP_PHPIPAM_VERSION -> $user ~/.local/share/phpipam-mcp"
    elif runuser -u "$user" -- "${sane[@]}" sh -c 'set -e; v="$HOME/.local/share/phpipam-mcp"
        "$HOME/.local/bin/uv" venv --quiet --allow-existing --python /usr/bin/python3 "$v"
        "$HOME/.local/bin/uv" pip install --quiet --python "$v/bin/python" "$@"' _ "phpipam-mcp-server==$MCP_PHPIPAM_VERSION" $MCP_PHPIPAM_PINS \
        </dev/null >/dev/null 2>&1; then
      log "$user: installed phpipam-mcp-server $MCP_PHPIPAM_VERSION into ~/.local/share/phpipam-mcp for the restored MCP config"
    else
      log "WARN: could not install phpipam-mcp-server for $user (the phpipam MCP server will not start)"
    fi
  fi
  # The playbook enables the shared servers; on a box whose credentials were
  # restored after boot their settings files were absent at boot, so start
  # them now. `start` leaves a running server alone.
  local units=() s u
  for s in google_workspace phpipam; do
    [[ -f "$shared/$s.env" ]] || continue
    u="agent-mcp-${s//_/-}@$user.service"
    systemctl is-enabled --quiet "$u" 2>/dev/null && units+=("$u")
  done
  if (( ${#units[@]} )); then
    if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] start ${units[*]}"
    else systemctl start "${units[@]}" >/dev/null 2>&1 || log "WARN: could not start ${units[*]}"; fi
  fi
  return 0
}
for u in $(jq -r '.accounts[].os_user' "$desired_file"); do
  [[ -d "/home/$u" ]] && id "$u" >/dev/null 2>&1 && install_mcp_tools "$u" && fill_mcp_secrets "$u"
done
# 4a4) The devvm's own Vault token for claude-sessions-mcp-capture.service,
# which after each ingest stores the MCP entries a user added or changed in
# secret/workstation/<user>/mcp (policy devvm-mcp-capture, nothing else).
# Minted through the devvm-mcp-capture token role on an admin pass when the
# file is missing or its token no longer works; the capture job renews it
# every hour, so on the live box this mints once. Root-only, in the ingest's
# state directory. The daily run (no admin token) skips this quietly.
MCP_CAPTURE_TOKEN_FILE="${MCP_CAPTURE_TOKEN_FILE:-/var/lib/claude-sessions-ingest/mcp-capture.vault-token}"
ensure_mcp_capture_token() {
  local f="$MCP_CAPTURE_TOKEN_FILE" out
  export VAULT_ADDR="${VAULT_ADDR:-https://vault.viktorbarzin.me}"
  if [[ -s "$f" ]] && VAULT_TOKEN="$(cat "$f")" vault token lookup >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] mint the MCP capture token -> $f"; return 0; fi
  vault_admin token lookup >/dev/null 2>&1 || return 0
  if ! out="$(vault_admin token create -role=devvm-mcp-capture -display-name=devvm-mcp-capture -field=token 2>&1)"; then
    log "WARN: could not mint the MCP capture token: $(tail -n 1 <<<"$out")"
    return 0
  fi
  mkdir -p -m 0700 "$(dirname "$f")"
  if (umask 077 && printf '%s\n' "$out" > "$f.tmp") && mv -f "$f.tmp" "$f"; then
    log "minted the MCP capture token in $f"
  else
    rm -f "$f.tmp"
    log "WARN: could not write the MCP capture token to $f"
  fi
}
ensure_mcp_capture_token
# --- end claude-state ---

# --- emo-jobs (disposable devvm, 2026-11-11) ---
# 4b) a roster repo's own devvm setup. A workspace repo may ship devvm-setup.sh
# at its root: the steps that put back what the user built around the clone by
# hand, such as ~/bin links and systemd user units. emo's
# ebarzin/vermont-device-configs restores his ~/bin links and the Hikvision SDK
# this way (docs/runbooks/cameras-nvr-intercom.md). It runs AS the user on every
# reconcile, so it must be idempotent and print nothing when nothing changed.
# The environment is emptied first: a rebuild runs this script with an admin
# VAULT_TOKEN (step 3d), and the user's own code must never see it. Linger is
# turned on so the user's timers fire while they are logged out.
run_repo_setup() {  # run_repo_setup USER SUBPATH
  local user="$1" sub="$2" home="" uid="" f out
  IFS=: read -r _ _ uid _ _ home _ < <(getent passwd "$user") || return 0
  [[ -n "$home" && -n "$uid" ]] || return 0
  f="$home/$sub/devvm-setup.sh"
  [[ -f "$f" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then echo "[dry-run] run ~/$sub/devvm-setup.sh as $user"; return 0; fi
  [[ "$(loginctl show-user "$user" -p Linger 2>/dev/null)" == "Linger=yes" ]] || loginctl enable-linger "$user" >/dev/null 2>&1 || true
  if out="$(timeout 300 runuser -u "$user" -- env -i HOME="$home" USER="$user" LOGNAME="$user" \
        PATH=/usr/local/bin:/usr/bin:/bin XDG_RUNTIME_DIR="/run/user/$uid" bash "$f" 2>&1)"; then
    [[ -z "$out" ]] || log "$user ~/$sub/devvm-setup.sh: $(tail -n 1 <<<"$out")"
  else
    log "WARN: ~/$sub/devvm-setup.sh failed for $user: $(tail -n 1 <<<"$out")"
  fi
}
while IFS=$'\t' read -r os_user repos_csv; do
  IFS=',' read -ra extra_repos <<< "$repos_csv"
  for repo in "${extra_repos[@]}"; do
    [[ -n "$repo" && "$repo" != "-" ]] || continue
    run_repo_setup "$os_user" "code/${repo##*/}"
  done
done < <(jq -r '.accounts[] | select(.tier != "admin" and .code_layout == "workspace") | [.os_user, (if (.repos|length)==0 then "-" else (.repos|join(",")) end)] | @tsv' "$desired_file")
# --- end emo-jobs ---

# --- t3 user service (2026-12-27) ---
# Each user's T3 runs as upstream's per-user service t3code.service, whose
# launcher updates, snapshots and rolls back by itself
# (docs/architecture/t3-user-service.md).
T3_USER_SERVICE_LIB="${T3_USER_SERVICE_LIB:-/usr/local/lib/t3-user-service.sh}"
t3_user_service_available() { [[ -r "$T3_USER_SERVICE_LIB" ]]; }
if t3_user_service_available; then
  # shellcheck source=scripts/t3-user-service.sh
  LOG_TAG=t3-provision . "$T3_USER_SERVICE_LIB"
fi
# install_t3_user_service USER PORT: the port drop-in, the user's own
# ~/.local/bin/t3 and `t3 service install`. For a user already on it, only
# the drop-in is refreshed and the service started if it is stopped; a changed
# drop-in waits for the service's next restart (an update), never forces one.
install_t3_user_service() {
  local u="$1" port="$2" bin changed
  t3_user_service_available || { log "WARN: $T3_USER_SERVICE_LIB missing (playbooks/devvm.yml installs it); T3 of $u not reconciled"; return 0; }
  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would reconcile the T3 user service of $u (port $port)"; return 0; fi
  changed="$(t3u_write_dropin "$u" "$port")" || { log "WARN: could not write the T3 drop-in of $u"; return 0; }
  if t3u_installed "$u"; then
    [[ "$changed" == changed ]] && t3u_ctl "$u" daemon-reload >/dev/null 2>&1
    t3u_ctl "$u" is-active --quiet "$T3U_UNIT" || t3u_ctl "$u" start "$T3U_UNIT" >/dev/null 2>&1 \
      || log "WARN: t3code.service of $u did not start (systemctl --user -M $u@ status t3code)"
    t3u_install_cli "$u" "$(t3u_cli "$u")" || true
    return 0
  fi
  # A new user: stage the newest stable release (no service yet, so this only
  # downloads it), then install the launcher and the service. npm's `latest`
  # dist-tag is the stable channel; the npm launcher stages that release in
  # ~/.t3/runtime/versions before it runs, so `update` then finds it current.
  bin="$(t3u_staged "$u" "")"
  if [[ -z "$bin" ]]; then
    t3u_as "$u" npx --yes t3@latest update --yes --channel stable --base-dir "$(t3u_home "$u")/.t3" >/dev/null 2>&1 || true
    bin="$(t3u_staged "$u" "")"
  fi
  [[ -n "$bin" ]] || { log "WARN: no staged t3 release for $u; T3 not installed"; return 0; }
  t3u_manager_oom "$u" || true
  t3u_install_cli "$u" "$bin" || log "WARN: 't3 install' failed for $u"
  t3u_as "$u" "$(t3u_cli "$u")" service install --base-dir "$(t3u_home "$u")/.t3" >/dev/null 2>&1 \
    && log "installed the T3 user service for $u" || log "WARN: 't3 service install' failed for $u"
}
# stop_t3 USER: a parked user, or t3_serve: false. Stopped, not uninstalled,
# so unparking brings back the same instance. The agent inbox's delivery
# watcher goes with it: it has no T3 to deliver to.
stop_t3() {
  local u="$1"
  if t3_user_service_available && t3u_installed "$u"; then
    run systemctl --user -M "$u@" disable --now agent-inbox-deliver.service >/dev/null 2>&1 || true
    run systemctl --user -M "$u@" disable --now t3code.service >/dev/null 2>&1 || true
  fi
}
# install_inbox_delivery USER: the agent inbox's delivery watcher, the user
# service agent-inbox-deliver (`homelab inbox deliver`), enabled and running
# in the user's own manager for every user whose T3 runs, so delivery runs as
# that person (agent-inbox research R21, docs/runbooks/agent-inbox.md).
# playbooks/devvm.yml installs the unit file for every user manager; stop_t3
# disables it with T3. `enable --now` also starts a watcher that exited.
install_inbox_delivery() {
  local u="$1" unit=agent-inbox-deliver.service
  local file="${INBOX_DELIVER_UNIT_FILE:-/etc/systemd/user/agent-inbox-deliver.service}"
  { t3_user_service_available && t3u_installed "$u"; } || return 0
  [[ -f "$file" ]] || { log "agent inbox delivery for $u waits for $file (playbooks/devvm.yml)"; return 0; }
  t3u_ctl "$u" is-enabled --quiet "$unit" && t3u_ctl "$u" is-active --quiet "$unit" && return 0
  if [[ "$DRY_RUN" == 1 ]]; then log "[dry-run] would enable --now $unit for $u"; return 0; fi
  if t3u_ctl "$u" enable --now "$unit" >/dev/null 2>&1; then
    log "agent inbox delivery enabled for $u"
  else
    log "WARN: $unit of $u did not start (systemctl --user -M $u@ status agent-inbox-deliver)"
  fi
}
# --- end t3 user service ---

# --- t3-snapshot (disposable devvm, 2026-11-11) ---
# t3_restore_before_serve USER: on a rebuilt devvm, put the user's newest T3
# snapshot back before the serve first starts (scripts/t3-restore-state.sh).
# --if-missing is a no-op for anyone who already has a database. Returns 1
# when the restore says hold (exit 3: the first-boot build could not copy the
# snapshots and this user has none yet), so the caller skips starting an empty
# T3 for them; the next daily run tries again. Tests:
# scripts/t3-restore-state.test.sh.
t3_restore_before_serve() {
  local u="$1" bin="${T3_RESTORE_BIN:-/usr/local/bin/t3-restore-state}" rc=0
  [[ -x "$bin" ]] || return 0
  run "$bin" --if-missing "$u" || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) log "t3-serve held for $u: waiting for the T3 snapshots (docs/architecture/backup-dr.md, T3 snapshots)"; return 1 ;;
    *) log "WARN: t3-restore-state failed for $u (rc=$rc)"; return 0 ;;
  esac
}
# --- end t3-snapshot ---

# 5) per-user .env (sticky port) + start the user's T3 user service
while IFS=$'\t' read -r os_user port; do
  envf="$ENVDIR/$os_user.env"
  env_set "$envf" T3_PORT "$port"
  # Per-user Enterprise login is authoritative. A legacy shared setup-token has
  # higher credential precedence and would silently defeat user isolation.
  env_unset "$envf" CLAUDE_CODE_OAUTH_TOKEN
  # roster `parked: true`, or `t3_serve: false` for a user who works only in
  # terminal sessions; the engine sets t3_serve false for a parked user too.
  if [[ "$(jq -r --arg u "$os_user" '.accounts[$u].parked // false' "$desired_file")" == "true" \
     || "$(jq -r --arg u "$os_user" 'if .accounts[$u].t3_serve == false then "off" else "on" end' "$desired_file")" == "off" ]]; then
    # roster `parked: true` — the T3 Code server is the largest per-user daemon
    # on this shared box; stop it (not just skip) so an already-running instance
    # actually goes away. The .env, sticky port and state are left alone, so
    # unparking restores the same instance on the same port.
    stop_t3 "$os_user"
    log "T3 server DISABLED for $os_user (roster parked: true or t3_serve: false)"
    continue
  fi
  # --- session-store (disposable devvm, 2026-11-11) ---
  if id "$os_user" >/dev/null 2>&1 && ! agent_state_restored "$os_user"; then
    log "t3-serve held for $os_user: ~/.claude not restored from the session store yet (docs/runbooks/restore-claude-sessions.md)"
    continue
  fi
  # --- end session-store ---
  # --- t3-snapshot (disposable devvm, 2026-11-11) ---
  if id "$os_user" >/dev/null 2>&1 && ! t3_restore_before_serve "$os_user"; then continue; fi
  # --- end t3-snapshot ---
  id "$os_user" >/dev/null 2>&1 && install_t3_defaults "$os_user"
  id "$os_user" >/dev/null 2>&1 || continue
  install_t3_user_service "$os_user" "$port"
  install_inbox_delivery "$os_user"
done < <(jq -r '.ports | to_entries[] | [.key, .value] | @tsv' "$desired_file")

# 5c) per-user playwright-mcp (ALL tiers incl. admin): write the sticky
#     PLAYWRIGHT_PORT to the per-user playwright env, then seed token + wire
#     ~/.claude.json + enable the system template instances. if-absent /
#     idempotent — never disturbs a live user's running server or existing config.
while IFS=$'\t' read -r os_user pw_port; do
  id "$os_user" >/dev/null 2>&1 || continue
  env_set "$ENVDIR/playwright-$os_user.env" PLAYWRIGHT_PORT "$pw_port"
  install_playwright "$os_user" "$(jq -r --arg u "$os_user" '.accounts[$u].parked // false' "$desired_file")"
done < <(jq -r '.playwright_ports | to_entries[] | [.key, .value] | @tsv' "$desired_file")

# 5d) per-user homelab-memory (ALL users): the agent API keys come from Vault.
while IFS=$'\t' read -r os_user; do
  id "$os_user" >/dev/null 2>&1 || continue
  install_memory "$os_user"
  install_beads "$os_user"
done < <(jq -r '.accounts[].os_user' "$desired_file")

# 5d-quater) per-user browser-bridge CLI token (ALL users). Install-if-absent:
#     the file is the contract and nothing re-mints over one that is there.
#     Best effort per user, because the server may not be deployed yet.
while IFS=$'\t' read -r os_user authentik_user; do
  id "$os_user" >/dev/null 2>&1 || continue
  install_browser_bridge_token "$os_user" "$authentik_user"
done < <(jq -r '.accounts[] | [.os_user, (.authentik_user // "-")] | @tsv' "$desired_file")

# 5d-bis) each user's own agent instructions -> ~/.agents/AGENTS.md + the two
#     harness links, for users whose roster row names an agents_repo: fetched from
#     that repo's master first, keeping the last good copy when the fetch fails.
#     Personal slot created once, never rewritten. Pruned first, so a user whose
#     agents_repo was removed is not installed again this run.
agents_owner="$(resolve_agents_owner "$clone_owner" "$(jq -r '.ttyd_admins' "$desired_file")")"
prune_user_agents "$(jq -r '.accounts[] | select(.agents_repo != null) | .os_user' "$desired_file")"
while IFS=$'\t' read -r os_user agents_repo; do
  id "$os_user" >/dev/null 2>&1 || continue
  [[ "$agents_repo" == "-" ]] || fetch_user_agents "$os_user" "$agents_repo"
  install_user_agents "$os_user"
done < <(jq -r '.accounts[] | [.os_user, (.agents_repo // "-")] | @tsv' "$desired_file")

# 5d-quinquies) pi's per-user links (ALL users): terminal-lobby's extension in
#     ~/.pi/agent/extensions, and ~/.pi/agent/AGENTS.md for the users 5d-bis
#     manages. Runs after 5d-bis so the file that link points at is in place.
#     Then each skill in ~/.agents/skills gets its ~/.claude/skills link
#     (link_claude_skills). Then pi's starting model and thinking level, written once per key, and
#     the shared agent hooks in Pi (the extension link and agent-shell as
#     shellPath), and the shared Pi packages (install_pi_packages: the web
#     tools). Then each user's MCP server list: ~/.agents/mcp.json is synced to
#     Claude, Codex and Pi.
while IFS=$'\t' read -r os_user; do
  id "$os_user" >/dev/null 2>&1 || continue
  install_pi_links "$os_user"
  link_claude_skills "$os_user"
  install_pi_defaults "$os_user"
  install_pi_agent_hooks "$os_user"
  install_pi_packages "$os_user"
  sync_user_mcp "$os_user"
done < <(jq -r '.accounts[].os_user' "$desired_file")

# 5d-sexies) the agent pool switch (ALL users): roster agent_pool: true points
#     the user's Claude Code and pi at the Pool, false takes that out again
#     (install_agent_pool). After 5d-ter and 5d-quinquies, which create
#     ~/.claude and ~/.pi/agent.
while IFS=$'\t' read -r os_user agent_pool; do
  id "$os_user" >/dev/null 2>&1 || continue
  install_agent_pool "$os_user" "$agent_pool"
done < <(jq -r '.accounts[] | [.os_user, (.agent_pool|tostring)] | @tsv' "$desired_file")

# 5d-septies) the Session viewer switch (ALL users, specs/006-session-viewer):
#     roster session_viewer: true writes the user's Langfuse keys for Claude
#     Code, pi and Codex on an admin run, false takes them out again
#     (install_session_viewer). After 5d-ter and 5d-quinquies, which create
#     ~/.claude and ~/.pi/agent.
while IFS=$'\t' read -r os_user session_viewer; do
  id "$os_user" >/dev/null 2>&1 || continue
  install_session_viewer "$os_user" "$session_viewer"
done < <(jq -r '.accounts[] | [.os_user, (.session_viewer|tostring)] | @tsv' "$desired_file")

# 5b) machine-wide (once, not per-user):
#     tmux session persistence: periodic snapshot + boot-time restore (reboot
#     survival for users' named claude sessions). Safe to --now: save is a
#     read-only snapshot; restore is per-session idempotent.
run systemctl enable --now tmux-persist-save.timer >/dev/null 2>&1 || true
run systemctl enable tmux-persist-restore.service >/dev/null 2>&1 || true

# 6) regenerate /etc/ttyd-user-map + /etc/ttyd-admins + the sudo grant +
#    dispatch.json from the
#    desired state (SSoT: a roster entry removed here DISAPPEARS, which is what
#    the offboarding cut relies on — and a demotion from tier: admin drops that
#    user out of $ADMINS on the next reconcile, within the hour)
if [[ "$DRY_RUN" == 1 ]]; then
  log "[dry-run] would regenerate $MAP + $ADMINS + $TTYD_SUDOERS + $ENVDIR/dispatch.json"
else
  jq -r '.ttyd_user_map' "$desired_file" > "$MAP.tmp" && install -m 0644 "$MAP.tmp" "$MAP" && rm -f "$MAP.tmp"
  jq -r '.ttyd_admins' "$desired_file" > "$ADMINS.tmp" && install -m 0644 "$ADMINS.tmp" "$ADMINS" && rm -f "$ADMINS.tmp"
  # The sudo grant, validated before it is installed. visudo -cf on the temp
  # file is the whole safety net: an invalid sudoers file is not a degraded
  # feature, it locks every user out of every sudo call on the box, including
  # the one needed to repair it.
  jq -r '.ttyd_sudoers' "$desired_file" > "$TTYD_SUDOERS.tmp"
  if visudo -cf "$TTYD_SUDOERS.tmp" >/dev/null 2>&1; then
    if ! cmp -s "$TTYD_SUDOERS.tmp" "$TTYD_SUDOERS" 2>/dev/null; then
      log "sudo grant changed; installing $TTYD_SUDOERS"
      diff -u "$TTYD_SUDOERS" "$TTYD_SUDOERS.tmp" 2>/dev/null | grep -E '^[-+]wizard' || true
    fi
    install -m 0440 -o root -g root "$TTYD_SUDOERS.tmp" "$TTYD_SUDOERS"
  else
    log "ERROR: derived sudo grant is malformed; keeping the existing $TTYD_SUDOERS"
    visudo -cf "$TTYD_SUDOERS.tmp" 2>&1 | sed 's/^/  /' || true
  fi
  rm -f "$TTYD_SUDOERS.tmp"
  jq -c '.dispatch' "$desired_file" > "$ENVDIR/dispatch.json.tmp" && install -m 0644 "$ENVDIR/dispatch.json.tmp" "$ENVDIR/dispatch.json" && rm -f "$ENVDIR/dispatch.json.tmp"
fi

# 7) the REVERSIBLE CUT for anyone who left the roster since the last reconcile.
#
# roster_engine.offboard_plan has computed these five actions since the feature
# was designed and nothing has ever applied them, so a removal left half its
# work — the map and dispatch dropped the user (step 6), while their daemons kept
# running and their login stayed open, waiting for someone to remember the
# runbook. This closes that.
#
# The diff is against a SNAPSHOT of the roster this script last applied, so each
# cut fires exactly once, on the transition, rather than every hour forever. No
# snapshot (first run after this shipped) means nothing to compare: record one and
# do nothing, which is also what makes this safe to deploy while people are using
# the box.
#
# unmap_dispatch is already done by step 6. remove_from_t3_group belongs to the
# Authentik side, which is where the removal STARTS now, so there is nothing to
# do here. revoke_cluster_rbac is deliberately not applied: T3 Users means devvm
# access, and someone off this box may still legitimately own a namespace.
# userdel_archive is never applied here, by design.
applied_snapshot="$STATEDIR/roster.applied.yaml"
if [[ -s "$applied_snapshot" ]]; then
  # Through the engine's CLI, like validate/derive — never by importing this
  # module from an inline heredoc: a module executed outside sys.modules cannot
  # resolve its own dataclass annotations, and the first cut of this failed
  # exactly that way. The failure is LOGGED rather than swallowed; a cut that
  # cannot be computed must not read as "nobody left".
  if ! cut_plan="$(python3 "$ENGINE" deprovision --old "$applied_snapshot" --new "$ROSTER")"; then
    log "WARN: could not compute the offboard diff — no cut applied this run"
    cut_plan=""
  fi
  for gone in $cut_plan; do
    # Never cut an account that is not there, and never cut root by a typo.
    id "$gone" >/dev/null 2>&1 || { log "cut: $gone has no account — nothing to do"; continue; }
    [[ "$gone" != "root" ]] || continue
    # Named in the log rather than left to `run`'s echo: every call below sends
    # its output to /dev/null (systemctl is noisy about units that were never
    # enabled), which would take the dry-run echo with it — and a dry run that
    # cannot show what it would do is not worth having.
    cut_units=("playwright-mcp@$gone.service"
               "playwright-snapshot-refresh@$gone.timer" "claude-auth-sync@$gone.timer"
               "tl-t3-sync@$gone.service")
    log "cut: $gone left the roster — disable ${cut_units[*]}; passwd -l $gone (data untouched)"
    for unit in "${cut_units[@]}"; do
      run systemctl disable --now "$unit" >/dev/null 2>&1 || true
    done
    # The T3 user service: uninstalled (the unit file only; ~/.t3 is kept), so
    # a person added back gets it reinstalled by step 5.
    if t3_user_service_available && t3u_installed "$gone"; then
      log "cut: $gone — t3 service uninstall"
      run systemctl --user -M "$gone@" disable --now agent-inbox-deliver.service >/dev/null 2>&1 || true
      [[ "$DRY_RUN" == 1 ]] || t3u_as "$gone" "$(t3u_cli "$gone")" service uninstall --base-dir "$(t3u_home "$gone")/.t3" >/dev/null 2>&1 || true
    fi
    run passwd -l "$gone" >/dev/null 2>&1 || true
    log "cut: $gone done — account, home, clones, ports and Vault backups all kept"
  done
fi
# Record what this run applied, for the next run's diff. Written LAST so a failed
# reconcile does not claim credit for a state it never reached.
if [[ "$DRY_RUN" == 1 ]]; then
  log "[dry-run] would snapshot the applied roster -> $applied_snapshot"
else
  install -m 0644 "$ROSTER" "$applied_snapshot"
fi

# 8) skills on a rebuilt box: claude-skills-update once, after every user's
#    agent state is back (start_skills_update_once).
start_skills_update_once $(jq -r '.accounts[].os_user' "$desired_file")

log "reconcile complete ($([[ "$DRY_RUN" == 1 ]] && echo DRY-RUN || echo applied))"
