# loop

Runs periodic tasks as a **Loop** (ADR-0069): supercronic in a `loop` container of an existing pod, instead of a CronJob. How Loops work, their alerts and the steps to add one: `docs/agents/loops.md`.

The module creates no resources. It renders the crontab and returns the values the pod spec needs. Terraform cannot add blocks to a caller's `kubernetes_deployment`, so the caller writes the blocks below and takes every Loop-specific value from the module outputs.

## Inputs

| name | type | meaning |
|---|---|---|
| `tasks` | map of `{ schedule, command }` | task name (lowercase, digits, dashes) => cron schedule in UTC and one shell command line |

## Outputs

`init` (`name`, `image`, `args`), `container_name`, `command`, `port` (`name`, `number`), `volume`, `mount_path`, `image_pull_secret`, `crontab`.

## Example

From `stacks/servarr/aiostreams/main.tf`, the stremio-torrent-guard task:

```hcl
module "loop" {
  source = "../../../modules/kubernetes/loop"
  tasks = {
    stremio-torrent-guard = {
      schedule = "17 * * * *"
      command  = "python3 -u /scripts/torrent_row_guard.py"
    }
  }
}

resource "kubernetes_deployment" "aiostreams" {
  # ...
  spec {
    template {
      spec {
        image_pull_secrets {
          name = module.loop.image_pull_secret
        }
        init_container {
          name  = module.loop.init.name
          image = module.loop.init.image
          args  = module.loop.init.args
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
          }
        }
        container {
          name    = module.loop.container_name
          image   = "docker.io/library/python:3.15.3-alpine" # the job's own image
          command = module.loop.command
          port {
            name           = module.loop.port.name
            container_port = module.loop.port.number
          }
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
            read_only  = true
          }
          # the job's env, volume mounts and resources (+16Mi for supercronic)
        }
        volume {
          name = module.loop.volume
          empty_dir {}
        }
        # the job's volumes
      }
    }
  }
}
```

The namespace must also be in `ghcr_private_namespaces` (`stacks/kyverno/modules/kyverno/ghcr-credentials.tf`), because `ghcr.io/viktorbarzin/loop` is a private package.
