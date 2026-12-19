#!/usr/bin/env bash
# Checks the three steps t3-provision-users.sh runs so a rebuilt devvm gets each
# user's own state back (docs/plans/2026-11-11-disposable-devvm.md):
#   restore_user_credentials  the Vault-held credential files (workstation-creds)
#   install_vault_token_renew the renewer, its user units and a first token
#   install_user_dotfiles     chezmoi init --apply from the roster's dotfiles repo
#   install_agent_keys        the memory and pages keys in ~/.config/agents/keys.env
#   install_admin_infra_clone the admin's ~/code/infra, which the daily run reads
#   stage_shared_auth         the shared Codex login and the chrome hub configs
# and that an admin VAULT_TOKEN the run is given reaches only the vault CLI,
# never a command run as a user (take_admin_vault_token, vault_admin).
#
# Run: bash scripts/test-t3-provision-creds.sh
#
# Pulls the functions out of the script by name and runs them against a temp
# home, with stand-ins for runuser, vault, systemctl, loginctl, curl and
# getent that record what they were asked to do.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }
ok() { if "${@:2}"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; fi; }
no() { if "${@:2}"; then fail=$((fail+1)); echo "FAIL: $1"; else pass=$((pass+1)); fi; }

extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
for fn in take_admin_vault_token vault_admin mkdir_as write_as repo_url restore_user_credentials install_vault_token_renew install_user_dotfiles dotfiles_apply install_agent_keys keys_env_readers_live mint_api_key mint_memory_key install_admin_infra_clone stage_shared_auth; do
  eval "$(extract "$fn")"
  declare -F "$fn" >/dev/null || { echo "FAIL: $fn not found in $SCRIPT"; exit 1; }
done

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
CALLS="$tmp/calls"; : > "$CALLS"
export CALLS
# runuser notes the VAULT_TOKEN it was handed: a user's processes must never get one.
printf '#!/usr/bin/env bash\necho "runuser VAULT_TOKEN=${VAULT_TOKEN:-<unset>}" >> "$CALLS.runuser"\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
cat > "$tmp/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
[[ "$*" == *is-enabled* ]] && exit 1
exit 0
EOF
cat > "$tmp/bin/loginctl" <<'EOF'
#!/usr/bin/env bash
echo "loginctl $*" >> "$CALLS"
[[ "$1" == show-user ]] && echo "Linger=no"
exit 0
EOF
cat > "$tmp/bin/vault" <<'EOF'
#!/usr/bin/env bash
echo "vault $*" >> "$CALLS"
echo "vault VAULT_TOKEN=${VAULT_TOKEN:-<unset>}" >> "$CALLS.vault"
[[ -n "${FAKE_VAULT_DENY:-}" ]] && exit 2
# With FAKE_VAULT_STATE set, secret/claude-memory is a versioned KV v2 secret kept in
# that directory: kv get -format=json reads it, kv patch -cas=N writes api_keys from
# stdin only when N is the current version. FAKE_VAULT_RACE makes the first patch lose
# to a concurrent writer, the way a second provisioner run would.
# secret/pages-publish works the same way from $FAKE_VAULT_STATE/pages-publish.
for sp in claude-memory pages-publish; do
  [[ -n "${FAKE_VAULT_STATE:-}" && "$*" == *secret/$sp* ]] || continue
  st="$FAKE_VAULT_STATE"; [[ "$sp" == pages-publish ]] && st="$FAKE_VAULT_STATE/pages-publish"
  [[ "$*" == "kv get -field=api_keys secret/$sp" ]] && { cat "$st/api_keys"; exit 0; }
  if [[ "$*" == "kv get -format=json secret/$sp" ]]; then
    jq -n --rawfile k "$st/api_keys" --argjson v "$(cat "$st/version")" '{data: {data: {api_keys: $k}, metadata: {version: $v}}}'
    exit 0
  fi
  if [[ "$1 $2" == "kv patch" && "$4 $5" == "secret/$sp api_keys=-" ]]; then
    if [[ -n "${FAKE_VAULT_RACE:-}" && ! -e "$st/raced" ]]; then
      touch "$st/raced"; echo $(( $(cat "$st/version") + 1 )) > "$st/version"
      echo "check-and-set parameter did not match the current version" >&2; exit 2
    fi
    [[ "$3" == "-cas=$(cat "$st/version")" ]] || { echo "cas mismatch" >&2; exit 2; }
    cat > "$st/api_keys"; echo $(( $(cat "$st/version") + 1 )) > "$st/version"; exit 0
  fi
