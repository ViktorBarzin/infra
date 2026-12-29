# Quickstart: validate Wardrobe

Prerequisites: `vault login -method=oidc`; `redis`, `dbaas`, `vault` and `wardrobe` applied, in that order; `stacks/wardrobe/verify.sh` passed. Budget: about 40 AI calls, about $2 (Constitution V). Use a test set of 15 garment photos taken on the iPhone. Signed-in browser steps use `homelab browser as wizard --reason wardrobe-quickstart --format playwright` in the Playwright MCP; save screenshots under `~/.local/share/chat-images/<date>/`.

## Service

1. `curl -sI https://wardrobe.viktorbarzin.me/` answers 200 or a redirect to the login page, and `curl -s https://wardrobe.viktorbarzin.me/api/v1/health` returns `{"status":"healthy"}`. Uptime Kuma lists a monitor for the host (`ops.uptime-check`).
2. `curl -s https://wardrobe.viktorbarzin.me/api/v1/auth/config` returns `"enabled":true`, the issuer `https://authentik.viktorbarzin.me/application/o/wardrobe` and `"client_id":"wardrobe-mobile"`. `curl -s https://authentik.viktorbarzin.me/application/o/wardrobe/.well-known/openid-configuration | jq -r .issuer` prints `https://authentik.viktorbarzin.me/`.
3. `curl -s https://wardrobe.viktorbarzin.me/api/v1/capabilities` shows `"vision":true,"text":true`.

## Access

4. Signed out, open the site in Playwright: it ends on the Wardrowbe login or Authentik, and `curl -s -o /dev/null -w '%{http_code}' https://wardrobe.viktorbarzin.me/api/v1/items` prints 401 (`access.household-only`, `outcome.outsiders-blocked`, US4 scenario 2).
5. In the Authentik admin API, check each application's bindings: only `Home Server Admins` and `Home Users`. Open `https://authentik.viktorbarzin.me/application/o/authorize/?client_id=wardrobe&response_type=code&scope=openid&redirect_uri=https%3A%2F%2Fwardrobe.viktorbarzin.me%2Fapi%2Fauth%2Fcallback%2Foidc` as a test account outside both groups: Authentik refuses it (`outcome.outsiders-blocked`).
6. Signed in as wizard: the dashboard loads and is empty (US1 precondition).

## Catalogue (US1)

7. Add 3 photos through the web upload. Each item shows type, colours, pattern and season within 30 s of upload; then press Remove background on one item and Bulk remove on the rest, and each photo shows only the garment (`item.remove-background`); time it from the upload request to the tags appearing (`item.create-from-photo`, `item.auto-tags`, US1 scenario 1). `kubectl -n wardrobe logs deploy/wardrobe-backend -c worker` shows `POST .../chat/completions` to claude-agent-restricted and no other AI host (`ai.single-provider`).
8. Change one item's type and colour, reload, and trigger "re-analyze": the edited values stay (`item.edit-tags`, US1 scenario 2).
9. Read the client IP in the api container's access log for step 7's requests: it must be the devvm's public address, not a 10.x pod address. If not, `TRUSTED_PROXY_COUNT` is wrong.
10. Tag failure (`item.tag-failure-visible`, US1 scenario 3): upload a JPEG truncated to its first 4 KB. If the upload is refused before tagging, run instead `kubectl -n wardrobe set env deploy/wardrobe-backend -c worker AI_VISION_MODEL=nonexistent`, upload one photo, then `homelab tf apply wardrobe` to put the model back. The item shows a failed state with a reason, never as a finished item, and its retry button works after 120 s.
11. Add the other 12 photos from the iPhone app (step 15 first). Count items whose type needed a fix: at most 1 in 10 (`outcome.tags-mostly-right`). One photo with two garments gets one main tag; one non-garment photo can be deleted (edge cases).

## Suggestions (US2)

12. With 15 items, ask for an office outfit: it appears within 30 s, and every piece links to an owned item (`suggest.owned-items-only`, `outcome.suggestion-under-30s`, US2 scenario 1).
13. Set the location to a place with rain or under 10 °C on the day (Settings or browser location). The outfit has an outer layer and no summer-only item, and the page shows the weather it used (`suggest.weather-and-occasion`, US2 scenario 2).
14. Make the suggestion service fail: `kubectl -n wardrobe set env deploy/wardrobe-backend -c api AI_TEXT_MODEL=nonexistent`, ask for an outfit, and check the page shows an error with a way to try again. Run `homelab tf apply wardrobe` to restore the model; "try again" then returns an outfit (US2 scenario 3).

## iPhone (US4)

15. On the iPhone, on mobile data with Wi-Fi off: install Wardrowbe from the App Store, enter `https://wardrobe.viktorbarzin.me`, sign in with the household account, add one photo. `homelab ios shot <file> --app <Wardrowbe bundle id>` after sign-in and after the item is tagged (`access.phone-app-sign-in`, US4 scenario 1). The same items appear in the web app, so both clients map to one account.

## Outfits and calendar (US3)

16. Build an outfit from 3 items and save it; plan it for tomorrow; mark it worn. The calendar shows it on that date and each item's history shows the wear (`outfit.build-manual`, `outfit.calendar`, US3 scenarios 1-3).

## Household (US5)

17. Sign in as a Home Users member: they get an empty wardrobe of their own and none of Viktor's items. Viktor shares the Family invite code; they join, and their items stay separate (`access.invite-household`, US5 scenario 1).

## Data

18. Count rows and files: `homelab k8s db wardrobe -- "select (select count(*) from clothing_items), (select count(*) from outfits)"` and `ls /srv/nfs/wardrobe | wc -l` on the PVE host. Run `kubectl -n wardrobe rollout restart deploy/wardrobe-backend deploy/wardrobe-frontend`, wait for ready, count again: 100% match and every photo loads (`data.survives-restart`, `outcome.no-lost-data`).
19. After the next nightly chain: `/backup/per-db/wardrobe/` has a dump from that night and the Synology copy of `/srv/nfs/wardrobe` has today's files (`data.backed-up`).
20. Settings shows no notification channel set up by the server, and the worker log shows no ntfy or SMTP send over the test (`suggest.in-app-only`).
