# infra

My homelab, as code. It runs 100+ self-hosted services on a 6-node Kubernetes cluster. The cluster runs on Proxmox VMs on a Dell R730 in Sofia, and a London site joins over WireGuard. Everything is declared here:

- **OpenTofu through Terragrunt**, one encrypted state per stack in `stacks/`.
- **Vault** holds every secret; External Secrets copies them into the cluster.
- **Authentik** is the sign-in for every app.
- **CrowdSec** blocks bad traffic at the edge, in Traefik and in nftables on each node.
- **GitHub Actions** builds and tests every image; **Woodpecker** applies this repo and deploys apps.
- **Agents** operate it: an alert fixer that works firing alerts, an issue responder that works Forgejo issues, and the `homelab` CLI they and I use.

[![My mini datacenter, drawn steampunk. Click to explore it.](docs/images/datacenter.gif)](https://pages.viktorbarzin.me/p/3f4e609ab0717276889b3786589037f6/)

Click the picture to walk through it: the room, inside the rack, and the cluster town, with live numbers on every part. The real thing:

| | | | |
|---|---|---|---|
| ![The wall cabinet](docs/images/cabinet.jpg) | ![Server and UPS units in the rack](docs/images/rack-ups.jpg) | ![The Dell R730 with its lid off](docs/images/r730-open.jpg) | ![The Tesla T4 GPU](docs/images/tesla-t4.jpg) |
| The wall cabinet | Server and UPS | Dell R730, lid off | Tesla T4 |

This repo is built for this homelab, not as a turnkey product. Read it for the patterns and copy what fits. The canonical repo is on my Forgejo; GitHub has a mirror.

## How it works

### Sites and layers

```mermaid
flowchart TB
  subgraph sofia["Sofia"]
    r730["Dell R730<br/>Proxmox VE"]
    r730 --> opn["OPNsense VM<br/>firewall between VLANs"]
    r730 --> k8s["Kubernetes, 6 VM nodes<br/>one with a Tesla T4 GPU"]
    r730 --> nfs["NFS and block storage"]
  end
  subgraph london["London"]
    flint["Router"]
    precision["Dell Precision<br/>standby node"]
  end
  flint <-- WireGuard --> opn
  k8s --> platform["Platform: Traefik, CrowdSec, Authentik,<br/>Vault, Postgres (CNPG), Kyverno,<br/>Prometheus, Loki"]
  platform --> apps["100+ apps"]
  cf["Cloudflare"] -- tunnels --> platform
```

One server carries the cluster; the London node runs selected apps while the R730 is off for maintenance.

### Change flow

```mermaid
flowchart LR
  subgraph infra_change["Infra change"]
    commit["Commit on<br/>Forgejo master"] --> wp["Woodpecker<br/>hourly run"]
    wp --> tg["scripts/tg<br/>Terragrunt + OpenTofu"]
    tg --> cluster["Cluster"]
  end
  subgraph app_change["App change"]
    code["App repo on Forgejo"] --> mirror["GitHub mirror"]
    mirror --> gha["GitHub Actions<br/>lint, test, build"]
    gha --> ghcr["Image on ghcr.io"]
    ghcr --> deploy["Woodpecker<br/>deploy"]
    deploy --> cluster
  end
```

A push to master starts nothing; the hourly run (or an on-demand run) applies every stack that changed. Builds run off the cluster.

### Self-healing loop

```mermaid
flowchart LR
  alerts["Prometheus and Loki alerts"] --> fixer["Alert fixer agent"]
  issues["Forgejo issues"] --> responder["Issue responder agent"]
  fixer --> fix["Fix in Terraform,<br/>pushed to master"]
  responder --> fix
  fix --> apply["Woodpecker applies"]
  apply --> alerts
  fixer -. "outside cause" .-> silence["Silence"]
  fixer -. "needs a decision" .-> me["Question to me"]
  responder -. "too complex" .-> me
```

Agents fix the root cause in code, never by hand in the cluster, so every fix goes through the same apply path.

## Repository layout

| Path | What it holds |
|---|---|
| `stacks/` | One directory per service or platform component, each a Terragrunt stack with its own state |
| `modules/` | Shared modules, such as `kubernetes/ingress_factory` (ingress, auth, DNS), `kubernetes/nfs_volume` and `kubernetes/tanstack_app` |
| `terragrunt.hcl` | Root config: providers, state backend, state encryption |
| `cli/` | The `homelab` CLI (Go) |
| `scripts/` | `tg` (the Terragrunt wrapper), the cluster health check, router and host scripts |
| `playbooks/` | Ansible for the Proxmox host, the dev VM and other machines outside Kubernetes |
| `docs/architecture/` | How each system works |
| `docs/runbooks/` | How to run and recover it |
| `docs/adr/` | Decisions and their reasons |
| `AGENTS.md` | Rules every agent, and every human, follows here |

## Getting started

### Reading it

1. Start with [`docs/architecture/overview.md`](docs/architecture/overview.md), then [`networking.md`](docs/architecture/networking.md), [`security.md`](docs/architecture/security.md) and [`ci-cd.md`](docs/architecture/ci-cd.md).
2. Read [`terragrunt.hcl`](terragrunt.hcl) to see how every stack gets its providers and encrypted state.
3. Read one small stack end to end. [`stacks/cyberchef/`](stacks/cyberchef/) is a namespace, a deployment, a service and an `ingress_factory` call; most app stacks follow that shape.
4. [`stacks/_template/`](stacks/_template/) is the starting point for a new stack.

A stack is a directory with a `terragrunt.hcl` that includes the root config and a `main.tf` with the resources. Values shared across stacks come from `config.tfvars` and are passed as variables, such as `var.nfs_server` and `var.postgresql_host`.

### Reusing it

You cannot apply this repo as is. The states are encrypted, the secrets are in my Vault, and secret files in the repo are encrypted with git-crypt. Copy a module or a stack into your own setup and replace the variables and secret paths.

### Running it, with access

Contributors with an account start at [`docs/agents/contributor-onboarding.md`](docs/agents/contributor-onboarding.md). Then:

```sh
vault login -method=oidc
homelab tf plan <stack>
homelab tf apply <stack>
```

`homelab tf` wraps `scripts/tg`, which passes the state encryption key and the database connection to OpenTofu. Never run bare `terragrunt`, `tofu` or `terraform`: they cannot read the states. Every change goes through Terraform; `kubectl` is for reads and debugging.

## Further reading

- [`docs/README.md`](docs/README.md): index of the architecture docs
- [`docs/architecture/`](docs/architecture/): how each system works
- [`docs/runbooks/`](docs/runbooks/): operating and recovery steps
- [`docs/adr/`](docs/adr/): architecture decisions
- [`AGENTS.md`](AGENTS.md): the working rules for this repo
- [`cli/README.md`](cli/README.md): the `homelab` CLI