done
[[ "$*" == "kv get -field=api_keys secret/claude-memory" ]] && { printf '{"%s":"mem-key-1","other":"x"}' "$(id -un)"; exit 0; }
[[ "$*" == "kv get -field=api_keys secret/pages-publish" ]] && { printf '{"%s":"pages-key-1"}' "$(id -un)"; exit 0; }
[[ "$*" == "kv get -field=codex_shared_auth_json secret/workstation" ]] && { printf '{"tokens":"codex-login-1"}\n'; exit 0; }
[[ "$1 $2" == "token lookup" ]] && exit 0
[[ "$1 $2" == "token create" ]] && { echo "s.minted-token"; exit 0; }
exit 0
EOF
# git clones by making the target's .git, or fails when FAKE_GIT_FAIL is set.
cat > "$tmp/bin/git" <<'GIT'
#!/usr/bin/env bash
echo "git $*" >> "$CALLS"
[[ -n "${FAKE_GIT_FAIL:-}" ]] && exit 128
if [[ " $* " == *" clone "* ]]; then for a in "$@"; do last="$a"; done; mkdir -p "$last/.git"; fi
exit 0
GIT
for b in chgrp groupadd; do printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\n' "$b" > "$tmp/bin/$b"; done
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
# the chezmoi installer: writes a fake binary where -b says; its init leaves a
# source with a .git in it, as a real clone does
cat <<'SH'
while [ $# -gt 0 ]; do case "$1" in -b) b="$2"; shift;; esac; shift; done
mkdir -p "$b"; printf '#!/bin/sh\necho "chezmoi $*" >> "$CALLS"\nmkdir -p "$HOME/.local/share/chezmoi/.git"\n[ "$1" = managed ] && printf ".zshrc\\n.claude\\n.claude/settings.json\\n.claude/CLAUDE.md\\n"\nexit 0\n' > "$b/chezmoi"; chmod +x "$b/chezmoi"
SH
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

LOG="$tmp/log"; : > "$LOG"
log() { echo "$*" >> "$LOG"; }
logged() { grep -qF -- "$1" "$LOG"; }
home="$tmp/home"; mkdir -p "$home"
TEST_HOME="$home"
getent() { echo "u:x:$(id -u):$(id -g)::$TEST_HOME:/bin/sh"; }
DRY_RUN=0
FORGEJO_BASE="https://forgejo.example.invalid"
CHEZMOI_VERSION=v2.69.3
me="$(id -un)"

# --- take_admin_vault_token ---------------------------------------------------
export VAULT_TOKEN=s.admin-test; take_admin_vault_token
eq "the admin token is kept in the script's own variable" "s.admin-test" "$ADMIN_VAULT_TOKEN"
eq "and taken out of the environment" "" "$(printenv VAULT_TOKEN)"
take_line="$(grep -n '^take_admin_vault_token$' "$SCRIPT" | head -1 | cut -d: -f1)"
first_user_cmd="$(grep -n 'fetch --quiet origin master' "$SCRIPT" | head -1 | cut -d: -f1)"
ok "the script takes the token before it first runs anything as a user" test "${take_line:-99999}" -lt "${first_user_cmd:-0}"
ok "the self-deploy re-exec hands the token on without putting it in argv" \
  grep -q 'export VAULT_TOKEN="\$ADMIN_VAULT_TOKEN"' "$SCRIPT"
ok "the deployed files are extracted on the self-deployed pass too" test \
  "$(grep -n '^committed scripts/workstation/workstation-creds.sh' "$SCRIPT" | cut -d: -f1)" -gt \
  "$(grep -n '^if \[\[ -z "\${T3_PROVISION_SELF_DEPLOYED:-}" \]\]; then$' "$SCRIPT" | head -1 | cut -d: -f1)"
no "no function calls the vault CLI directly" grep -qE '(^|[^_a-z-])vault (token|kv) ' <(grep -v '^ *#' "$SCRIPT" | grep -v 'log "')

# --- restore_user_credentials ------------------------------------------------
CREDS_SRC="$tmp/creds.sh"
printf '#!/usr/bin/env bash\necho "creds $*" >> "$CALLS"\necho "creds VAULT_TOKEN=${VAULT_TOKEN:-<unset>}" >> "$CALLS.vault"\necho "workstation-creds: $2 restored 3, kept 0, skipped 0"\n' > "$CREDS_SRC"
FAKE_VAULT_DENY=1 restore_user_credentials "$me"
FAKE_VAULT_DENY=1 restore_user_credentials other
no "without a Vault token nothing is restored" grep -q '^creds ' "$CALLS"
eq "the skip is logged once per run, not per user" "1" "$(grep -c 'credential restore skipped' "$LOG")"
unset CREDS_NO_VAULT_LOGGED
restore_user_credentials "$me"
ok "with a Vault token it restores that user" grep -qx "creds restore $me" "$CALLS"
ok "workstation-creds gets the admin token" grep -qx "creds VAULT_TOKEN=s.admin-test" "$CALLS.vault"
ok "its summary reaches the log" logged "restored 3, kept 0, skipped 0"
: > "$CALLS"; DRY_RUN=1 restore_user_credentials "$me" >/dev/null; DRY_RUN=0
no "a dry run restores nothing" grep -q '^creds ' "$CALLS"

# --- install_vault_token_renew ---------------------------------------------
VTR_SRC="$tmp/vtr.sh"; VTR_SERVICE="$tmp/vtr.service"; VTR_TIMER="$tmp/vtr.timer"
cat > "$VTR_SRC" <<EOF
#!/usr/bin/env bash
vtr_resolve_config() {
  case "\${1:-}" in
    $me) VTR_MINT_POLICIES=(pol-a pol-b) ;;
    *) return 1 ;;
  esac
}
EOF
printf '[Service]\nExecStart=%%h/.local/bin/vault-token-renew\n' > "$VTR_SERVICE"
printf '[Timer]\nOnCalendar=daily\n' > "$VTR_TIMER"
: > "$CALLS"; : > "$LOG"
install_vault_token_renew someone-unmapped
ok "a user the renewer has no scope for is skipped" logged "no token scope for someone-unmapped"
no "and nothing is installed for them" grep -q 'systemctl' "$CALLS"

