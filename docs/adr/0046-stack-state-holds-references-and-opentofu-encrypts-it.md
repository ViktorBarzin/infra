# ADR-0046: Stack state holds references, and OpenTofu encrypts it

- Status: accepted
- Date: 2026-12-06
- Related: the plan `docs/plans/2026-12-06-state-holds-references.md`, the plan `docs/plans/2026-12-06-post-quantum-hardening.md`, `GLOSSARY.md` (Stack, Stack state, Tier-0 stack, Tier-1 stack, Secret value, Secret reference, Residual secret)

## Context

A **Stack state** saves every attribute that a provider returns, data sources included. On 2026-12-06 the states held about 4,500 Secret values. Some came from whole Vault paths read as data sources. Others were `kubernetes_secret` data, generated passwords, Helm values and 103 copies of the wildcard TLS private key. Tier-1 states sat unencrypted in Postgres, and so did their nightly dumps. A shared read login and the ESO database store could reach them. One Tier-1 state held the age key that decrypts every Tier-0 state.

## Decision

- **References, not values.** A **Stack** holds **Secret references**. ESO copies Secret values from Vault into the cluster. Provider credentials use `ephemeral` reads. A generated secret is an ephemeral `random_password` that the stack writes to Vault through `data_json_wo`, with `disable_read`. A **Residual secret** stays in state only when no reference form exists, and the CI lint allows only Residual secrets that are on its list.
- **OpenTofu encrypts every state.** The repo uses OpenTofu, like Cloud. Tier-1 states use one shared Vault transit key, `tofu-state`, through the external key provider. Tier-0 states use a passphrase key held in Vault, Vaultwarden and the emergency kit, so they open while Vault is down. Encryption is enforced, so a state that is not encrypted fails to load.
- **Readers.** Only admins, CI and the claude-agent apply role can decrypt state. Anyone who can apply can read every Secret value anyway, so this is the trust boundary.

## Considered options

- **SOPS for Tier-0 and Terraform for Tier-1.** Rejected. Tier-1 stays plaintext, and we keep two mechanisms.
- **Transit for both tiers, with a passphrase fallback.** Rejected. OpenTofu encrypts with the primary key only, so the fallback cannot open a transit-encrypted state when Vault is down.
- **One transit key per stack, rotated yearly.** Rejected for now. Admin and CI read every state, so splitting keys gains nothing until a non-admin owns a stack.
- **Encryption only, with values left in state.** Rejected. One key leak would open everything.

## Consequences

- A Vault outage blocks Tier-1 plans and applies. Tier-0 stacks still apply, which is how Vault is rebuilt.
- To rotate a generated secret, bump its `*_wo_version`. Changing the value in Vault alone leaves the stack unaware of it.
- Terraform can no longer read our states. Rolling back to Terraform needs a decrypted export.

## Amendment 2026-12-26: Postgres WAL archive

The WAL archive and the weekly base backup of `pg-cluster-v18` (`docs/plans/2026-12-26-postgres-wal-archive.md`) hold the `terraform_state` database as Postgres stores it. They do not have the age layer that the nightly dump of that database has. Viktor accepted this. The states inside the database stay OpenTofu-encrypted, so a reader of the bucket, or of its copies on NFS, sda and the Synology, gets ciphertext states and still needs the `tofu-state` transit key or the Tier-0 passphrase. The bucket key is in Vault at `secret/garage-apps/pg-cluster-v18-wal`.
