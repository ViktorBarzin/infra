# Runbook: re-key git-crypt and the SOPS recipients

**Last run:** 2026-12-06, step 4b of `docs/plans/2026-12-06-post-quantum-hardening.md`
**Repo:** `viktor/infra` (public mirror on GitHub)
**Takes:** about one hour, most of it the CI run at the end

Use this procedure when the git-crypt key or a SOPS age key may be known to someone else.
A new key protects only what is written after the change. Every old blob and
every old `.enc` file in history stays readable with the old key, so rotate the
secrets that those files hold as a separate step.

## Where the keys are

| Key | Kept in | Consumers |
|---|---|---|
| git-crypt key (current) | Vault `secret/recovery/infra-git-crypt#git_crypt_key_b64` (base64); Vaultwarden "infra git-crypt key"; emergency kit | wizard's `~/code/infra/.git/git-crypt/keys/default`; Secrets `woodpecker/git-crypt-key` and `claude-agent/git-crypt-key` (both built from that file at apply time); `scripts/t3-provision-users.sh` on a rebuilt devvm |
| git-crypt key (before 2026-12-06) | `secret/recovery/infra-git-crypt#git_crypt_key_old_b64` | reading old history only |
| SOPS age, automation (`age1pq1ql65...`) | Vault `secret/recovery/sops-age-automation#age_key` | devvm `~/.config/sops/age/keys.txt` (a `workstation-creds` ref); admins only, every non-admin policy denies `secret/recovery/*` (ADR-0046) |
| SOPS age, offline (`age1pq18wsz...`) | Vaultwarden "sops age offline recovery key"; emergency kit (`docs/runbooks/restore-full-cluster.md`, "Emergency kit") | none; recovery only |
| SOPS Vault Transit | `transit/keys/sops-state-<stack>` | CI and the devvm, through `scripts/state-sync` |

No Terraform stack reads `secret/recovery/infra-git-crypt`. Do not put a key
in `secret/viktor`, `secret/platform` or `secret/infra`: Tier-0 stacks read
those paths whole into their SOPS state, which is published. That is how the
old keys leaked.

The repo holds no GPG-wrapped copy of the key since 2026-12-06. Do not run
`git-crypt add-gpg-user`.

## git-crypt re-key

git-crypt 0.7.0 has no rotate command, and `git-crypt init` refuses a repo that
is already initialised. Work in the main checkout `~/code/infra`, never in a
worktree: a linked worktree's `.git` is a file, and the woodpecker and
claude-agent-service stacks read `.git/git-crypt/keys/default` relative to the
stack.

1. Run `presence claim repo:infra-git-crypt --purpose "git-crypt re-key"`.
2. Find branches that change git-crypt files. Their old-key blobs do not
   decrypt after the re-key. Land them first, or tell their owners.
   ```sh
   for b in $(git for-each-ref --format='%(refname:short)' refs/heads refs/remotes); do
     git merge-base --is-ancestor "$b" origin/master && continue
     git diff --name-only origin/master..."$b" | git check-attr --stdin filter | grep -q ': git-crypt$' && echo "$b"
   done
   ```
3. Bring master up to date: `git merge --ff-only origin/master`.
4. Work in a 0700 scratch directory with `umask 077`. Copy the old key
   there. Check that it is the same as the Vault copy (compare `sha256sum`).
5. Make a new key in a throwaway repo:
   ```sh
   mkdir throw && cd throw && git init -q && git-crypt init && git-crypt export-key ../new.key && cd .. && rm -rf throw
   ```
6. Write both keys to Vault with `@file` arguments, so no value is on a
   command line. Read each one back and compare with `cmp`:
   ```sh
   base64 -w0 new.key > new.b64; base64 -w0 old.key > old.b64
   vault kv put secret/recovery/infra-git-crypt git_crypt_key_b64=@new.b64 git_crypt_key_old_b64=@old.b64
   ```
7. Put the new key in Vaultwarden, then read it back:
   `homelab vault put "infra git-crypt key" --from-kv 'secret/recovery/infra-git-crypt#git_crypt_key_b64' --username infra --uri https://forgejo.viktorbarzin.me/viktor/infra --note ...`
   (`--update` when the item exists). Remove any copy from a path that a
   stack reads whole. The
   admin token has no `patch`, so write the rest of the secret back with a
   check-and-set:
   `vault kv get -format=json secret/infra | jq '.data.data | del(.git_crypt_key_b64)' > rest.json && vault kv put -cas=<version> secret/infra @rest.json`
8. Record the plaintext hash of each git-crypt file in HEAD with the old key:
   ```sh
   git ls-files | git check-attr --stdin filter | sed -n 's/: filter: git-crypt$//p' > paths
   while read p; do git cat-file blob "HEAD:$p" | git-crypt smudge --key-file old.key | sha256sum; done < paths
   ```
9. Install the new key: copy it over `.git/git-crypt/keys/default`, mode
   0600. The clone's filters name this file with `--key-file`, so every
   worktree of the clone uses the new key at once.
10. Encrypt every git-crypt file again and remove the GPG copies:
    ```sh
    xargs -a paths -d '\n' git add --renormalize --
    git rm .git-crypt/keys/default/0/*.gpg
    ```
