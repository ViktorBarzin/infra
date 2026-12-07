#!/usr/bin/env bash
# Tests for scripts/state-sync with OpenTofu-encrypted Tier-0 state (ADR-0046).
# Hermetic: a copy of the script in a temp repo; no Vault, no tofu.
# Run: bash scripts/state-sync.test.sh
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)/state-sync"
fail=0
pass() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/scripts" "$T/state/stacks/vault" "$T/state/stacks/notify"
  cp "$SRC" "$T/scripts/state-sync"
  D="$T/state/stacks/vault"
}
enc='{"serial":3,"lineage":"l","meta":{"key_provider.pbkdf2.tier0":"e30="},"encrypted_data":"AAAA","encryption_version":"v0"}'
plain='{"version":4,"terraform_version":"1.13.9","serial":3,"lineage":"l","resources":[]}'

# decrypt installs the committed OpenTofu state where the local backend reads it
setup
printf '%s' "$enc" > "$D/terraform.tfstate.tofu"
if "$T/scripts/state-sync" decrypt vault && cmp -s "$D/terraform.tfstate.tofu" "$D/terraform.tfstate"; then
  pass "decrypt copies terraform.tfstate.tofu to terraform.tfstate"
else bad "decrypt copies terraform.tfstate.tofu to terraform.tfstate"; fi

# decrypt refuses a committed file that is not OpenTofu-encrypted
setup
printf '%s' "$plain" > "$D/terraform.tfstate.tofu"
if "$T/scripts/state-sync" decrypt vault 2>/dev/null; then bad "decrypt refuses a plaintext .tofu"
elif [ -e "$D/terraform.tfstate" ]; then bad "decrypt left no file behind on refusal"
else pass "decrypt refuses a plaintext .tofu"; fi

# encrypt copies an OpenTofu-encrypted state to the committed file
setup
printf '%s' "$enc" > "$D/terraform.tfstate"
if "$T/scripts/state-sync" encrypt vault && cmp -s "$D/terraform.tfstate" "$D/terraform.tfstate.tofu"; then
  pass "encrypt copies an encrypted state to terraform.tfstate.tofu"
else bad "encrypt copies an encrypted state to terraform.tfstate.tofu"; fi
[ ! -e "$D/terraform.tfstate.enc" ] && pass "encrypt writes no SOPS file" || bad "encrypt writes no SOPS file"

# encrypt refuses plaintext state, so plaintext never reaches git
setup
printf '%s' "$plain" > "$D/terraform.tfstate"
printf '%s' "$enc" > "$D/terraform.tfstate.tofu"
if "$T/scripts/state-sync" encrypt vault 2>/dev/null; then bad "encrypt refuses a plaintext state"
elif [ "$(cat "$D/terraform.tfstate.tofu")" != "$enc" ]; then bad "encrypt left the committed file alone"
else pass "encrypt refuses a plaintext state"; fi

# encrypt refuses an empty state
setup
: > "$D/terraform.tfstate"
if "$T/scripts/state-sync" encrypt vault 2>/dev/null; then bad "encrypt refuses an empty state"
else pass "encrypt refuses an empty state"; fi

# decrypt never falls back to a SOPS file: SOPS left the apply path (ADR-0046)
setup
printf 'sops' > "$D/terraform.tfstate.enc"
mkdir -p "$T/bin"; printf '#!/bin/sh\ntouch "%s/sops-called"\n' "$T" > "$T/bin/sops"; chmod +x "$T/bin/sops"
if PATH="$T/bin:$PATH" "$T/scripts/state-sync" decrypt vault 2>/dev/null; then bad "decrypt refuses a stack with only a SOPS file"
elif [ -e "$T/sops-called" ] || [ -e "$D/terraform.tfstate" ]; then bad "decrypt refuses a stack with only a SOPS file"
else pass "decrypt refuses a stack with only a SOPS file"; fi

# decrypt of a stack with no state yet is a no-op
setup
if "$T/scripts/state-sync" decrypt vault && [ ! -e "$D/terraform.tfstate" ]; then
  pass "decrypt with no committed state does nothing"
else bad "decrypt with no committed state does nothing"; fi

# Tier-1 stacks are skipped
setup
if "$T/scripts/state-sync" encrypt notify 2>/dev/null && [ ! -e "$T/state/stacks/notify/terraform.tfstate.tofu" ]; then
  pass "Tier-1 stacks are skipped"
else bad "Tier-1 stacks are skipped"; fi

exit $fail
