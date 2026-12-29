#!/usr/bin/env bash
# Checks playbooks/files/registry-cache/expire-unscheduled.py offline, on a
# fake /opt/registry tree:
#   - a cached manifest older than proxy.ttl with no schedule entry loses its
#     revision link (what the registry's own expiry would have done);
#   - a manifest with a schedule entry, or fetched within proxy.ttl, keeps it;
#   - a cache with proxy.ttl 0 (the registry never expires) is left alone;
#   - --dry-run removes nothing.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$HERE/playbooks/files/registry-cache/expire-unscheduled.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

A=aaaa000000000000000000000000000000000000000000000000000000000000
B=bbbb000000000000000000000000000000000000000000000000000000000000
C=cccc000000000000000000000000000000000000000000000000000000000000
D=dddd000000000000000000000000000000000000000000000000000000000000

revision() { # <cache> <repo> <hex> <age for touch -d>
    local d="$TMP/data/$1/docker/registry/v2/repositories/$2/_manifests/revisions/sha256/$3"
    mkdir -p "$d"
    echo "sha256:$3" >"$d/link"
    touch -d "$4" "$d/link"
}
link() { echo "$TMP/data/$1/docker/registry/v2/repositories/$2/_manifests/revisions/sha256/$3/link"; }
expect() { # <present|absent> <path> <why>
    if { [ "$1" = present ] && [ -e "$2" ]; } || { [ "$1" = absent ] && [ ! -e "$2" ]; }; then
        echo "ok   $3"
    else
        echo "FAIL $3"
        fail=1
    fi
}
setup() {
    rm -rf "$TMP/data" "$TMP"/config-*.yml
    for c in ghcr quay; do
        mkdir -p "$TMP/data/$c"
        printf 'version: 0.1\nstorage:\n  delete:\n    enabled: true\nproxy:\n  remoteurl: https://example.org\n  ttl: %s\n' \
            "$([ $c = ghcr ] && echo 168h || echo 0)" >"$TMP/config-$c.yml"
    done
    cat >"$TMP/data/ghcr/scheduler-state.json" <<EOF
{"org/app@sha256:$A": {"Key": "org/app@sha256:$A", "ExpiryData": "2099-01-01T00:00:00Z", "EntryType": 1},
 "org/app@sha256:$B": {"Key": "org/app@sha256:$B", "ExpiryData": "2099-01-01T00:00:00Z", "EntryType": 0}}
EOF
    revision ghcr org/app "$A" "9 days ago"   # scheduled
    revision ghcr org/app "$B" "9 days ago"   # only a blob entry has this digest
    revision ghcr org/app "$C" "1 day ago"    # fetched within the TTL
    revision ghcr org/deep/app "$D" "30 days ago"
    mkdir -p "$TMP/data/ghcr/docker/registry/v2/repositories/org/app/_manifests/revisions/sha256/$D"  # already expired: no link
    revision quay org/app "$B" "30 days ago"  # ttl 0
}

setup
python3 -I "$SCRIPT" --root "$TMP" --dry-run ghcr quay >"$TMP/out" 2>&1 || { cat "$TMP/out"; fail=1; }
expect present "$(link ghcr org/app "$B")" "--dry-run removes nothing"

setup
python3 -I "$SCRIPT" --root "$TMP" ghcr quay >"$TMP/out" 2>&1 || { cat "$TMP/out"; fail=1; }
expect present "$(link ghcr org/app "$A")" "an old manifest with a schedule entry is kept"
expect absent "$(link ghcr org/app "$B")" "an old manifest without a schedule entry is expired"
expect absent "$(link ghcr org/deep/app "$D")" "a nested repository is covered"
expect present "$(link ghcr org/app "$C")" "a manifest fetched within proxy.ttl is kept"
expect present "$(link quay org/app "$B")" "a cache with proxy.ttl 0 is left alone"

[ "$fail" = 0 ] && echo PASS || { cat "$TMP/out"; echo FAILED; }
exit "$fail"