install_vault_token_renew "$me"
ok "the renewer is installed" cmp -s "$VTR_SRC" "$home/.local/bin/vault-token-renew"
eq "the renewer is executable" "755" "$(stat -c %a "$home/.local/bin/vault-token-renew")"
ok "the service unit is installed" cmp -s "$VTR_SERVICE" "$home/.config/systemd/user/vault-token-renew.service"
ok "the timer unit is installed" cmp -s "$VTR_TIMER" "$home/.config/systemd/user/vault-token-renew.timer"
ok "linger is turned on so the timer runs logged out" grep -qx "loginctl enable-linger $me" "$CALLS"
ok "the timer is enabled" grep -q 'systemctl --user enable --now vault-token-renew.timer' "$CALLS"
ok "a missing token is minted with the renewer's policies" \
  grep -q -- "vault token create -orphan -period=768h -policy=pol-a -policy=pol-b -display-name=devvm-$me -field=token" "$CALLS"
eq "the token lands in ~/.vault-token" "s.minted-token" "$(cat "$home/.vault-token")"
eq "the token file is private" "600" "$(stat -c %a "$home/.vault-token")"

: > "$CALLS"
install_vault_token_renew "$me"
no "an existing token is never re-minted" grep -q 'token create' "$CALLS"
rm "$home/.vault-token"; : > "$CALLS"; : > "$LOG"
FAKE_VAULT_DENY=1 install_vault_token_renew "$me"
no "without admin Vault access no token is written" test -e "$home/.vault-token"
ok "and that is logged" logged "no ~/.vault-token for $me"

# --- install_user_dotfiles -------------------------------------------------
: > "$CALLS"; : > "$LOG"
install_user_dotfiles "$me" "-"
eq "no dotfiles repo, nothing happens" "" "$(cat "$CALLS")"

install_user_dotfiles "$me" viktor/dot_files
ok "chezmoi is installed at the pinned version when missing" grep -q '^curl ' "$CALLS"
ok "the binary lands in ~/.local/bin" test -x "$home/.local/bin/chezmoi"
ok "init clones the roster repo without applying it" \
  grep -qxF "chezmoi init --no-tty https://forgejo.example.invalid/viktor/dot_files.git" "$CALLS"
