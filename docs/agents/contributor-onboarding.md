# Contributor onboarding

Moved from the root `AGENTS.md` on 2026-11-09 so it loads only when needed.

## Getting access
1. Get Authentik account + Headscale VPN access (ask Viktor)
2. Clone repo — `AGENTS.md` is auto-loaded by Codex
3. Create branch → edit → push → open PR
4. Viktor reviews → CI applies → Slack notification
5. Portal: `https://k8s-portal.viktorbarzin.me/onboarding` for full guide
6. The Sofia network, drawn: `https://infra.viktorbarzin.me/network` (what exists, where it sits, how it connects; Infra Users only)

### Non-admin workstation users — the AGENT does the git work

Non-admin devvm users (power-user / namespace-owner tiers) may not know git at
all. Their infra clone arrives preconfigured: git identity, a `forgejo` remote
authenticated via `~/.git-credentials`, and `master` tracking `forgejo/master`
(auto-freshened hourly and at session launch, fast-forward only).

Two per-user layouts exist (`code_layout` in
`scripts/workstation/roster.yaml`): `single` (the default) — `~/code` IS the
locked infra clone — and `workspace` — `~/code` is a plain directory of
per-project clones: the infra clone at `~/code/infra`, plus each roster
`repos` entry (e.g. `~/code/tripit`) cloned from Forgejo `viktor/<name>` with
the user's own PAT. The reconcile auto-migrates a single-layout `~/code` when
a user is flipped to `workspace`, and keeps every clone fresh either way.

Changes to viktor/infra land as **pull requests from your own fork**
(enforced-identity plan, 2026-11-15). CI applies every push to master with
cluster-admin rights, so a write to viktor/infra is admin: only Viktor, emo
and the bots `infra-agent` and `renovate-bot` push there
(`stacks/forgejo-acl`), and everyone else reads it. Force-push is disabled for
everyone, so master history is append-only.

**emo pushes straight to master** (since 2026-12-14, Viktor's call: he lands
infra changes without asking). His roster row has `infra_push: true`, so his
clone has no push default and `homelab work land` lands on master like an
admin's. He may also merge his own pull requests. He has no Vault access, so
he cannot plan or apply locally: the next hourly Scheduled run applies his
push, or the "Run pipeline" button on Woodpecker repo 82 (a Run now) applies it
at once. The run that applies his commits names each of them in its Slack
audit post (`scripts/ci-run audit`).

Each non-admin clone has two Forgejo remotes, wired by the provisioner:
`forgejo` is viktor/infra, which `master` tracks and which is refreshed hourly;
`fork` is `<your-forgejo-user>/infra`, forked with your own PAT, and it is the
push default unless the roster row has `infra_push: true`. Woodpecker runs a
fork's pull request only after Viktor approves it, and Viktor merges it.

**Feature-sized work is worktree-first** (org rule, 2026-06-10): develop in an
isolated worktree (`.worktrees/<topic>`, branch `<os-user>/<topic>` off
`forgejo/master`) so concurrent agent sessions never collide in the clone.
Locked (git-crypt) clones can use plain `git worktree add`. Full lifecycle:
your own AGENTS.md.

To land a finished change from a fork:

1. Merge the latest `forgejo/master` into the branch and push it to the fork:
   `git push fork HEAD:<os-user>/<short-topic>`.
2. Open the pull request with your own PAT (`write:repository` suffices; the
   PAT also carries `write:issue` for `file-issue` and `write:user` for
   `cloud new`, which creates a repo you own). The provisioner keeps those
   three scopes on it for every roster row with `forgejo_user`
   (`ensure_forgejo_pat`). `head` names the fork owner:

```bash
TOK=$(sed -E 's#https://[^:]+:([^@]+)@.*#\1#' ~/.git-credentials)
ME=$(sed -E 's#https://([^:]+):.*#\1#' ~/.git-credentials)
curl -X POST -H "Authorization: token $TOK" -H 'Content-Type: application/json' \
  https://forgejo.viktorbarzin.me/api/v1/repos/viktor/infra/pulls \
  -d "{\"title\":\"<title>\",\"head\":\"$ME:<os-user>/<short-topic>\",\"base\":\"master\",\"body\":\"<what + why>\"}"
```

3. Leave the clone on clean `master` so the hourly refresh keeps working.

## GPU jobs (emo)

emo runs GPU work himself in his namespace `emo` (Viktor, 2026-12-27, infra#287:
"He should be allowed to use the gpu"). His default kubectl context
(`emo-browser@homelab`, a ServiceAccount token) is admin there, so his agent
needs no browser sign-in and no one else. The rest of the cluster stays
read-only for him.

The card is one Tesla T4 (15,360 MiB) on k8s-node1, shared with frigate,
immich, claude-memory, the tv Transcoder and llama-swap
(`docs/adr/0016-gpu-vram-extended-resource-budget.md`). The rules that keep
that sharing fair are enforced, not trusted:

- **Declare a seat.** A pod that requests `nvidia.com/gpu: 1` must also set
  `viktorbarzin.me/gpumem: <MiB>`, or Kyverno rejects it. The node advertises
  15,000 MiB of seats; see what is free with
  `kubectl describe node k8s-node1 | grep gpumem` (allocated vs 15k). A seat
  larger than what is free leaves the pod Pending; it does not evict the
  other GPU tenants.
- **Priority is fixed.** Kyverno gives every GPU pod here `nice-to-have-gpu`
  and every other pod `nice-to-have`. The `priority-classes` ResourceQuota in
  `emo` refuses any pod at another class, so a job here cannot evict the GPU
  tenants of a higher restart group.
- **The seat is a reservation, not a cap.** A job may burst above its seat into
  free VRAM. If the card runs short (free below 1,536 MiB, a tenant Pending on
  gpumem, or a CUDA out-of-memory error), `gpu-vram-watchdog` deletes the pod
  most over its seat, so a job that bursts can be killed. Check real free VRAM
  first with `nvidia-smi` inside the pod; llama-swap is usually idle but loads
  about 6-7 GiB when called.
- **Run Jobs, not services.** Use a `Job` with `activeDeadlineSeconds` and
  `ttlSecondsAfterFinished`, copy results out with `kubectl cp`, then delete
  it. A pod that holds a seat for days blocks other tenants' rollouts; a
  standing GPU service needs a seat in the ADR-0016 seating chart, so ask
  Viktor.

Skeleton (nodeSelector, toleration and seat are the parts that matter):

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: hunyuan3d, namespace: emo}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 7200
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      nodeSelector: {nvidia.com/gpu.present: "true"}
      tolerations: [{key: nvidia.com/gpu, operator: Exists}]
      containers:
      - name: run
        image: <cuda image>
        command: ["sleep", "7000"]   # then kubectl exec / kubectl cp
        resources:
          limits: {nvidia.com/gpu: 1, viktorbarzin.me/gpumem: 3500}
```
