#!/usr/bin/env bash
# Checks ensure_forgejo_pat in t3-provision-users.sh: a roster row with
# forgejo_user ends with a PAT in ~/.git-credentials that carries every scope in
# FORGEJO_PAT_SCOPES, a short one is replaced and revoked, the daily run (no
# admin Vault token) changes nothing, and the run's Forgejo admin token never
# reaches a command line and is revoked at the end.
#
# Run: bash scripts/test-t3-provision-forgejo-pat.sh
#
# Pulls the functions out of the script by name and runs them against a temp
# home, with stand-ins for runuser, getent, vault, kubectl and curl. The curl
# stand-in plays Forgejo's admin token API from files in $tmp/forgejo.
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
for fn in vault_admin write_as forgejo_admin_begin forgejo_admin_api forgejo_admin_end ensure_forgejo_pat; do
  eval "$(extract "$fn")"
  declare -F "$fn" >/dev/null || { echo "FAIL: $fn not found in $SCRIPT"; exit 1; }
done
eval "$(grep -E '^FORGEJO_PAT_SCOPES=' "$SCRIPT")"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home/anca" "$tmp/forgejo"
export TMPD="$tmp"
ADMIN_TOK=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
NEW_TOK=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
OLD_TOK=1111111111111111111111111111111111111111

printf '#!/usr/bin/env bash\n[[ "$1" == -u ]] && shift 2\n[[ "$1" == -- ]] && shift\nexec "$@"\n' > "$tmp/bin/runuser"
printf '#!/usr/bin/env bash\n[[ "$2" == anca ]] && echo "anca:x:1001:1001::$TMPD/home/anca:/bin/bash"\n' > "$tmp/bin/getent"
# vault: "token lookup" works only when VAULT_OK=1 (an admin run).
printf '#!/usr/bin/env bash\n[[ "$1 $2" == "token lookup" ]] && { [[ "${VAULT_OK:-0}" == 1 ]]; exit; }\nexit 0\n' > "$tmp/bin/vault"
printf '#!/usr/bin/env bash\necho "kubectl $*" >> "$TMPD/kubectl.log"\necho "%s"\n' "$ADMIN_TOK" > "$tmp/bin/kubectl"
# curl: records its argv, the header it read from stdin, and answers
# GET .../tokens from forgejo/list.json, POST with a new token, DELETE with 204.
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "argv: $*" >> "$TMPD/curl.log"
method=GET url="" body=""
while (($#)); do
  case "$1" in
    -X) method="$2"; shift ;;
    --data-binary) body="$2"; shift ;;
    -K) echo "stdin: $(cat)" >> "$TMPD/curl.log" ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$method ${url#*api/v1}${body:+ $body}" >> "$TMPD/api.log"
case "$method" in
  GET) cat "$TMPD/forgejo/list.json" ;;
  POST) printf '{"id":200,"name":"x","sha1":"%s"}' "$NEW_TOK" ;;
  DELETE) : ;;
esac
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" NEW_TOK

log() { echo "[t3-provision] $*" >> "$tmp/log"; }
DRY_RUN=0
FORGEJO_BASE=https://forgejo.example
FORGEJO_ADMIN_USER=viktor
ADMIN_KUBECONFIG=/dev/null
ADMIN_VAULT_TOKEN=admin-vault
CREDS_SRC="$tmp/creds.sh"
printf '#!/usr/bin/env bash\necho "creds $* VAULT_TOKEN=$VAULT_TOKEN" >> "$TMPD/creds.log"\necho "stored $3"\n' > "$CREDS_SRC"
desired_file="$tmp/desired.json"
echo '{"accounts":{"anca":{"forgejo_user":"anca"},"emo":{}}}' > "$desired_file"
creds="$tmp/home/anca/.git-credentials"

