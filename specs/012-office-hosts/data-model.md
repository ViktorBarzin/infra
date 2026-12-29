# Data model: Office hosts

- **Office host** (`local.office_hosts` key): `docs` or `sheets`. Fields: `kind` (`docx` or `xlsx`, the file type the bare host opens), `list` (Office app category: `documents` or `spreadsheets`).
- **Linked account** (Vault `secret/nextcloud#linked_accounts`): JSON object, Authentik username to Nextcloud uid. Drives the Authentik group members, the `nextcloud_uid` claim and the `Documents` folders. Exactly 3 entries; a uid must exist in Nextcloud.
- **OIDC client**: client id `nextcloud` (main.tf local, passed to the start hook by env); `client_secret` generated into Vault `secret/generated/nextcloud/oidc` and copied into Secret `nextcloud-oidc` by an ExternalSecret.