11. Check each staged blob before the commit. Each one must start with
    `\0GITCRYPT\0`, decrypt with the new key to the hash from step 8, not
    start with `GITCRYPT` after one decryption, and fail with the old key:
    ```sh
    git cat-file blob ":$p" | git-crypt smudge --key-file new.key | sha256sum
    ```
    Use `git cat-file --filters --path=<p> HEAD:<p>` after the commit. `git show` returns ciphertext.
12. Commit with `[ci skip]` in the subject. Do not push yet. The gitleaks
    pre-commit shim prints `encrypted file has been tampered with` here: it
    decrypts the old HEAD blob with the new key. The commit still lands.
13. Clone the local repo into the scratch directory, run
    `git-crypt unlock new.key`, and compare each file's hash with step 8.
14. Update the two Secrets from this checkout (`homelab tf plan` first; expect
    only the `git-crypt-key` Secret to change, plus any change you made):
    ```sh
    homelab tf apply woodpecker
    homelab tf apply claude-agent-service
    ```
15. Push at once. Until the push, CI runs and claude-agent jobs that unlock
    with the new key see the old blobs and stay locked.
16. Re-key claude-agent's base clone. Its init container and `_refresh_base`
    run `git reset --hard origin/master` in a clone that holds the old key,
    and the smudge filter fails on the new blobs:
    ```sh
    kubectl -n claude-agent exec deploy/claude-agent-service -c claude-agent-service -- sh -c \
      'cd /workspace/infra && cp /secrets/git-crypt/key .git/git-crypt/keys/default && git fetch -q origin && git reset -q --hard origin/master && git status --short | head'
    ```
    Then check that `config.tfvars` in that clone starts with plaintext.
    Each job clone runs `git-crypt unlock` with the mounted key, so jobs need
    nothing more.
17. Let one normal pipeline run and watch it. The next pipeline's diff base is
    the commit of the previous pipeline, so it includes the re-key commit:
    `config.tfvars` changed, so it applies every platform stack, plus
    `headscale` and `recruiter-responder`. Each apply must be a no-op.
    `homelab ci watch <sha>`.
18. Rebuild the emergency kit with `scripts/emergency-kit-build.sh`
    (`docs/runbooks/restore-full-cluster.md`, "Emergency kit"). It refuses a
    Vault key that differs from `.git/git-crypt/keys/default`, so run it after
    step 9.
19. Shred the scratch copies and run `presence release repo:infra-git-crypt`.

Other clones: emo's and Anca's clones are locked (`filter=cat`) and need
nothing. A worktree made before 2026-11-27 holds ciphertext and keeps working
with the bypass flags.

## SOPS recipients

Do not run `sops updatekeys`. It drops the Vault Transit recipient, which only
`scripts/state-sync` adds with `--hc-vault-transit`, and it keeps the old data
key.

1. Make each new key with age 1.4.0. `age-keygen -o file` makes a
   post-quantum `age1pq1` key by default.
2. Put the automation key in Vault (`secret/recovery/sops-age-automation`,
   fields `age_key` with the bare secret line and `public_key`). Put the
   offline key only in Vaultwarden, through stdin:
   `grep '^AGE-SECRET-KEY-PQ-' file | homelab vault put "sops age offline recovery key" --password-stdin ...`
3. Write both public keys into `.sops.yaml`.
4. For each Tier-0 stack (`vault infra platform cnpg dbaas external-secrets`),
   use sops 3.12.0 or later (`/usr/local/bin/sops`):
   ```sh
   scripts/state-sync decrypt <stack>
   touch state/stacks/<stack>/terraform.tfstate     # encrypt skips a file that is not newer
   scripts/state-sync encrypt <stack>
   ```
   Encrypt on the devvm records `https://vault.viktorbarzin.me` as the Transit
   address. A later CI apply records the in-cluster address again.
5. Check the metadata of each file, not its values:
   ```sh
   jq '{age: [.sops.age[].recipient[0:16]], transit: [.sops.hc_vault[] | .vault_address + " " + .key_name]}' state/stacks/<stack>/terraform.tfstate.enc
   ```
6. Decrypt each file three times, with each age key alone and with Transit
   alone, and compare the hash with the plaintext. Use an empty `HOME` so the
   default `keys.txt` does not take part, and `VAULT_TOKEN=invalid` for the
   age-only runs:
   ```sh
   env VAULT_TOKEN=invalid HOME=$(mktemp -d) SOPS_AGE_KEY_FILE=key.txt sops -d state/stacks/<stack>/terraform.tfstate.enc | sha256sum
   ```
7. Put the automation key in each consumer: `~/.config/sops/age/keys.txt`
   (mode 0600) and `workstation-creds capture-ref wizard .config/sops/age/keys.txt 'secret/recovery/sops-age-automation#age_key'`.
   No workload holds it since 2026-12-06 (ADR-0046).
8. Run `homelab tf plan` on two Tier-0 stacks to show that the state reads.
9. Commit the `.enc` files and `.sops.yaml` before a CI apply writes a newer
   state: check `git fetch` first, because CI commits Tier-0 state after each
   apply.
10. Rebuild the emergency kit with `scripts/emergency-kit-build.sh`. It
    refuses an offline identity whose recipient is not in `.sops.yaml`.