reset() {  # reset LIST_JSON CREDENTIALS_FILE_CONTENT(optional)
  rm -f "$tmp"/*.log "$tmp/log" "$creds"
  echo "$1" > "$tmp/forgejo/list.json"
  [[ -n "${2:-}" ]] && printf '%s\n' "$2" > "$creds"
  FORGEJO_ADMIN_STATE="" FORGEJO_ADMIN_TOKEN="" FORGEJO_ADMIN_TOKEN_NAME=""
}
other_lines=$'https://ghuser:ghp_x@github.com\nhttps://renovate-bot:cccc@forgejo.example'

# 1) The daily run has no admin Vault token: nothing minted, nothing written.
reset '[]' "https://anca:$OLD_TOK@forgejo.example"
VAULT_OK=0 ensure_forgejo_pat anca
no "daily run calls kubectl" test -e "$tmp/kubectl.log"
no "daily run calls the API" test -e "$tmp/api.log"
eq "daily run leaves the file" "https://anca:$OLD_TOK@forgejo.example" "$(cat "$creds")"

# 2) A PAT with every scope is left alone.
reset "[{\"id\":7,\"name\":\"devvm-git\",\"scopes\":[\"write:issue\",\"write:repository\",\"write:user\"],\"token_last_eight\":\"${OLD_TOK: -8}\"}]" \
  "https://anca:$OLD_TOK@forgejo.example"
VAULT_OK=1 ensure_forgejo_pat anca
eq "full PAT: only the list call" "GET /admin/users/anca/tokens?limit=50" "$(cat "$tmp/api.log")"
eq "full PAT: file unchanged" "https://anca:$OLD_TOK@forgejo.example" "$(cat "$creds")"
no "full PAT: nothing stored" test -e "$tmp/creds.log"

# 3) A PAT short of write:issue is replaced, stored and revoked; other lines stay.
reset "[{\"id\":109,\"name\":\"devvm-git-2027-01-01\",\"scopes\":[\"write:repository\",\"write:user\"],\"token_last_eight\":\"${OLD_TOK: -8}\"}]" \
  "${other_lines%%$'\n'*}"$'\n'"https://anca:$OLD_TOK@forgejo.example/"$'\n'"${other_lines#*$'\n'}"
VAULT_OK=1 ensure_forgejo_pat anca
ok "short PAT: minted with every scope" grep -qF 'POST /admin/users/anca/tokens {"name":"devvm-git-' "$tmp/api.log"
ok "short PAT: scopes in the request" grep -qF '"scopes":["write:issue","write:repository","write:user"]' "$tmp/api.log"
ok "short PAT: old one revoked by id" grep -qx 'DELETE /admin/users/anca/tokens/109' "$tmp/api.log"
eq "short PAT: new file" "${other_lines}"$'\n'"https://anca:$NEW_TOK@forgejo.example" "$(cat "$creds")"
eq "short PAT: file mode" 600 "$(stat -c %a "$creds")"
eq "short PAT: stored in Vault with the admin token" "creds capture anca .git-credentials VAULT_TOKEN=admin-vault" "$(cat "$tmp/creds.log")"
ok "short PAT: logs the missing scope" grep -q 'lacks write:issue' "$tmp/log"

# 4) No PAT at all: one is minted and appended, nothing to revoke.
reset '[]' "${other_lines%%$'\n'*}"
VAULT_OK=1 ensure_forgejo_pat anca
eq "no PAT: file gains the line" "${other_lines%%$'\n'*}"$'\n'"https://anca:$NEW_TOK@forgejo.example" "$(cat "$creds")"
no "no PAT: nothing revoked" grep -q '^DELETE' "$tmp/api.log"

# 5) The admin token is minted once per run, never on a command line, and revoked by name.
reset '[]'
VAULT_OK=1 ensure_forgejo_pat anca
VAULT_OK=1 ensure_forgejo_pat anca
eq "admin token minted once" 1 "$(wc -l < "$tmp/kubectl.log")"
ok "admin token asks for write:admin only" grep -q -- '--scopes write:admin --raw' "$tmp/kubectl.log"
no "admin token in curl argv" grep -q "argv:.*$ADMIN_TOK" "$tmp/curl.log"
ok "admin token sent as a header on stdin" grep -qF "stdin: header = \"Authorization: token $ADMIN_TOK\"" "$tmp/curl.log"
forgejo_admin_end
ok "admin token revoked by name" grep -qE '^DELETE /admin/users/viktor/tokens/devvm-provisioner-[0-9]+-[0-9]+$' "$tmp/api.log"
eq "admin state cleared" "" "$FORGEJO_ADMIN_TOKEN"

# 6) A row without forgejo_user is not touched.
reset '[]'
VAULT_OK=1 ensure_forgejo_pat emo
no "no forgejo_user: no API call" test -e "$tmp/api.log"

echo "pass=$pass fail=$fail"
((fail == 0))
