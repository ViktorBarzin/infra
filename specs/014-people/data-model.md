# Data model: People and their Grants

## Person

One Authentik user. Identity is the Authentik `pk`; the CLI accepts the username, the email, the `os_user` or the `k8s_user`, and stops on more than one match (`cmd.ambiguous-person`).

`attributes.homelab`:

| Key | Type | Meaning |
|---|---|---|
| `os_user` | string | devvm account name; required for the T3 Grant |
| `k8s_user` | string | name in RBAC and Vault identities; required for a namespace Grant |
| `full_name` | string | shown on the devvm account |
| `forgejo` | string | Forgejo login |
| `github` | string | GitHub login |
| `t3` | object | T3 Grant settings, below |
| `k8s` | object | `domains` (list), `quota` (`cpu_requests`, `memory_requests`, `memory_limits`, `pods`) |

## Property and its Grant

| Property | The Grant is | Settings live in |
|---|---|---|
| T3 workstation | member of `T3 Users` | `homelab.t3` |
| k8s tier | member of one of `kubernetes-admins`, `kubernetes-power-users`, `kubernetes-namespace-owners` | group name |
| k8s namespace `<ns>` | member of `kubernetes-namespace-owner-<ns>` | `homelab.k8s` |
| Cloud | a Cloud User (Cloud's database) | Cloud |
| App `<app>` | member of that app's group | none |

`homelab.t3`: `code_layout` (`single`, `workspace`), `repos` (list), `agents_repo`, `dotfiles`, `extra_groups` (list), `infra_push` (bool), `t3_port` (int, unique), `t3_host` (string, unique), `t3_guests` (list of os_user), `t3_serve` (bool), `t3_default` (bool), `parked` (bool), `claude_auth` (bool), `agent_pool` (bool), `session_viewer` (bool). Defaults are the roster's defaults today.

## Validation (`cmd.validate-first`)

- `t3_port` in 3773-3779 and held by no other Person; `t3_host` held by no other Person.
- A namespace is owned by at most one Person.
- Each `t3_guests` entry is another Person's `os_user`.
- Each repo is readable with the Person's own Forgejo login.
- A tier group is exactly one per Person with any k8s Grant.

## States of a Grant (as `show` reports them)

`granted and working` | `granted, not working: <what is missing>` | `not granted`. A revoke moves a Grant to `not granted`; the Person's data stays.
