# Research: Office hosts

All facts checked against the live cluster or upstream source on 2026-12-28.

## R1 Home page per file type
- **Decision** (2026-12-29): the Documents folder in Nextcloud Files, `/apps/files/files?dir=/Documents`, on both hosts. It has the per-file menu (rename, move or copy, delete, share, download, versions) and a New button for documents and spreadsheets.
- **Earlier decision** (2026-12-28): Nextcloud's bundled Office app, `/apps/office/documents` and `/apps/office/spreadsheets`. Office 1.1.0 has no per-file menu, and nextcloud/office has no issue or PR for one.
- **Rationale**: it already shows Create new, recent files, Mine and Shared with me; checked at 1280 and 390 px.
- **Alternatives**: CryptPad (own accounts, encrypted files agents cannot read), a custom landing app, OnlyOffice DocSpace.

## R2 Create a file from a link
- **Decision**: 302 from the bare host to `GET /apps/eurooffice/new?name=…&dir=/Documents`.
- **Rationale**: `EditorController::createNew` is `NoCSRFRequired`, uses `getNonExistingName` (adds " (2)"), and redirects to the editor. Signed out, Nextcloud sends the visitor to `/login?redirect_url=…`. The target folder must exist, so the hook creates `Documents`.

## R3 Serving Nextcloud on more hosts
- **Decision**: add the hosts to `trusted_domains` in a chart config file. `overwritehost` stays unset and `overwrite.cli.url` stays nextcloud., so pages and share links use the request host and background jobs use the main host.
- **Euro-Office**: its `frame-ancestors` already allows `*.viktorbarzin.me`. It fetches and saves files through `StorageUrl` (nextcloud.), which is independent of the browser host.

## R4 Sign-in
- **Decision**: user_oidc with `auto_provision => false`, `--unique-uid=0`, `--mapping-uid=nextcloud_uid`.
- **Rationale**: with auto_provision off, `LoginController` signs in `userManager->get(<claim>)` and returns 403 when it is null; it creates nothing and does not overwrite profile fields. The default password form stays, with a "Log in with Authentik" button.
- **Mapping**: an Authentik scope mapping emits `nextcloud_uid` only for linked users. The mapping comes from Vault so that people other than Viktor stay out of the public repo.

## R5 Repeatable Nextcloud settings
- **Decision**: chart `nextcloud.hooks.before-starting`, which the image runs on every container start.
- **Alternatives**: a one-off occ run (not repeatable); a Kubernetes Job (runs out of band of pod restarts, needs a copy of the volumes).
