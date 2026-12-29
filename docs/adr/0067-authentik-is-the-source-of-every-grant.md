# ADR-0067: Authentik is the source of every Grant

- Status: accepted
- Date: 2026-12-29
- Related: GLOSSARY.md "People and access" (Person, Property, Grant); `docs/runbooks/offboard-user.md`; Cloud ADR-0003 (Cloud owns its own users)

## Context

Giving one **Person** use of the homelab took edits in four places: the Authentik `T3 Users` group, a row in `scripts/workstation/roster.yaml`, the `k8s_users` map in Vault `secret/platform`, and Cloud's own user list. Since 2026-08-17 the roster already follows `T3 Users` membership through `.woodpecker/t3-membership-sync.yml`, so who has the T3 workstation was decided in Authentik while how they have it was decided in git and Vault. Bringing Anca back on 2026-12-29 needed all four edits by hand.

## Decision

- **Authentik holds every Grant.** Membership of one Authentik group per **Property** (`T3 Users`, `Cloud Users`, `Pages Readers`, app groups) means the Person has that Grant. The Grant's settings (tier, namespaces, repos, code layout, T3 host and port) are attributes under one `homelab` key on the Person's Authentik user.
- **roster.yaml and the Vault `k8s_users` map are retired.** The workstation provisioner and the stacks that read `k8s_users` read Persons from Authentik instead.
- **`homelab person grant|revoke|show` is the admin verb.** It writes Authentik over its API, then runs the Property's own step where one exists, such as `cloud users add`. Terraform owns that the groups exist, not who is in them. Membership edits in the Authentik UI stay valid.
- **Cloud keeps its own users** (Cloud ADR-0003). The Cloud Grant calls Cloud; it does not copy Cloud's data into Authentik.

## Considered options

- **Keep tier and namespaces in git.** The roster kept `tier` in git so that a privilege change is reviewed in a diff. Rejected: anyone who can edit Authentik can already add a Person to `Home Server Admins`, so attributes add no new risk, and Authentik's event log is the audit trail.
- **A Person file in git that a reconciler pushes to Authentik, Cloud and Vault.** Rejected: it reverses the 2026-08-17 decision that membership is edited in Authentik, and it is a second copy that can drift.
- **Attributes only, with groups derived from them.** Rejected: every edge gate checks groups and would need rewriting.

## Consequences

- An Authentik outage now also stops workstation provisioning and plan-time reads of Persons, not only sign-in.
- A Grant change no longer shows up as a git diff. Review it in Authentik's event log.
