---
status: done
plan: true
---

# Post-quantum hardening: close the record-now-decrypt-later gaps

The NSA advisory "Immediate Actions to Push Toward Post-Quantum" (PP-26-4956, December 2026) tells operators to find quantum-vulnerable cryptography and move to post-quantum (PQ) algorithms. This plan protects recorded traffic and published ciphertext now, and lets signatures follow upstream PQ releases.

No source says that RSA-2048 is broken today. The joint ONCD, NSA and CISA statement says that AI-lab disclosures "do not present an immediate and widespread threat". The advisory flags elliptic curves below P-384 and EdDSA.

## In numbers

```numbers
caption: live probes, Suricata data for 2026-11-10 to 2026-12-05, and repo files, measured 2026-12-05
rows:
  - {label: TLS edge negotiates X25519MLKEM768 (Traefik and Cloudflare), before: "yes", after: "yes, with an alert"}
  - {label: WireGuard peers with a preshared key, before: "0", after: "all"}
  - {label: Live secrets readable with the RSA-wrapped git-crypt key, before: "all current values", after: "0"}
  - {label: SOPS age recipients without PQ, before: "2", after: "0"}
  - {label: Wildcard certificate key, before: "ECDSA P-256", after: "ECDSA P-384"}
  - {label: SSH or DKIM keys at RSA-2048 or RSA-3072, before: "4", after: "0"}
  - {label: TLS connections in 30 days from clients without ML-KEM, before: "571k", after: "571k (fallback kept)", better: false}
```

## The system, with the change on it

```topology
caption: what changes for each protocol; the devvm upgrade is deferred
direction: LR
groups:
  - {id: edge, label: Public edge}
  - {id: vpn, label: Tunnels}
  - {id: repo, label: Repo and secrets}
  - {id: sign, label: Signing keys}
nodes:
  - {id: traefik, label: Traefik v3.8, note: hybrid ML-KEM already on; new alert, group: edge, state: changed, risk: low}
  - {id: cert, label: LE wildcard, note: P-256 to P-384, group: edge, state: changed, risk: low}
  - {id: wg, label: WireGuard hub and peers, note: PSK added make-before-break, group: vpn, state: changed, risk: high}
  - {id: routers, label: Site routers, note: openssh-server for a PQ key exchange, group: vpn, state: changed, risk: medium}
  - {id: portal, label: vpn-portal, note: issues a PSK per peer, group: vpn, state: changed, risk: medium}
  - {id: xray, label: Xray REALITY, note: check only, group: vpn, state: same}
  - {id: ts, label: Tailscale on mx2, note: 1.98 to 1.106, group: vpn, state: changed, risk: low}
  - {id: gitcrypt, label: git-crypt key, note: new key in Vault and the emergency kit, group: repo, state: changed, risk: high}
  - {id: rotate, label: Live secrets in git-crypt files, note: rotated, group: repo, state: changed, risk: high}
  - {id: sops, label: SOPS state, note: two age1pq recipients plus transit, group: repo, state: changed, risk: high}
  - {id: dkim, label: DKIM and SSH keys, note: DKIM RSA-3072 selector; RSA SSH keys to Ed25519, group: sign, state: changed, risk: medium}
  - {id: devvm, label: devvm Ubuntu 26.04, scope: out}
edges:
  - {from: cert, to: traefik, state: changed, label: certificate}
  - {from: routers, to: wg, state: new, label: second tunnel with PSK}
  - {from: portal, to: wg, state: new, label: PSK}
  - {from: gitcrypt, to: rotate, state: new, label: new values under the new key}
checks:
  - {node: traefik, text: "probe_tls_key_exchange_info shows X25519MLKEM768; the alert fires on a TLS 1.2 probe and on an absent series", status: passed}
  - {node: cert, text: "openssl x509 on the live certificate shows a 384-bit key", status: passed}
  - {node: wg, text: "wg show lists a preshared key and a fresh handshake for each peer", status: passed}
  - {node: routers, text: "ssh -v to each router on port 2222 shows sntrup761x25519", status: passed}
  - {node: gitcrypt, text: "every git-crypt blob in HEAD decrypts with the new key; a fresh clone unlocks; CI applies a stack", status: passed}
  - {node: rotate, text: "each old value fails at its service; each new value works", status: passed}
  - {node: sops, text: "state-sync decrypts all 6 Tier-0 states with each age1pq key and with transit", status: passed}
  - {node: dkim, text: "rspamd shows R_DKIM_ALLOW for mail2026b; Gmail cannot verify because Brevo rewrites bodies (tracking kept by choice)", status: passed}
  - {node: xray, text: "one live client handshake shows X25519MLKEM768", status: passed}
left_out:
  - Full CNSA 2.0 (ML-KEM-1024, ML-DSA-87); no browser, phone or public CA supports it
  - A private ML-DSA PKI on OpenBao; it is custom cryptography to maintain
  - PQ-only TLS; tv pods, the devvm, Android apps and crawlers would lose access
  - A git history rewrite; public copies since 2021 cannot be recalled
  - VLESS encryption and REALITY ML-DSA-65; REALITY already offers ML-KEM
  - Tailscale 1.106 on OPNsense; its package repo has 1.104.7
  - kubeadm ECDSA-P384; it needs a new cluster CA
  - Revoking the wildcard certificates whose keys renew2.sh logged
```

