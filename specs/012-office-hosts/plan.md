# Implementation Plan: Office hosts

**Branch**: `wizard/office-hosts` | **Date**: 2026-12-28 | **Spec**: [spec.md](spec.md)

## Summary

docs.viktorbarzin.me and sheets.viktorbarzin.me become two more names for the household Nextcloud. The bare name and `/home` open the Documents folder in Files, `/new` creates or reopens a blank file, and Authentik sign-in reaches three linked accounts. Everything lands in `stacks/nextcloud`: ingress, Traefik redirects, Helm config and a start hook, plus an Authentik application.

```text
browser ──► docs.  / sheets.  (Traefik, office_ingress[host])
              │  "/", "/home"  302 ► /apps/files/files?dir=/Documents
              │  "/new"  302 ► /apps/office_hosts/new?kind=… ► newest blank, or eurooffice/new ──► editor
              │  "/s/…"  office_ingress_shares[host]: Turnstile ► Nextcloud
              └  other   ► Nextcloud (same pod as nextcloud.viktorbarzin.me)
Nextcloud ──"Log in with Authentik"──► Authentik app "Nextcloud" (group Nextcloud Users)
          ◄── id token claim nextcloud_uid (mapping from Vault) ── user_oidc, no account creation
```

## Technical Context

**Language/Version**: OpenTofu HCL via `scripts/tg`; POSIX sh for the Nextcloud start hook

**Primary Dependencies**: Nextcloud 35.0.3 (Helm chart 9.4.6), Euro-Office connector `eurooffice` 11.0.6, Nextcloud Office app 1.1.0, user_oidc (app store, supports NC 29-36), Authentik Terraform provider, Traefik `redirectRegex`

**Storage**: Nextcloud data PVC (new `Documents` folders); Vault `secret/nextcloud` key `linked_accounts` (JSON object, Authentik username to Nextcloud uid)

**Testing**: `homelab tf plan nextcloud`, then live checks in [quickstart.md](quickstart.md); `stacks/nextcloud/verify.sh` gains office-host checks

**Target Platform**: Kubernetes, namespace `nextcloud`

**Project Type**: infrastructure stack change

**Performance Goals**: `outcome.new-doc-one-step`, editor ready under 5 s

**Constraints**: nextcloud.viktorbarzin.me behaviour unchanged (`host.main-unchanged`); no hand-made Nextcloud settings (`config.repeatable`)

**Scale/Scope**: 3 accounts, 2 new hosts

## Constitution Check

| Principle | Status |
|---|---|
| I. Declared state only | Pass. Ingress, middlewares, Authentik objects and Helm values are HCL. Nextcloud app settings that live in its database are set by the start hook from the chart values, so a restart re-applies them. |
| II. Public repo | Pass. The client secret is generated into Vault and reaches the pod through an ExternalSecret; the Authentik provider keeps it in state as a registered Residual secret. Anca's and emo's Authentik usernames stay in Vault `secret/nextcloud#linked_accounts`, so the repo has no facts about them. |
| III. Docs move with the system | Pass. service-catalog `nextcloud` row, `docs/agents/service-notes.md`, glossary terms. |
| IV. Test first | Exempt: OpenTofu and config. Live checks in quickstart.md and verify.sh. |
| V. Budget outside calls | Pass. One app-store download for user_oidc, only when the app is missing. |

## Project Structure

### Documentation (this feature)

```text
specs/012-office-hosts/
├── spec.md
├── plan.md
├── research.md
├── data-model.md
├── quickstart.md
├── contracts/urls.md
└── checklists/requirements.md
```

### Source Code (repository root)

```text
stacks/nextcloud/
├── main.tf             # locals office_hosts; office_ingress, office_ingress_shares, office redirect middlewares; hook env + Secret
├── authentik.tf        # new: provider, scope mapping, group, application, binding
├── chart_values.yaml   # configs office-hosts.config.php; hooks.before-starting
├── office-hooks.sh     # new: idempotent start hook (user_oidc install + provider, Documents folders)
└── verify.sh           # office-host checks
```

**Structure Decision**: everything stays in `stacks/nextcloud`, since the hosts are Nextcloud. The main-host modules are left untouched; the office hosts get their own `for_each` modules with the same settings.

## Complexity Tracking

None.