ok "everything outside ~/.claude and ~/.codex is applied, skipping encrypted entries" \
  grep -qxF "chezmoi apply --force --no-tty --keep-going --exclude=encrypted $home/.zshrc" "$CALLS"
ok "inside ~/.claude only links and directories are applied: the session store restores its files" \
  grep -qxF "chezmoi apply --force --no-tty --keep-going --exclude=encrypted,files $home/.claude" "$CALLS"
no "~/.codex is not named when the source has nothing there" grep -qF "$home/.codex" "$CALLS"
ok "the user manager reloads the new units" grep -q 'systemctl --user daemon-reload' "$CALLS"

: > "$CALLS"
install_user_dotfiles "$me" viktor/dot_files
no "an existing chezmoi source is never re-initialised" grep -q 'chezmoi init' "$CALLS"

mv "$home/.local/share/chezmoi" "$tmp/chezmoi-src"; mkdir -p "$home/.local/share/chezmoi"; : > "$CALLS"; : > "$LOG"
install_user_dotfiles "$me" viktor/dot_files
ok "an empty source, left by a failed first init, is retried" grep -q 'chezmoi init' "$CALLS"
ok "and the retry is logged" logged "retrying dotfiles for $me"
rm -rf "$home/.local/share/chezmoi"; cp "$home/.local/bin/chezmoi" "$tmp/chezmoi-good"
printf '#!/bin/sh\necho "chezmoi $*" >> "$CALLS"\nmkdir -p "$HOME/.local/share/chezmoi"\nexit 1\n' > "$home/.local/bin/chezmoi"
: > "$CALLS"; : > "$LOG"
install_user_dotfiles "$me" viktor/dot_files
ok "a failed init is logged" logged "finished with errors"
no "and leaves no empty source behind, so the next run retries" test -e "$home/.local/share/chezmoi"
cp "$tmp/chezmoi-good" "$home/.local/bin/chezmoi"
mkdir -p "$home/.local/share/chezmoi"; echo keep > "$home/.local/share/chezmoi/dot_zshrc"; : > "$CALLS"
install_user_dotfiles "$me" viktor/dot_files
no "a source with files in it is never re-initialised" grep -q 'chezmoi init' "$CALLS"
eq "and is left as it was" "keep" "$(cat "$home/.local/share/chezmoi/dot_zshrc")"

# --- install_admin_infra_clone ---------------------------------------------
FORGEJO_INFRA_REMOTE="https://forgejo.example.invalid/viktor/infra.git"
: > "$CALLS"; : > "$LOG"
install_admin_infra_clone "$me"
ok "a missing ~/code/infra is cloned from public Forgejo" \
  grep -qx "git clone --quiet $FORGEJO_INFRA_REMOTE $home/code/infra" "$CALLS"
ok "the clone gets the forgejo remote the land flow pushes to" \
  grep -qx "git -C $home/code/infra remote add forgejo $FORGEJO_INFRA_REMOTE" "$CALLS"
eq "~/code is made like the live one, setgid for code-shared" "2770" "$(stat -c %a "$home/code")"
ok "~/code is handed to code-shared" grep -qx "chgrp code-shared $home/code" "$CALLS"
ok "the clone is logged as locked until an admin run unlocks it" logged "a run with an admin Vault token unlocks it"
: > "$CALLS"
install_admin_infra_clone "$me"
no "an existing ~/code/infra is never touched" grep -q '^git ' "$CALLS"
rm -rf "$home/code"; mkdir -p "$home/code/.git"; : > "$CALLS"
install_admin_infra_clone "$me"
no "nor a ~/code that is itself the clone" grep -q '^git ' "$CALLS"
rm -rf "$home/code"; : > "$CALLS"; : > "$LOG"
FAKE_GIT_FAIL=1 install_admin_infra_clone "$me"
ok "a failed clone is a warning, retried on the next run" logged "clone of infra failed"
rm -rf "$home/code"; : > "$CALLS"
DRY_RUN=1 install_admin_infra_clone "$me" >/dev/null; DRY_RUN=0
no "a dry run clones nothing" grep -q '^git ' "$CALLS"
ok "the admin tier gets the clone in the account loop" grep -q '\[\[ "$tier" == admin \]\] && install_admin_infra_clone "$os_user"' "$SCRIPT"