## Decisions

```decision
- question: How far toward CNSA 2.0?
  options:
    - {name: One tier on upstream defaults, chosen: true}
    - {name: Two tiers with a private ML-DSA PKI, note: OpenBao migration and pinned configs}
    - {name: CNSA 2.0 everywhere, note: locks out every browser and phone}
  why: the stack stays simple and gains PQ by upgrading.
- question: Keep classical TLS fallback?
  options:
    - {name: Keep fallback, fix own clients, add an alert, chosen: true}
    - {name: PQ-only, note: 571k connections in 30 days come from clients without ML-KEM}
  why: Android apps and crawlers cannot be upgraded by us.
- question: How to protect the secrets in the public repo?
  options:
    - {name: New git-crypt key and rotation of live secrets, chosen: true}
    - {name: Rewrite git history, note: public copies since 2021 stay readable}
    - {name: New key for future writes only, note: current values stay exposed}
  why: only a rotated secret makes its old copy worthless.
- question: Who holds the SOPS and git-crypt recovery keys?
  options:
    - {name: Two age1pq keys; offline copies in Vaultwarden and the emergency kit, chosen: true}
    - {name: One devvm key and Vault only, note: a full rebuild needs config.tfvars before Vault exists}
  why: the owner of age1z64h is unknown, so the plan keeps an offline path.
- question: How do PSKs reach the routers?
  options:
    - {name: openssh-server on each router; a second tunnel with the PSK before the old one goes, chosen: true}
    - {name: Dropbear, note: its curve25519 session would leak the PSK to a recorder}
    - {name: On site, note: slow}
  why: the PSK must travel over a PQ key exchange, and Valchedrym has no other way in.
- question: Xray PQ?
  options:
    - {name: Check the REALITY handshake only, chosen: true}
    - {name: New PQ inbound, note: new port, client support is patchy}
  why: REALITY with fp chrome already offers X25519MLKEM768.
- question: When does the devvm move to Ubuntu 26.04?
  options:
    - {name: Later, on a day Viktor names, chosen: true}
    - {name: Now, note: heavy devvm work is in progress}
  why: an off-box agent drives it then, with exact session replay.
```

## Order of work

