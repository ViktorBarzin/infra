# Feature Specification: People and their Grants

**Feature Branch**: `wizard/people-spec`

**Created**: 2026-12-29

**Status**: Draft

**Input**: Viktor, 2026-12-29, after bringing Anca back to the devvm by hand: "ideally we should have a homelab command that does this so it's easier and not having to make all the changes manually. maybe a user object that we can onboard to various properties." Decisions settled in the grilling of the same day; words in GLOSSARY.md "People and access" (**Person**, **Property**, **Grant**); decision in ADR-0067.

## Context

Bringing Anca back took hand edits in eight places: the Authentik `T3 Users` group, `scripts/workstation/roster.yaml`, Vault `secret/platform` `k8s_users`, Cloud's user list, the agent pool key, `stacks/authentik/forward-auth-apps.json`, the Cloudflare Worker bypass list and the lobby's T3 default. Two more places the T3 workstation needed (the devvm playbook's T3 data list and the T3 host stack apply) were found only when her T3 failed to start.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - See what a Person has (Priority: P1)

Viktor runs one command with a Person's name and reads every Property they have, with that Grant's settings, read live from where each Property is decided.

**Why this priority**: It is the check after every other story and the first thing asked when someone says "I can't get in". It changes nothing, so it can ship first.

**Independent Test**: Run `homelab person show anca` against the live homelab and compare the report with Anca's state on 2026-12-29.

**Acceptance Scenarios**:

1. **Given** Anca's state after her manual onboarding on 2026-12-29, **When** Viktor runs `homelab person show anca`, **Then** it reports the T3 workstation (namespace-owner, namespace plotting-book, workspace layout, repos app-stack and anca/agents, host t3-ancamilea on port 3775, guest wizard, agent pool on), Cloud User, namespace plotting-book, and each Authentik app group she is in.
2. **Given** a Property whose live state disagrees with its Grant (for example a T3 Grant whose T3 server does not run), **When** Viktor runs `show`, **Then** the report marks that Property as not working and says what is missing.
3. **Given** a name that matches two Authentik accounts (Anca has two), **When** Viktor runs `show`, **Then** the command lists both and changes nothing until Viktor names one.

---

### User Story 2 - Give a Person a Property (Priority: P1)

Viktor gives a Person a Property, with its settings, in one command. The command records the Grant in Authentik and runs every step that Property needs, then shows the result.

**Why this priority**: This is the ask. Every missed step on 2026-12-29 belongs to this story.

**Independent Test**: Grant a test Person the T3 workstation on a test row of each Property, then run `show` and open their T3 host.

**Acceptance Scenarios**:

1. **Given** a Person with an Authentik account and no Grants, **When** Viktor grants the T3 workstation with tier, namespaces, repos and host, **Then** within one provisioning pass the Person's T3 server runs on their host, Claude answers through the agent pool, and `show` reports the Grant as working.
2. **Given** a Person who had the T3 workstation before and still has old T3 data in their home, **When** Viktor grants it again, **Then** their old data is moved onto the T3 data volume before it is mounted, and nothing is lost.
3. **Given** a Person, **When** Viktor grants Cloud, **Then** the Person is a Cloud User, vouched with their own email.
4. **Given** a Person, **When** Viktor grants an app group, **Then** the Person is a member of that Authentik group and nothing else changes.
5. **Given** a Grant that already exists with the same settings, **When** Viktor runs the same grant again, **Then** nothing changes and the command says so.

---

### User Story 3 - Take a Property away (Priority: P2)

Viktor takes one Property away from a Person. Access ends; the Person's data and account stay, so a later grant brings them back.

**Why this priority**: Less frequent than granting, and today's runbook works, but it has the same many-places problem.

**Independent Test**: Revoke the T3 workstation from a test Person, check their T3 host refuses them, then grant it again and check their threads are back.

**Acceptance Scenarios**:

1. **Given** a Person with the T3 workstation, **When** Viktor revokes it, **Then** their T3 host refuses them, their T3 server stops, and their home, clones and T3 data stay.
2. **Given** a Person with Cloud, **When** Viktor revokes Cloud, **Then** the Person can no longer sign in to Cloud, and their Projects are untouched.

---

### Edge Cases

- Authentik does not answer: `show` fails with that reason. Provisioning and plan-time reads make no change and do not treat the missing answer as "nobody has any Grant".
- A Grant names a namespace another Person already owns: the grant is refused before anything is written.
- A Grant's settings are invalid (unknown tier, a port another Person holds, a repo the Person cannot read): the grant is refused before anything is written, and the message names the setting.
- A step after the Authentik write fails (Cloud down, a stack apply fails): the command reports which step failed, the Grant stays recorded, and running the same grant again finishes the remaining steps.
- Someone edits group membership in the Authentik UI: the next provisioning pass and the next stack apply follow it, as a command grant would.
- The Person is Viktor or an admin: the same rules apply; an admin tier is a setting of the T3 Grant.

## Requirements *(mandatory)*

### Functional Requirements

- **source.authentik**: Authentik MUST be the only place that decides which Grants a Person has: membership of the Property's Authentik group.
- **source.settings-on-person**: A Grant's settings and the Person's identities (OS user, k8s user, Forgejo login, GitHub login) MUST be stored on the Person's Authentik account, under one `homelab` key.
- **source.no-copies**: No other file or secret MAY hold a second copy of who has a Grant or of its settings. `scripts/workstation/roster.yaml` and the Vault `k8s_users` map MUST be gone when this area is done.
- **source.cloud-owns-cloud**: The Cloud Grant MUST be decided by Cloud's own user list; Authentik holds nothing about it.
- **cmd.admins-only**: Only admins MAY run `grant` and `revoke`.
- **cmd.show-live**: `show` MUST read each Property from where it is decided and from the live system it controls, not from a cache.
- **cmd.show-flags-broken**: `show` MUST mark a Grant whose live system does not match it (for example a T3 server that does not run, a host that does not answer).
- **cmd.ambiguous-person**: A name that matches more than one Authentik account MUST stop the command before any change.
- **cmd.validate-first**: `grant` MUST check every setting before it writes anything.
- **cmd.idempotent**: Running the same `grant` or `revoke` twice MUST leave the same state as running it once, and a rerun MUST finish steps a failed run left undone.
- **cmd.reports-steps**: `grant` and `revoke` MUST print each step they ran and its result, and end with the `show` report for that Property.
- **t3.everything-follows**: Granting the T3 workstation MUST bring up, with no other edit: the OS account and clones, the Person's T3 host and its sign-in rule, the host's routes, the T3 data mount, the agent pool key, the lobby default when asked, and the Person's namespaces.
- **t3.returning-data-moved**: A returning Person's old T3 data MUST be moved onto the T3 data volume before the mount, never hidden by it.
- **t3.revoke-keeps-data**: Revoking the T3 workstation MUST keep the account, home, clones and T3 data (offboard runbook part A1).
- **namespace.from-authentik**: Every stack that today reads `k8s_users` MUST read namespace owners and tiers from Authentik.
- **apps.group-only**: An app-group Grant MUST change only that group's membership.
- **provision.no-empty-read**: When Authentik cannot be read, the provisioner and the stacks MUST stop without changes rather than act on an empty list.

### Key Entities

- **Person**: one human, known by one Authentik account that holds their identities.
- **Property**: something a Person can be given: in version 1 the T3 workstation, Cloud, a k8s namespace and each group-gated app.
- **Grant**: one Person's use of one Property, with that Property's settings.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **outcome.one-command-onboard**: Bringing back a Person like Anca takes one `grant` per Property and no hand edit anywhere else.
- **outcome.show-matches-anca**: `homelab person show anca` reports every item listed in User Story 1, scenario 1, with no item missing or wrong.
- **outcome.no-missed-step**: A new T3 Person's T3 server runs and their host answers after one grant and one provisioning pass, with no failure found afterwards.
- **outcome.one-place**: After this area is done, a search of the repo and Vault finds no list of who has the T3 workstation or a namespace outside Authentik.

## Assumptions

- Authentik user attributes can hold the settings and are readable by the provisioner and at plan time.
- The provisioner keeps its hourly and daily runs; a grant may start one run at once.
- Lobby and Cloud keep their own interfaces; this area calls them.
- The existing three T3 Persons (wizard, emo, ivanpetrov) and Anca move from the roster and `k8s_users` to Authentik once, with their current settings.