# --- stage_shared_auth -----------------------------------------------------
CODEX_SHARED_DIR="$tmp/opt/codex-shared"; ENVDIR="$tmp/etc-t3"; mkdir -p "$ENVDIR" "$tmp/opt"
HUBS_MAP="$tmp/chrome-hubs.json"; printf '{"%s":{"vault_path":"chrome-x","host":"h","namespace":"n"}}\n' "$me" > "$HUBS_MAP"
HUBS_SRC="$tmp/stage-hubs.sh"
cat > "$HUBS_SRC" <<'HUBS'
#!/usr/bin/env bash
echo "hubs VAULT_TOKEN=${VAULT_TOKEN:-<unset>}" >> "$CALLS.vault"
echo "hubs $CHROME_HUBS_MAP $CHROME_HUBS_OUT" >> "$CALLS"
for u in $(jq -r 'keys[]' "$CHROME_HUBS_MAP"); do echo '{"read_token":"r"}' > "$CHROME_HUBS_OUT/chrome-hub-$u.json"; echo "staged $u"; done
HUBS
: > "$CALLS"; : > "$LOG"
FAKE_VAULT_DENY=1 stage_shared_auth
no "without an admin token the Codex login is not written" test -e "$CODEX_SHARED_DIR/auth.json"
no "nor are the hub configs" grep -q '^hubs ' "$CALLS"
ok "and the skip is logged" logged "shared login staging skipped"
: > "$CALLS"; : > "$CALLS.vault"; : > "$LOG"
stage_shared_auth
eq "the Codex login comes from secret/workstation" '{"tokens":"codex-login-1"}' "$(cat "$CODEX_SHARED_DIR/auth.json")"
eq "the login is readable by the group only" "660" "$(stat -c %a "$CODEX_SHARED_DIR/auth.json")"
eq "its directory is setgid and closed to others" "2770" "$(stat -c %a "$CODEX_SHARED_DIR")"
ok "the directory belongs to codex-shared" grep -qx "chgrp codex-shared $CODEX_SHARED_DIR" "$CALLS"
ok "the hub staging script runs with the map and the t3-serve dir" grep -qx "hubs $HUBS_MAP $ENVDIR" "$CALLS"
ok "the hub staging script, run as root, gets the admin token" grep -qx "hubs VAULT_TOKEN=s.admin-test" "$CALLS.vault"
ok "its hub config is staged" test -s "$ENVDIR/chrome-hub-$me.json"
no "no secret value reaches the log" grep -q 'codex-login-1' "$LOG"
no "no temp file is left in the shared directory" compgen -G "$CODEX_SHARED_DIR/.auth.json.*"
: > "$CALLS"
stage_shared_auth
eq "with everything in place nothing is asked of Vault" "" "$(cat "$CALLS")"
echo '{"tokens":"newer-on-the-box"}' > "$CODEX_SHARED_DIR/auth.json"; rm "$ENVDIR/chrome-hub-$me.json"; : > "$CALLS"
stage_shared_auth
eq "a Codex login already there is never replaced" '{"tokens":"newer-on-the-box"}' "$(cat "$CODEX_SHARED_DIR/auth.json")"
ok "while a missing hub config is still staged" test -s "$ENVDIR/chrome-hub-$me.json"
ok "the step runs after the restore and before the account loop" test \
  "$(grep -n '^stage_shared_auth$' "$SCRIPT" | cut -d: -f1)" -lt "$(grep -n '^# 4) per-account' "$SCRIPT" | cut -d: -f1)"

# --- keys_env_readers_live ------------------------------------------------------
# settings.json keeps its keys until everything that used them there reads
# keys.env instead: the homelab binary, both shell wrappers and auto-learn. The
# 04:30 run self-deploys the provisioner before an admin applies the playbook.
readers="$tmp/readers"; mkdir -p "$readers/libexec"
printf '#!/bin/sh\necho "no memory API key — set MEMORY_API_KEY, or add it to $HOME/.config/agents/keys.env" >&2\nexit 1\n' > "$readers/homelab"
chmod +x "$readers/homelab"
for f in "$readers/claude-command-scope" "$readers/libexec/agent-shell" "$readers/libexec/auto-learn.py"; do
  echo '# reads ~/.config/agents/keys.env' > "$f"