```timeline
caption: steps 1, 3 and 6 revert with a commit; step 4b changes every unlocked clone
steps:
  - {when: 1. Alert, what: "blackbox v0.30.0; probe headscale.viktorbarzin.me; alert on a non-ML-KEM key exchange or an absent series", rollback: revert and apply monitoring}
  - {when: 2. Signing keys, what: "DKIM selector mail2026 at RSA-3072; Ed25519 keys for the PVE backup and phpIPAM; RSA lines out of OPNsense; GitHub deploy key deleted", rollback: switch the selector back; restore the key lines}
  - {when: 3. Tools, what: "sops 3.13 and age 1.4 in the CI image and devvm.yml", rollback: revert the pins}
  - {when: 4a. Inventory, what: "list each secret in git-crypt files, current and past, that still works", rollback: none needed}
  - {when: 4b. Re-key, what: "new git-crypt key; files renormalized; Vault, emergency kit and 3 k8s Secrets updated; SOPS states re-encrypted to two age1pq keys plus transit", rollback: "old key stays in Vault as git_crypt_key_old_b64", ponr: true}
  - {when: 4c. Rotate, what: "each secret from 4a gets a new value, written only under the new key", rollback: per secret}
  - {when: 5. Certificate, what: "renew2.sh issues ECDSA P-384 and stops printing its auth hook; run renew-tls once", rollback: drop the flags and run renew-tls}
  - {when: 6. WireGuard, what: "openssh-server on each router; second tunnel with a PSK; routes moved; old peer removed; then the portal and the static peer", rollback: the old peer stays until the new handshake works}
  - {when: 7. Tailscale and Xray, what: "mx2 to 1.106; one REALITY handshake checked", rollback: pin the old package}
```

The certificate step comes after the re-key, so the new private key never lands under the old key.

## Procedures

**Re-key (4b).** git-crypt 0.7.0 has no rotate command. Work in the main checkout, never in a worktree. Land or rebase open branches that touch git-crypt files first.

1. Store the old key in Vault as `git_crypt_key_old_b64`.
2. Generate a new key and put it in `.git/git-crypt/keys/default`.
3. Run `git add --renormalize` on every git-crypt path.
4. Remove the two files in `.git-crypt/keys/default/0/`.
5. Decrypt every git-crypt blob in HEAD with the new key before the push.
6. Update Vault `secret/infra#git_crypt_key_b64`, the emergency kit, and the Woodpecker and claude-agent-service Secrets. Apply woodpecker and claude-agent-service from this checkout.
7. Push with `[ci skip]`.
8. Reset the claude-agent-service PVC clone.
9. Re-unlock every long-lived clone.

**SOPS (4b).** Do not run `sops updatekeys`: it drops the transit recipient, which only `scripts/state-sync` adds. Run `state-sync decrypt` and `state-sync encrypt` for each Tier-0 stack from the cluster network. This gives each file a new data key.

**PSK (6).** Do not print PSKs. Set `no_log` on the OPNsense peer task, and give `wg set` a PSK file on tmpfs. Keep each router outage under 10 minutes, because the mladost3 router-watchdog reboots the router after that.

## Configuration

```config
- {key: certbot key type, where: modules/kubernetes/setup_tls_secret/renew2.sh, old: "default (ECDSA P-256)", new: "--key-type ecdsa --elliptic-curve secp384r1"}
- {key: blackbox exporter image, where: stacks/monitoring/modules/monitoring/authentik_walloff_probe.tf, old: "v0.29.1", new: "v0.30.0"}
- {key: git-crypt key, where: "Vault secret/infra#git_crypt_key_b64", old: "key also published wrapped with 2 RSA GPG keys", new: "new key; Vault and the emergency kit only"}
- {key: SOPS recipients, where: ".sops.yaml and scripts/state-sync", old: "2 age X25519 + transit", new: "2 age1pq + transit"}
- {key: sops version, where: "ci/Dockerfile, playbooks/devvm.yml", old: "3.9.4", new: "3.13.3"}
- {key: WireGuard PSK, where: "secret/opnsense, secret/platform#wireguard_wg_0_conf, secret/vpn-portal#wg_peers", old: "none", new: "one PSK per peer"}
- {key: DKIM selector, where: "stacks/mailserver, stacks/cloudflared, stacks/technitium", old: "mail (RSA-2048)", new: "mail2026 (RSA-3072)"}
- {key: OPNsense authorized_keys, where: playbooks/files/opnsense/authorized_keys.yml, old: "3 RSA + 3 Ed25519", new: "Ed25519 only"}
```

## Commands

```sh
homelab tf apply monitoring
homelab tf apply mailserver
homelab tf apply cloudflared
homelab tf apply technitium
homelab tf apply phpipam
homelab tf apply woodpecker
homelab tf apply claude-agent-service
homelab tf apply wireguard
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml --tags wireguard -e opnsense_allow_production=true --check --diff
ansible-playbook -i playbooks/inventory.ini playbooks/opnsense.yml --tags wireguard -e opnsense_allow_production=true
```
