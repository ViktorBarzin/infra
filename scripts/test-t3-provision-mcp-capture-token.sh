#!/usr/bin/env bash
# Checks ensure_mcp_capture_token, the t3-provision-users.sh step that mints
# the devvm's own Vault token for claude-sessions-mcp-capture.service: it
# mints only on an admin pass and only when the file is missing or its token
# is dead, writes the file 0600, passes tokens in the environment and never
# on the command line, and logs a failed mint without stopping the run.
#
# Run: bash scripts/test-t3-provision-mcp-capture-token.sh
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$DIR/t3-provision-users.sh"

pass=0 fail=0
eq() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1 (want [$2] got [$3])"; fi; }

extract() {
  awk -v name="$1" '$0 ~ "^"name"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SCRIPT"
}
eval "$(extract ensure_mcp_capture_token)"
eval "$(extract vault_admin)"
declare -F ensure_mcp_capture_token >/dev/null || { echo "FAIL: ensure_mcp_capture_token not found in $SCRIPT"; exit 1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
log() { echo "[t3-provision] $*" >> "$tmp/log"; }
export CALLS="$tmp/calls"
# A fake vault: tokens "admin" and "good" are valid; create mints "minted"
# unless FAKE_CREATE=fail.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/vault" <<'STUB'
#!/usr/bin/env bash
echo "$* token=${VAULT_TOKEN:-none}" >> "$CALLS"
case "$1 $2" in
  "token lookup") [[ "${VAULT_TOKEN:-}" == admin || "${VAULT_TOKEN:-}" == good ]] ;;
  "token create")
    [[ "${VAULT_TOKEN:-}" == admin ]] || { echo "permission denied" >&2; exit 2; }
    [[ "${FAKE_CREATE:-}" == fail ]] && { echo "Error: role not found" >&2; exit 2; }
    echo minted ;;
esac
STUB
chmod +x "$tmp/bin/vault"
PATH="$tmp/bin:$PATH"
DRY_RUN=0
MCP_CAPTURE_TOKEN_FILE="$tmp/state/mcp-capture.vault-token"
reset() { rm -rf "$tmp/state" "$CALLS" "$tmp/log"; touch "$CALLS" "$tmp/log"; }

# The daily run: no admin token, no file -> nothing minted, nothing logged.
reset; ADMIN_VAULT_TOKEN=""
ensure_mcp_capture_token
eq "no admin token: no file" "no" "$([[ -e $MCP_CAPTURE_TOKEN_FILE ]] && echo yes || echo no)"
eq "no admin token: no create" "0" "$(grep -c 'token create' "$CALLS")"
eq "no admin token: quiet" "" "$(cat "$tmp/log")"

# An admin pass with no file -> minted through the role, 0600, token in env.
reset; ADMIN_VAULT_TOKEN=admin
ensure_mcp_capture_token
eq "admin pass: token written" "minted" "$(cat "$MCP_CAPTURE_TOKEN_FILE" 2>/dev/null)"
eq "admin pass: mode 600" "600" "$(stat -c %a "$MCP_CAPTURE_TOKEN_FILE" 2>/dev/null)"
eq "admin pass: through the role" "1" "$(grep -c 'token create -role=devvm-mcp-capture .* token=admin' "$CALLS")"
eq "admin pass: no token on argv" "0" "$(grep -cE 'create.*(admin|minted).* token=' <(sed 's/ token=[^ ]*$//' "$CALLS"))"

# A valid file -> left alone, even on an admin pass.
reset; mkdir -p "$tmp/state"; echo good > "$MCP_CAPTURE_TOKEN_FILE"
ensure_mcp_capture_token
eq "valid token: kept" "good" "$(cat "$MCP_CAPTURE_TOKEN_FILE")"
eq "valid token: no create" "0" "$(grep -c 'token create' "$CALLS")"

# A dead token -> replaced on an admin pass.
reset; mkdir -p "$tmp/state"; echo dead > "$MCP_CAPTURE_TOKEN_FILE"
ensure_mcp_capture_token
eq "dead token: replaced" "minted" "$(cat "$MCP_CAPTURE_TOKEN_FILE")"

# A failed mint -> logged, file untouched, the run goes on (returns 0).
reset; mkdir -p "$tmp/state"; echo dead > "$MCP_CAPTURE_TOKEN_FILE"; export FAKE_CREATE=fail
ensure_mcp_capture_token; rc=$?
unset FAKE_CREATE
eq "failed mint: returns 0" "0" "$rc"
eq "failed mint: file kept" "dead" "$(cat "$MCP_CAPTURE_TOKEN_FILE")"
eq "failed mint: logged" "1" "$(grep -c 'WARN: could not mint the MCP capture token: Error: role not found' "$tmp/log")"

echo "test-t3-provision-mcp-capture-token: $pass passed, $fail failed"
(( fail == 0 ))