done
export HOMELAB_BIN="$readers/homelab" CLAUDE_COMMAND_SCOPE="$readers/claude-command-scope" AGENT_HOOKS_DIR="$readers/libexec"
ok "every reader is live" keys_env_readers_live
printf '#!/bin/sh\necho "no memory API key — set CLAUDE_MEMORY_API_KEY (or MEMORY_API_KEY)" >&2\nexit 1\n' > "$readers/homelab"
no "an old homelab binary is not a reader" keys_env_readers_live
printf '#!/bin/sh\necho "no memory API key — set MEMORY_API_KEY, or add it to $HOME/.config/agents/keys.env" >&2\nexit 1\n' > "$readers/homelab"
echo '# old' > "$readers/libexec/agent-shell"
no "an old agent-shell is not a reader" keys_env_readers_live
echo '# reads ~/.config/agents/keys.env' > "$readers/libexec/agent-shell"
mv "$readers/claude-command-scope" "$readers/ccs.away"
no "a missing claude-command-scope is not a reader" keys_env_readers_live
mv "$readers/ccs.away" "$readers/claude-command-scope"
for f in "$DIR/../playbooks/files/devvm/claude-command-scope" "$DIR/workstation/agent-hooks/agent-shell" \
         "$DIR/workstation/agent-hooks/auto-learn.py"; do
  ok "the repo's ${f##*/} names keys.env, so the gate can open" grep -qF 'config/agents/keys.env' "$f"
done

# --- install_agent_keys -----------------------------------------------------
# The keys live in ~/.config/agents/keys.env (0600, written as the user), which
# homelab reads. A user's settings.json env block held them until 2026-12-19:
# its values are copied first and read back, and only then removed from
# settings.json, never while keys.env lacks one of them (plan P3, D6). The
# 04:30 run has no Vault token, so the move must work without one.
keys="$home/.config/agents/keys.env"
settings="$home/.claude/settings.json"; mkdir -p "$home/.claude"
printf '{"env":{"MEMORY_API_KEY":"mem-old","CLAUDE_MEMORY_API_KEY":"mem-old","MEMORY_API_URL":"https://claude-memory.viktorbarzin.me","CLAUDE_MEMORY_API_URL":"https://claude-memory.viktorbarzin.me","PAGES_API_KEY":"pages-old","STATUSLINE_X":"1"},"fastMode":true}\n' > "$settings"
chmod 600 "$settings"
: > "$CALLS"; : > "$LOG"
FAKE_VAULT_DENY=1 install_agent_keys "$me"
eq "without Vault: the settings.json keys move to keys.env" \
  $'MEMORY_API_KEY=mem-old\nMEMORY_API_URL=https://claude-memory.viktorbarzin.me\nPAGES_API_KEY=pages-old' \
  "$(grep -v '^#' "$keys")"
eq "keys.env is 0600" "600" "$(stat -c %a "$keys")"
eq "its directory is 0700" "700" "$(stat -c %a "$home/.config/agents")"
ok "keys.env holds them before settings.json is touched" grep -q '^PAGES_API_KEY=pages-old$' "$keys"
eq "the agent-tool keys leave settings.json, the rest stays" '{"STATUSLINE_X":"1"} true' \
  "$(jq -c '.env' "$settings") $(jq -c '.fastMode' "$settings")"
eq "settings.json stays private" "600" "$(stat -c %a "$settings")"
ok "the move is logged by name" logged "PAGES_API_KEY"
no "a key value never reaches the log" grep -qE 'mem-old|pages-old' "$LOG"
no "nothing was asked of Vault" grep -q '^vault kv' "$CALLS"

: > "$LOG"; cp "$keys" "$tmp/keys.before"
install_agent_keys "$me"
ok "a second run changes nothing" cmp -s "$tmp/keys.before" "$keys"
eq "and logs nothing" "" "$(cat "$LOG")"

# Before the playbook installed the readers: copied, never stripped.
printf '{"env":{"PAGES_API_KEY":"pages-wait"}}\n' > "$settings"; rm -f "$keys"; : > "$LOG"
echo '# old' > "$readers/libexec/auto-learn.py"
FAKE_VAULT_DENY=1 install_agent_keys "$me"
eq "readers not live: the key is copied" "pages-wait" "$(sed -n 's/^PAGES_API_KEY=//p' "$keys")"
eq "readers not live: settings.json keeps it" '{"PAGES_API_KEY":"pages-wait"}' "$(jq -c .env "$settings")"
ok "readers not live: says why" logged "until the playbook installs"
echo '# reads ~/.config/agents/keys.env' > "$readers/libexec/auto-learn.py"
FAKE_VAULT_DENY=1 install_agent_keys "$me"
eq "readers live: the next run strips it" '{}' "$(jq -c .env "$settings")"

