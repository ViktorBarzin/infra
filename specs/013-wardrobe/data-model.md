# Data model: Wardrobe

Wardrowbe owns its schema and migrates it with Alembic. The homelab creates no tables.

## Spec entities to Wardrowbe tables

| Spec entity | Wardrowbe table (1.16.0) |
|---|---|
| Household Member | `users`, `user_identities` (one row per sign-in identity, keyed by the OIDC `sub`), `user_preferences`, `families`, `family_invites` |
| Item | `clothing_items` (`status`: processing, ready, error, archived; `tagging_status`; `ai_failed_at`), `item_images`; photo files on the upload volume |
| Outfit | `outfits` (`source`: scheduled, on_demand, manual, pairing, external), `outfit_items` |
| Suggestion | an `outfits` row with `source = on_demand` |
| Wear | `item_history` (`item_id`, `outfit_id`, `worn_at`, `occasion`) |

Wardrowbe also keeps learning tables (`user_learning_profiles`, `item_pair_scores`, `outfit_performances`, `style_insights`), `wash_history`, `schedules` and notification tables. The plan sets none of them up.

## What the homelab owns

| Object | Where | Notes |
|---|---|---|
| Postgres database and role `wardrobe` | `stacks/dbaas` `app_databases`, Vault static role `pg-wardrobe` | password rotates Tuesday 10:43 UTC; backed up by the per-database dump and the WAL archive |
| Redis db 6, ACL user `wardrobe` | `stacks/redis` | arq queues `arq:tagging`, `arq:images`, caches; nothing here needs a backup, and Wardrowbe's stale-processing sweep recovers in-flight items |
| Upload volume | NFS `/srv/nfs/wardrobe`, PV/PVC `wardrobe-uploads`, mounted at `/data/uploads` | originals, cut-outs, thumbnails; owned by uid 1000; mirrored nightly and synced to the Synology |
| App secrets | Vault `secret/generated/wardrobe/app`: `secret_key` (signs Wardrowbe's JWTs), `nextauth_secret` | Secret `wardrobe-app` |
| Web client secret | Vault `secret/generated/wardrobe/oidc`: `client_secret` | Residual secret in `stacks/wardrobe` state |
| AI bearer token | Vault `secret/claude-agent-service#api_bearer_token` (existing, shared) | ExternalSecret copies that one key |
| Authentik objects | `stacks/wardrobe/authentik.tf` | providers `wardrobe`, `wardrobe-mobile`; applications `wardrobe`, `wardrobe-mobile`; bindings to `Home Server Admins` and `Home Users` on each |
