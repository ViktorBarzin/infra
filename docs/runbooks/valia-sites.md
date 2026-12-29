# Valia sites — add / update / retire

Off-infra static sites authored by Valia (ADR-0018, CONTEXT.md "Valia site").
Serving: Cloudflare Pages. **No sync since 2026-12-27**: Viktor retired the
`valia-sites-sync` CronJob (R730 disk-operations plan), so Valia's Drive edits
no longer reach her sites and each site serves its last deploy. A deploy is a
hand `wrangler pages deploy` ("Update a site" below). Registry: `local.sites` in
`stacks/valia-sites/main.tf` — one entry per site drives the Pages project,
custom domain, public CNAME and internal split-horizon CNAME.

Current sites: `bridge` (ОбУ „Отец Паисий“ — "мост"), `stem95su` (95. СУ STEM
board).

## Add a site

1. Valia shares the Drive folder with **vbarzin@gmail.com** (viewer is enough —
   the pipeline is strictly read-only towards Drive).
2. Get the folder id from its URL (`drive.google.com/drive/folders/<ID>`).
3. Pick the **English** subdomain name (Viktor's call — CONTEXT.md naming rule).
4. Add one entry to `local.sites` in `stacks/valia-sites/main.tf`:

   ```hcl
   <name> = {
     folder_id  = "<ID>"
     src_path   = ""            # or "sub/folder" if servable files live deeper
     entry_file = "index.html"  # or whatever her main HTML file is called
     manage_dns = true
   }
   ```

5. Commit + push; CI applies. Deploy the content by hand ("Update a site"),
   then the site serves at `https://<name>.viktorbarzin.me` (custom-domain TLS takes
   ~5–10 min extra on first attach — CF returns 522 for the hostname until
   then). Internal LAN/VLAN/pod resolution appears when the hourly
   `technitium-ingress-dns-sync` next runs — trigger it early with:
   `kubectl create job --from=cronjob/technitium-ingress-dns-sync valia-dns-now -n technitium`

## Content rules (what a deploy must look like)

- Stage a copy of the **entry file** as `index.html`, so `/` works; the
  original filename keeps working too (deep links survive). Never deploy an
  empty folder: a deploy replaces the whole site.
- Deploy real files only (`.html`, images, …), not Google-native Docs/Sheets
  (`rclone --drive-skip-gdocs`). Gemini's HTML exports are fine.
- Per-file limit 25 MB (Cloudflare Pages), 20k files max — far beyond a
  1-page site.

## Update a site

On request only. Mirror the folder read-only with the shared rclone config
(`vault kv get -field=rclone_conf secret/valia-sites`, remote and flags as in
the retired sync script in git history, `stacks/valia-sites/main.tf` before
2026-12-27), stage the entry file as `index.html`, then
`CLOUDFLARE_API_TOKEN=<secret/valia-sites cloudflare_pages_token>
CLOUDFLARE_ACCOUNT_ID=<secret/valia-sites account_id> npx wrangler pages deploy
<dir> --project-name <pages project>`. Bringing the sync back is a revert of
the 2026-12-27 retirement commit; `secret/valia-sites` is kept for that.

## Rename / retire a site

Rename = retire + add (Pages projects can't be renamed). Retire:

1. Delete the entry from `local.sites`; commit + push. TF destroys the public
   CNAME + custom domain + Pages project. The LAN view follows on the next
   `internal-view-sync` run, which copies the public zone (ADR-0047).
2. That's all: no manual DNS cleanup.

## Failure modes / debugging

- **Drive auth broken** (`Drive list failed` from rclone): the shared
  `secret/valia-sites.rclone_conf` token died. The GCP OAuth app
  (`home-lab-1700868541205`) must stay published to "Production" or refresh
  tokens expire weekly (same constraint as the old stem95su conf, which this
  one was copied from). Re-mint and `vault kv patch secret/valia-sites
  rclone_conf=@…`.
- **Wrangler auth broken**: `secret/valia-sites.cloudflare_pages_token` is a
  SCOPED token (Pages Read+Write on the account, id
  `355d2c9d11579bdad1e9498dafca30d5`) — re-mint via
  `POST /user/tokens` with the Global API Key (`secret/platform`), patch
  Vault. Do NOT put the Global API Key in a pod or a script.

## History

- stem95su served in-cluster (nginx + NFS + its own rclone CronJob) until
  2026-07-03, when it was cut over to this pattern and the old stack retired
  (ADR-0018). The blocking 42.9 MB `stem_video.mp4` was compressed to 21.4 MB
  (same 1080p, ~2.5 Mbps H.264) and replaced in Valia's folder with Viktor's
  explicit one-time OK. `secret/stem95su` is superseded by
  `secret/valia-sites`; `/srv/nfs/stem-site` on the PVE host is a harmless
  leftover.
- bridge started as a hand-deployed wrangler experiment (2026-07-03, memory
  id 7085) and was adopted into the stack the same day.
- The `valia-sites-sync` CronJob (every 10 minutes from 2026-07-03, every 30
  from 2026-11-03) mirrored each folder and deployed on a manifest change. Viktor
  retired it on 2026-12-27 with its namespace, image and build workflow (R730
  disk-operations plan: 48 pods a day for a few edits a month).
