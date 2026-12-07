#!/usr/bin/env bash
# Program for data.external in modules/vault/kv_field. Reads the query
# {mount, path, field} on stdin and prints {"value": <field>}. It prints only
# that field: the rest of the path never reaches stdout or stderr, so it never
# reaches the state or a log. The vault CLI uses its own login: VAULT_ADDR,
# and VAULT_TOKEN or ~/.vault-token, as scripts/tg sets them.
set -euo pipefail
query=$(cat)
mount=$(jq -r .mount <<<"$query")
path=$(jq -r .path <<<"$query")
field=$(jq -r .field <<<"$query")
secret=$(vault kv get -format=json -mount="$mount" "$path") || {
  echo "kv_field: cannot read $mount/$path" >&2
  exit 1
}
jq -ce --arg f "$field" '.data.data[$f] | if type == "string" then {value: .} else empty end' <<<"$secret" || {
  echo "kv_field: $mount/$path has no string field $field" >&2
  exit 1
}