# A key in settings.json that keys.env holds with another value is not
# stripped: the file is not complete, so nothing leaves settings.json.
printf 'MEMORY_API_KEY=mem-new\n' > "$keys"; chmod 600 "$keys"
printf '{"env":{"MEMORY_API_KEY":"mem-old","PAGES_API_KEY":"pages-old"}}\n' > "$settings"
: > "$LOG"
FAKE_VAULT_DENY=1 install_agent_keys "$me"
eq "a value already in keys.env is never replaced" "mem-new" "$(sed -n 's/^MEMORY_API_KEY=//p' "$keys")"
eq "a missing one is still copied" "pages-old" "$(sed -n 's/^PAGES_API_KEY=//p' "$keys")"
eq "a disagreeing key keeps settings.json as it was" '{"MEMORY_API_KEY":"mem-old","PAGES_API_KEY":"pages-old"}' "$(jq -c .env "$settings")"
ok "and says why" logged "WARN"

# A user with no keys anywhere, and an admin run: keys come from Vault.
rm -f "$keys" "$settings"
: > "$CALLS"; : > "$LOG"
install_agent_keys "$me"
eq "a missing memory key comes from secret/claude-memory" "mem-key-1" "$(sed -n 's/^MEMORY_API_KEY=//p' "$keys")"
eq "a missing pages key comes from secret/pages-publish" "pages-key-1" "$(sed -n 's/^PAGES_API_KEY=//p' "$keys")"
no "no settings.json is made for it" test -e "$settings"
no "a key value never reaches the log" grep -qE 'mem-key-1|pages-key-1' "$LOG"
: > "$CALLS"
install_agent_keys "$me"
no "with every key present Vault is not asked" grep -q '^vault kv' "$CALLS"

rm -f "$keys"; : > "$LOG"
FAKE_VAULT_DENY=1 install_agent_keys "$me"
no "without Vault and without old keys nothing is written" test -e "$keys"
ok "and the missing key is warned about" logged "WARN: $me has no MEMORY_API_KEY"

chmod 644 "$keys" 2>/dev/null; printf 'MEMORY_API_KEY=m\nPAGES_API_KEY=p\n' > "$keys"; chmod 644 "$keys"
install_agent_keys "$me"
eq "a keys.env others can read is made 0600" "600" "$(stat -c %a "$keys")"

DRY_RUN=1; rm -f "$keys"; out="$(install_agent_keys "$me")"; DRY_RUN=0
no "dry run: nothing is written" test -e "$keys"
ok "dry run: says what it would do" grep -q '\[dry-run\] agent keys' <<<"$out"

: > "$LOG"
TEST_HOME="$tmp/nohome" install_agent_keys "$me"
eq "a user without a home is left alone" "" "$(cat "$LOG")"

# --- mint_memory_key ----------------------------------------------------------
vs="$tmp/vault-state"; mkdir -p "$vs"
fresh_vault() { printf '%s' "$1" > "$vs/api_keys"; echo 11 > "$vs/version"; rm -f "$vs/raced"; }
fresh_vault '{"wizard":"w-key","muse":{"key":"m-key","scope":"external"}}'; : > "$LOG"
minted="$(FAKE_VAULT_STATE="$vs" mint_memory_key ivan)"
ok "a minted key is 64 hex characters" grep -qxE '[0-9a-f]{64}' <<< "$minted"
eq "the key lands in Vault under the user" "$minted" "$(jq -r .ivan "$vs/api_keys")"
eq "every other entry is kept, scoped ones too" '"w-key" "external"' "$(jq -c '.wizard, .muse.scope' "$vs/api_keys" | paste -sd' ')"
eq "the write used check-and-set on the version it read" "12" "$(cat "$vs/version")"
no "the key never reaches the log" grep -qF "$minted" "$LOG"
ok "the mint is logged by user name" logged "ivan"
again="$(FAKE_VAULT_STATE="$vs" mint_memory_key ivan)"
eq "a user who has a key gets it back, not a new one" "$minted" "$again"
eq "and Vault is not written again" "12" "$(cat "$vs/version")"
fresh_vault '{"wizard":"w-key"}'
raced="$(FAKE_VAULT_STATE="$vs" FAKE_VAULT_RACE=1 mint_memory_key ivan)"
eq "a lost check-and-set is retried on a fresh read" "$raced" "$(jq -r .ivan "$vs/api_keys")"
ok "a user id the service would refuse is never minted" test -z "$(FAKE_VAULT_STATE="$vs" mint_memory_key group:shop || true)"
eq "so Vault holds no group: entry" "null" "$(jq -r '."group:shop"' "$vs/api_keys")"
fresh_vault 'not json'
ok "a map that is not JSON is left alone" test -z "$(FAKE_VAULT_STATE="$vs" mint_memory_key ivan || true)"
eq "byte for byte" "not json" "$(cat "$vs/api_keys")"

