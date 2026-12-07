---
status: done
plan: true
---

# Stack state holds references, and OpenTofu encrypts it

Today a copy of the state database, a backup or one shared login reveals about 4,500 secret values. After this change every **Stack** holds **Secret references**, a short list of **Residual secrets** stays under encryption, and OpenTofu encrypts every **Stack state**.

## In numbers

```numbers
caption: Before counted from the live states on 2026-12-06, after measured by the verify step on 2026-12-07. Every value that remains is a Residual secret in docs/agents/residual-secrets.md.
rows:
  - {label: Whole-path Vault reads saved in Tier-1 states, before: "129 in 67 states", after: "12 in 12 states, all Residual secrets"}
  - {label: kubernetes_secret resources with values, before: "202 in 121 stacks", after: "21 in 16 stacks, all Residual secrets"}
  - {label: Generated secrets kept in state, before: "77", after: "35: random_password 23 in 3 stacks, random_string 6, random_id 6"}
  - {label: States with the wildcard TLS private key, before: "103", after: "0"}
  - {label: Tier-1 states readable with a database login alone, before: "175", after: "0"}
  - {label: Full state readers, before: "admin, CI, agents, tf_state_reader, eso-reader path", after: "admin, CI, agent apply role; tf_state_reader dropped"}
  - {label: Tools in the apply path, before: "Terraform + SOPS", after: "OpenTofu"}
  - {label: Global apply freeze, before: "none", after: "3 hours, 22:14 to about 01:20 UTC, once", better: false}
```

## The system, with the change on it

```topology
caption: Secret values flow from Vault to the cluster through ESO. Stacks write references and encrypted state.
direction: LR
groups:
  - {id: code, label: Infra repo and CI}
  - {id: vault, label: Vault}
  - {id: cluster, label: Cluster}
nodes:
  - {id: stacks, label: Stacks, note: OpenTofu, references only, group: code, state: changed, risk: high}
  - {id: lint, label: CI lint, note: fails on a value outside the residual list, group: code, state: new, risk: low}
  - {id: git, label: Tier-0 state in git, note: passphrase key, group: code, state: changed, risk: high}
  - {id: kv, label: KV secrets, note: also the TLS certificate, group: vault, state: changed, risk: medium}
  - {id: transit, label: Transit key tofu-state, note: Tier-1 only, group: vault, state: new, risk: medium}
  - {id: eso, label: ESO, group: cluster, state: changed, risk: high}
  - {id: kyverno, label: Kyverno tls-secret clone, group: cluster, state: same}
  - {id: pgstate, label: State database, note: encrypted rows, sslmode require, group: cluster, state: changed, risk: medium}
  - {id: detector, label: Stray-workload detector, group: cluster, state: removed, risk: low}
  - {id: sops, label: SOPS, group: code, state: removed, risk: medium}
edges:
  - {from: stacks, to: kv, state: new, label: write-only generated secrets}
  - {from: kv, to: eso, state: same, label: values}
  - {from: eso, to: kyverno, state: new, label: TLS source Secret}
  - {from: stacks, to: transit, state: new, label: data key}
  - {from: stacks, to: pgstate, state: changed}
  - {from: stacks, to: git, state: changed}
checks:
  - {node: git, text: "each Tier-0 state opens with the passphrase while Vault is unreachable: scripts/tg state list with VAULT_ADDR pointing nowhere listed all 6 states on 2026-12-07", status: passed}
  - {node: stacks, text: "each stack plans with no change beyond its drift before the switch: 184 of 184, 180 with no changes and 4 with only their recorded drift", status: passed}
  - {node: eso, text: "each ExternalSecret renders the same data hash as the Secret it adopts, before adoption: checked per stack in step 5", status: passed}
  - {node: pgstate, text: "a scan finds only Residual secrets in any state: 208 states against 1,187 Vault values by hash, every secret match listed", status: passed}
left_out:
  - One transit key per stack, and key rotation
  - A nightly state scan
  - Encrypting the raw Postgres copy on the Synology
  - Rotating values in the old public Tier-0 history
  - verify-full TLS to the state database
```

## Decisions