# The script's real log() prints to stdout, and the caller captures stdout as the key.
# The file-writing log() above hides that, so these two cases use the real one.
fresh_vault '{"wizard":"w-key"}'
printed="$(log() { echo "[t3-provision] $*"; }; FAKE_VAULT_STATE="$vs" mint_memory_key ivan 2>/dev/null)"
is_key() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }  # the whole string, not one line of it
ok "with the real log, stdout carries only the key" is_key "$printed"
fresh_vault '{"someone-else":"x"}'; rm -f "$keys"; printf '{"env":{"PAGES_API_KEY":"p"}}\n' > "$settings"
( log() { echo "[t3-provision] $*"; }; FAKE_VAULT_STATE="$vs" install_agent_keys "$me" >/dev/null 2>&1 )
ok "with the real log, keys.env gets a one-line key" is_key "$(sed -n 's/^MEMORY_API_KEY=//p' "$keys")"

# --- mint_api_key for pages ----------------------------------------------------
mkdir -p "$vs/pages-publish"; printf '{"wizard":"p-w"}' > "$vs/pages-publish/api_keys"; echo 3 > "$vs/pages-publish/version"
: > "$LOG"
pk="$(FAKE_VAULT_STATE="$vs" mint_api_key secret/pages-publish ivan)"
ok "a minted pages key is 64 hex characters" is_key "$pk"
eq "it lands in secret/pages-publish under the user" "$pk" "$(jq -r .ivan "$vs/pages-publish/api_keys")"
eq "the other pages keys are kept" "p-w" "$(jq -r .wizard "$vs/pages-publish/api_keys")"
no "the pages key never reaches the log" grep -qF "$pk" "$LOG"

# install_agent_keys mints when Vault has no key for the user, memory and pages
fresh_vault '{"someone-else":"w-key"}'; printf '{"someone-else":"p-w"}' > "$vs/pages-publish/api_keys"
rm -f "$keys" "$settings"; : > "$LOG"
FAKE_VAULT_STATE="$vs" install_agent_keys "$me"
eq "a user with no memory key gets a minted one in keys.env" "$(jq -r --arg u "$me" '.[$u]' "$vs/api_keys")" "$(sed -n 's/^MEMORY_API_KEY=//p' "$keys")"
eq "and a minted pages key (Ivan had none)" "$(jq -r --arg u "$me" '.[$u]' "$vs/pages-publish/api_keys")" "$(sed -n 's/^PAGES_API_KEY=//p' "$keys")"
ok "both are 64 hex characters" is_key "$(sed -n 's/^PAGES_API_KEY=//p' "$keys")"
ok "both are 64 hex characters (memory)" is_key "$(sed -n 's/^MEMORY_API_KEY=//p' "$keys")"
no "neither reaches the log" grep -qE "$(sed -n 's/^[A-Z_]*=//p' "$keys" | paste -sd'|')" "$LOG"

# --- the admin token reaches only the vault CLI ------------------------------
ok "the vault CLI was given the admin token" grep -qx "vault VAULT_TOKEN=s.admin-test" "$CALLS.vault"
ok "commands did run as the user" grep -q '^runuser ' "$CALLS.runuser"
no "no command run as a user ever got the admin token" grep -q 's.admin-test' "$CALLS.runuser"

echo "t3-provision creds: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