```decision
- question: Who do we defend state against?
  options:
    - {name: Leaked copies and partly trusted readers, chosen: true}
    - {name: Also a compromised CI, note: needs per-stack apply rights}
  why: Whoever can apply can read every secret, so admin, CI and the agent apply role stay trusted.
- question: What may a stack hold?
  options:
    - {name: References, plus listed Residual secrets under encryption, chosen: true}
    - {name: Refactor every residual away, note: days more for service-account tokens and app-written Secrets}
  why: A value that is not in state cannot leak from state.
- question: How do generated secrets stay in code?
  options:
    - {name: Ephemeral random_password into data_json_wo with disable_read, chosen: true}
    - {name: ESO Password and PushSecret, note: ESO needs Vault write rights}
  why: The secret stays declared, and a version bump rotates it.
- question: Which key opens which state?
  options:
    - {name: Tier-0 passphrase key, Tier-1 one shared transit key, chosen: true}
    - {name: Transit for both with a passphrase fallback, note: OpenTofu cannot decrypt transit state with the fallback}
  why: Tier-0 must open while Vault is down; Vault is restored before any Tier-1 stack.
- question: How strong is the database transport?
  options:
    - {name: sslmode require, chosen: true}
    - {name: verify-full, note: needs a DNS name and a CA that renews itself}
  why: Stops reading on the wire without new moving parts.
- question: How is the change run?
  options:
    - {name: A 3-hour freeze for the tool switch, then per-stack conversion, chosen: true}
    - {name: Freeze the whole run, note: more than a day without applies}
  why: One continuous run with the shortest block on other sessions.
- question: What happens to old copies?
  options:
    - {name: Delete old state dumps, rotate three logins, accept the public history, chosen: true}
    - {name: Rotate every value that sat in state, note: weeks of client breakage}
  why: The three logins open everything that stays readable.
```

## Order of work

```timeline
caption: Steps 1 to 4 roll back by restoring the snapshot and reverting. Step 5 changes Vault versions and Secret owners per stack, so each stack rolls back on its own. Step 7 cannot be undone.
steps:
  - {when: 1 Freeze, what: presence claim, pause the infra repo in Woodpecker, age-encrypted dump of terraform_state, record each stack's drift, rollback: unpause}
  - {when: 2 Access, what: deny secret/recovery and the state login to non-admin policies, grant transit to CI and the agent apply role, retire tf_state_reader and the detector, sslmode require, rollback: revert}
  - {when: 3 Keys, what: transit key tofu-state with prevent_destroy, Tier-0 passphrase in Vault, Vaultwarden and the emergency kit, rollback: delete them}
  - {when: 4 OpenTofu, what: CI image, devvm playbook, scripts/tg and terragrunt.hcl move to OpenTofu 1.13.9; new lockfiles; a refresh-only apply encrypts all states, rollback: restore the snapshot}
  - {when: 5 References, what: unfreeze; the workflow converts each stack under its own claim; generated secrets first write their current value, then switch source, rollback: per stack}
  - {when: 6 Verify, what: plan all stacks, scan all states, rotate the three logins, Vault-down drill for Tier-0, rollback: per stack}
  - {when: 7 Delete, what: delete old dumps and plaintext state copies, remove SOPS, enforce encryption, add the lint, ponr: true}
```

## Configuration

```config
- {key: apply tool, where: ci/Dockerfile, scripts/tg, playbooks/devvm.yml, old: "terraform 1.15.4", new: "tofu 1.13.9"}
- {key: Tier-1 encryption, where: terragrunt.hcl encryption block, old: "none", new: "external key provider on transit tofu-state, enforced"}
- {key: Tier-0 encryption, where: terragrunt.hcl encryption block, old: "SOPS age1pq + transit", new: "pbkdf2 passphrase, enforced"}
- {key: sslmode, where: scripts/tg, old: "disable", new: "require"}
- {key: Secret values, where: kubernetes_secret_v1 and env values, old: "data in state", new: "ExternalSecret or secretKeyRef"}
- {key: wildcard TLS, where: setup_tls_secret and renew-tls, old: "file() into 102 states", new: "renew-tls writes Vault, one ExternalSecret feeds Kyverno"}
- {key: terraform_state dumps, where: backup CronJob, old: "pg_dump plaintext", new: "pg_dump piped to age"}
```

## Commands

```sh
presence claim infra:apply --purpose "OpenTofu switch and state encryption"
homelab tf apply <stack> -refresh-only
homelab tf plan <stack>
```
