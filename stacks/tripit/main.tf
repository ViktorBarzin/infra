variable "image_tag" {
  type        = string
  default     = "latest"
  description = "tripit image tag. Use 8-char git SHA in CI; :latest only for local trials."
}

variable "postgresql_host" { type = string }

variable "nfs_server" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  namespace = "tripit"
  # Image now built OFF-INFRA by GitHub Actions, pushed to GHCR (private), 2026-06-09:
  # Forgejo viktor/tripit push-mirrors -> private ViktorBarzin/tripit GitHub repo ->
  # GHA builds + pushes ghcr.io/viktorbarzin/tripit. Removes both the build IO and the
  # Forgejo/sdc registry push from the homelab. Running tag is set via `kubectl set
  # image` (image is CI_SETS_IMAGE below); CronJobs track :latest.
  image = "ghcr.io/viktorbarzin/tripit:${var.image_tag}"
  labels = {
    app = "tripit"
  }

  # Env shared by the Deployment app container and the worker CronJobs.
  # Real integrations: FLIGHT_PROVIDER=aerodatabox + RAIL_PROVIDER=realtimetrains
  # (keys via the tripit-secrets ExternalSecret), WEATHER_PROVIDER=openmeteo,
  # GEOCODER_PROVIDER=openmeteo, PUSH_PROVIDER=webpush. LLM_MODE=claude_agent
  # (claude-agent-service only, no-tools mode; tripit ADR-0067) so the Deployment can run
  # real extraction for in-app reel-URL paste (#120) and booking share; the reel
  # route uses REEL_GEOCODER_PROVIDER=nominatim. MAIL_INGEST_ENABLED=false here
  # (the ingest-plans CronJob overrides it to true).
  # AUTH_MODE=normal (tripit ADR-0028, #96): the backend authenticates ONLY its
  # own TripIt session (cookie or Bearer JWT) — the legacy Authentik OIDC-bearer
  # and forward-auth arms were removed once the Shell moved onto TripIt sessions
  # (#94) and the cutover stopped injecting X-authentik-*. OIDC_* below stays: the
  # "Log in with Authentik" web login and the Shell's /api/auth/exchange validate
  # Authentik tokens against the same JWKS only to MINT a TripIt session.
  # STORAGE_DIR points at the RWX NFS PVC — the app's default ./var is not
  # writable by the non-root user.
  app_env = {
    AUTH_MODE = "normal"
    # Product events and errors (telemetry.tf, infra ADR-0041, tripit ADR-0077).
    # Without TELEMETRY_WRITE_KEY from tripit-telemetry the app sends nothing.
    TELEMETRY_HOST        = "http://event-pipeline.rybbit.svc.cluster.local"
    TELEMETRY_ENVIRONMENT = "production"
    # Open-signup abuse controls sit behind Traefik (tripit ADR-0028, #95): trust
    # the proxy's X-Forwarded-For so the per-IP rate-limit keys on the real client,
    # not the shared ingress pod IP. (The PoW captcha is the primary control.)
    TRUST_FORWARDED_FOR = "true"
    OIDC_ISSUER         = "https://authentik.viktorbarzin.me/application/o/tripit-app/"
    OIDC_JWKS_URL       = "https://authentik.viktorbarzin.me/application/o/tripit-app/jwks/"
    OIDC_AUDIENCE       = "tripit-app"
    # OTA Web bundles (ADR-0014): the signed zip URL must point at the
    # bearer-only host — the in-app request-derived base would be wrong
    # behind the proxy (uvicorn doesn't trust forwarded headers).
    BUNDLE_PUBLIC_BASE   = "https://tripit-api.viktorbarzin.me"
    SERVE_FRONTEND_DIR   = "/app/frontend_build"
    STORAGE_DIR          = "/data/documents"
    PERSONAL_STORAGE_DIR = "/data/personal-documents"
    # Live flight status via AeroDataBox (RapidAPI). Free BASIC plan = 600
    # units/month, 1 unit per flight-by-number call, gate/terminal included.
    # AERODATABOX_API_KEY arrives via the tripit-secrets ExternalSecret;
    # AERODATABOX_BASE_URL defaults to the RapidAPI host in config.
    FLIGHT_PROVIDER = "aerodatabox"
    # Live plane positions for the public Radar page via the adsb.fi open data
    # API (no key, 1 request/second per IP, personal non-commercial use, must
    # credit adsb.fi). The backend caches each map cell and spaces all requests
    # at least 1 s apart. tripit ADR-0079.
    RADAR_PROVIDER = "adsbfi"
    # UK rail status via Realtime Trains (data.rtt.io). RTT_API_TOKEN (a
    # long-life refresh token, already in Vault) arrives via tripit-secrets; the
    # adapter exchanges it for short-life access tokens. On-demand only — no
    # rail poller CronJob, so rail status is fetched when a segment is opened.
    RAIL_PROVIDER    = "realtimetrains"
    WEATHER_PROVIDER = "openmeteo"
    # Geocodes lodging addresses -> coords for the per-city itinerary weather
    # (Open-Meteo keyless geocoding API; results cached in the geocode_cache table).
    GEOCODER_PROVIDER = "openmeteo"
    PUSH_PROVIDER     = "webpush"
    # Real LLM on the Deployment too (was fake): in-app reel-URL paste (#120) and
    # booking share run ingest in the web pod. Since 2026-10-11 every read goes to
    # claude-agent-service alone, in its no-tools mode, with no llama leg (tripit
    # ADR-0067, superseding ADR-0033); llama-swap is kept for paperless-ngx's native AI only.
    LLM_MODE = "claude_agent"
    # Reel-route POI geocoding (ADR-0031/0033) for the in-app paste path too.
    REEL_GEOCODER_PROVIDER = "nominatim"
    # Names a coordinate: the Route map's pin-add (ADR-0039) and the place a
    # Local sound pick starts from (ADR-0072). Was unset, so prod ran the fake
    # and named every point "Pinpoint <lat>,<lon>, Fakeland".
    REVERSE_GEOCODE_PROVIDER = "nominatim"
    # The REEL FETCHER (ADR-0031): anonymous IG/TikTok read via yt-dlp (the IG
    # internal-API path is an optional optimisation gated on IG_GRAPHQL_DOC_ID;
    # unset = yt-dlp only, which works). Was UNSET -> FakeReelExtractor returned a
    # CANNED caption, so every pasted/forwarded reel produced a DUMMY place.
    # Verified: yt-dlp reads a real IG /p/ caption from the cluster, no doc_id.
    REEL_PROVIDER       = "anonymous"
    MAIL_INGEST_ENABLED = "false"
    # Outbound mail (native-auth signup-verification + account recovery, linked-
    # email verification, trip-share invites) — submitted via the cluster
    # mailserver authenticated as spam@ (SMTP_USER), but sent From:
    # trips@viktorbarzin.me (SMTP_FROM; tripit ADR-0028). docker-mailserver
    # SPOOF_PROTECTION requires the login to "own" the From; an explicit
    # trips@ -> spam@ virtual alias grants that (see mailserver extra/aliases.txt)
    # and routes inbound trips@ to spam@. Relays out via Brevo. SMTP_PASSWORD comes
    # from tripit-secrets (the existing PLANS_IMAP_PASSWORD = spam@'s password).
    # PUBLIC_BASE_URL builds the links mailed to recipients.
    EMAIL_PROVIDER  = "smtp"
    SMTP_HOST       = "mailserver.mailserver.svc"
    SMTP_PORT       = "587"
    SMTP_USER       = "spam@viktorbarzin.me"
    SMTP_FROM       = "trips@viktorbarzin.me"
    PUBLIC_BASE_URL = "https://tripit.viktorbarzin.me"
    # Narrator audio (ADR-0004): Chatterbox via the in-cluster `tts` stack.
    # OpenAI-compatible /v1/audio/speech; the bake POSTs best-effort synth
    # requests, so a down/Pending Chatterbox is a clean skip (browser-TTS
    # fallback), never a bake error. ClusterIP-only → no token. Note: the mode
    # is `openai_compatible` (tripit renamed it from `chatterbox`); TTS_MODEL is
    # still the `chatterbox` family string tripit sends as the OpenAI `model`.
    TTS_MODE     = "openai_compatible"
    TTS_BASE_URL = "http://chatterbox-tts.tts.svc.cluster.local:8000"
    TTS_MODEL    = "chatterbox"
    # Flight FARE source for Decision cells + Routing leg pricing (tripit
    # ADR-0046, code-3zue). `fli` hits Google Flights' internal RPC over plain
    # HTTP — dozens of priced results per sub-second call, no browser, and NO
    # min-interval gate, so Routing (ADR-0024) can price many legs concurrently.
    # This SUPERSEDES the old `playwright` Google-Flights browser scrape (issue
    # #18), which priced everything None in prod: fli is bulk-friendly where the
    # browser was not. NOTE: FareMode `fli` only exists in images >= the ADR-0046
    # code-3zue slice (live in 3005b3dd), so this env landed AFTER that rollout —
    # same image-first hold-order as before (an older image crash-loops on the
    # unknown enum). fli needs no CDP/browser; FARE_CDP_URL is retained only for
    # a manual revert to FARE_PROVIDER=playwright and is otherwise unused.
    FARE_PROVIDER = "fli"
    # Exchange rates: ECB reference rates via Frankfurter (keyless, cached 24h in
    # the pod). They convert Decision cost cells and show a segment's Price paid
    # in pounds (tripit ADR-0080). Was unset, so prod used the fake fixed table.
    # api.frankfurter.app now 301s here and the adapter does not follow redirects.
    FX_PROVIDER          = "frankfurter"
    FRANKFURTER_BASE_URL = "https://api.frankfurter.dev/v1"
    FARE_CDP_URL         = "http://chrome-service.chrome-service.svc.cluster.local:9222"
    # Live flight-Offer search (tripit ADR-0046): concrete flights (airline,
    # times, stops, price, fare brand, cabin/checked bag counts) scraped from
    # Momondo via the SHARED in-cluster FlareSolverr in ns servarr — the *arr
    # indexers' Cloudflare-bypass browser (a real browser that renders Momondo's
    # SPA; verified rendering result cards from the cluster egress IP with no
    # Cloudflare challenge). Same rate-limit/cache/back-off + degrade-to-empty
    # contract as FARE_PROVIDER; one serial shared browser, so this is for
    # low-volume individual (route,date) lookups only, never bulk sweeps. NOTE:
    # OfferMode `momondo` only exists in images >= the ADR-0046 offer slice
    # (live in dec7b61e), so this env lands AFTER that rollout — same image-first
    # hold-order as FARE_PROVIDER (an older image would crash-loop on the enum).
    OFFER_PROVIDER         = "momondo"
    OFFER_FLARESOLVERR_URL = "http://flaresolverr.servarr.svc.cluster.local:80/v1"
    # Live lodging-price scrape (tripit ADR-0025, issue #78): the lodging twin of
    # FARE_PROVIDER — Playwright driving the SHARED chrome-service browser over CDP
    # to read Booking.com + Airbnb nightly rates. Same rate-limit/cache/back-off +
    # degrade-to-manual contract; reuses the chrome-service NetworkPolicy admission
    # on the namespace below (no per-pod browser). LodgingMode `playwright` only
    # exists in images >= the #78 slice (live in 03973b5), so this env lands after
    # that rollout — same image-first hold-order as FARE/CALENDAR/RESEARCH above.
    LODGING_PROVIDER = "playwright"
    LODGING_CDP_URL  = "http://chrome-service.chrome-service.svc.cluster.local:9222"
    # Anonymous Booking.com property SEARCH (GET /api/lodging/search, `tripit
    # lodging search`) — distinct from LODGING_PROVIDER above, which prices ONE
    # representative area rate. Calls Booking.com's own FullSearch GraphQL over
    # plain HTTP: no browser, no cookies, no credentials, so there is nothing to
    # configure but the switch. Defaults OFF in the app so tests and local dev
    # never call out; prod opts in here. Stays SIGNED OUT deliberately — prices
    # are public (geniusLevel 0) and no account is ever attached.
    LODGING_SEARCH_ENABLED = "1"
    # Calendar-conflict column (tripit issue #19): read the owner's Nextcloud
    # calendar over CalDAV to flag date clashes on a planning Option. Base +
    # user are non-secret; the app-password arrives via tripit-secrets. Same
    # image-first hold-order as FARE_PROVIDER — `nextcloud` mode only exists in
    # images >= the #19 slice (older images crash-loop on the unknown enum).
    CALENDAR_CONFLICT_PROVIDER = "nextcloud"
    NEXTCLOUD_CALDAV_BASE      = "https://nextcloud.viktorbarzin.me/remote.php/dav"
    NEXTCLOUD_CALDAV_USER      = "admin"
    # Live "Research this" agent (tripit issue #23, ADR-0008): opt-in per-Decision
    # research via the in-cluster claude-agent-service (the `trip-planner` agent),
    # budget-capped ~$2/run, bounded to a wall-clock deadline so a slow agent
    # degrades to "found nothing" rather than a 504. Reuses CLAUDE_AGENT_TOKEN
    # (already in tripit-secrets, shared with the tour ScriptWriter + planner bot)
    # — shares the Anthropic OAuth quota, hence opt-in not always-on. Flipped live
    # 2026-06-11 after a prod-pod behaviour review (country_when proposed
    # not-yet-visited countries + real UK bank-holiday leave windows + fares).
    # `claude_agent` mode requires images >= the #23 slice (already deployed).
    RESEARCH_PROVIDER = "claude_agent"
    # Stay cover photos (tripit issue #47, ADR-0017): auto-fetch each picked
    # city's Wikipedia lead image (keyless REST summary API, "City, Country"
    # first), downloaded into the app's STORAGE_DIR (never hotlinked) and
    # served by the backend; editable per Stay (URL/upload). Fetches run
    # post-commit under an 8s budget and degrade to a placeholder — never
    # block trip creation. `wikipedia` mode requires images >= the #47 slice
    # (older images crash-loop on the unknown enum) — landed after that
    # image rolled out, same hold-order as FARE/CALENDAR/RESEARCH above.
    CITY_IMAGE_PROVIDER = "wikipedia"
    # Re-applied 2026-06-14: a69847a0 (the commit that added this) was never
    # terraform-applied — its CI run skipped the tripit stack (changed-stack
    # diff race), so the env never landed in-cluster and the provider fell back
    # to the fake 1x1-PNG, leaving every trip/stay cover blank. This touch forces
    # the tripit stack to re-apply and reconcile the drift.
    # Tour-guide content pipeline (tripit#24/#25): these three default to `fake`
    # in tripit's config, which is what shipped dark on 2026-06-08 — prod only
    # ever showed the placeholder "Sight 1". Real providers: Wikipedia GeoSearch
    # discovery, the five web story sources, and the claude-agent-service script
    # writer (CLAUDE_AGENT_TOKEN already in tripit-secrets).
    # wikipedia+llm = GeoSearch merged with claude-agent-service "what's worth
    # seeing here" proposals (tripit#29); the place resolver backs manual sight
    # search AND LLM-proposal resolution — its fake default is the same class of
    # gap that shipped the feature dark, so set it explicitly.
    SIGHT_DISCOVERY_PROVIDER = "wikipedia+llm"
    # claude-agent-restricted: the agent service pod with no infra rights
    # (stacks/claude-agent-service/restricted.tf). The app's default is the
    # main pod, which only Viktor-tier callers reach since 2026-11-15.
    CLAUDE_AGENT_URL    = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080"
    STORY_SOURCE_MODE   = "web"
    SCRIPT_WRITER_MODE  = "chat"
    PLACE_RESOLVER_MODE = "wikipedia"
    # Saved Place preview photos (tripit ADR-0035/0040): the Wikipedia lead-image
    # fetcher behind manual-add-time photos and the backfill sweep. Same fake-
    # default gap as the resolver above — never set, so prod silently ran the
    # fake and hand-added places (and any backfill) would store placeholder
    # PNGs instead of real photos.
    PLACE_PHOTO_PROVIDER = "wikipedia"
    # Location history (tripit's DAWARICH_URL ADR). DAWARICH_URL turns it on for
    # this install and is the default Dawarich a user sees when linking their
    # own account; a user may link a different Dawarich instead. One setting
    # serves the Travel year Country days (ADR-0060) and the transport nudge, so
    # it lives here and reaches the Deployment and every worker. Requests to
    # DAWARICH_URL's origin are trusted: they go to DAWARICH_INTERNAL_URL with
    # DAWARICH_URL's host as the Host header, dawarich.viktorbarzin.me here (the
    # reasons are on the sync-country-days CronJob). The app uses that route for
    # no other origin, and a Dawarich a user links themselves must still pass
    # the public-address guard.
    DAWARICH_URL          = "https://dawarich.viktorbarzin.me"
    DAWARICH_INTERNAL_URL = "http://dawarich.dawarich.svc.cluster.local"
    # Local sound (tripit ADR-0072..0074): the real Spotify Web API through
    # tripit's own Spotify app (SPOTIFY_CLIENT_ID/SECRET from secret/tripit
    # below), and Claude curation through claude-agent-service with WebSearch
    # (the CLAUDE_AGENT_TOKEN the narration writer already uses). Spotify's
    # redirect URI on that app is https://tripit.viktorbarzin.me/api/spotify-link/callback.
    SPOTIFY_PROVIDER = "spotify"
    SOUND_CURATOR    = "claude_agent"
  }
}

resource "kubernetes_namespace" "tripit" {
  metadata {
    name = local.namespace
    labels = {
      tier              = local.tiers.aux
      "istio-injection" = "disabled"
      # Admit this namespace through chrome-service's CDP NetworkPolicy
      # (chrome-service-ws-ingress) — the fare scrape (#18) drives the
      # shared browser on :9222.
      "chrome-service.viktorbarzin.me/client" = "true"
      "restart-group"                         = "3-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label.
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# GHCR pull secret: the ghcr-credentials Secret in this namespace is cloned in
# by the kyverno stack's sync-ghcr-credentials ClusterPolicy (allowlisted
# private-ghcr namespaces only — ADR-0002). Source of truth:
# stacks/kyverno/modules/kyverno/ghcr-credentials.tf.

# App secrets — seed these in Vault before applying:
#   secret/tripit
#     VAPID_PUBLIC_KEY      — Web Push (VAPID) public key for push subscriptions
#     VAPID_PRIVATE_KEY     — Web Push (VAPID) private key
#     VAPID_SUBJECT         — VAPID subject (mailto: or https: URL)
#     CALENDAR_TOKEN_SECRET — HMAC secret used to mint/verify the per-user
#                             .ics calendar feed tokens (the /api/calendar
#                             carve-out is gated by these tokens, not Authentik)
#
# Schema in CNPG: `tripit` (alembic creates tables on first migrate).
# DB user: created via Vault database engine — see static-creds/pg-tripit.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tripit-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tripit-secrets"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        # HS256 key signing TripIt's OWN session JWTs (tripit ADR-0028, #90).
        # Delivered via env_from -> SESSION_SIGNING_KEY env; the app fails closed
        # (TripIt sessions disabled) until this real key replaces the dev default.
        { secretKey = "SESSION_SIGNING_KEY", remoteRef = { key = "tripit", property = "SESSION_SIGNING_KEY" } },
        { secretKey = "VAPID_PUBLIC_KEY", remoteRef = { key = "tripit", property = "VAPID_PUBLIC_KEY" } },
        { secretKey = "VAPID_PRIVATE_KEY", remoteRef = { key = "tripit", property = "VAPID_PRIVATE_KEY" } },
        { secretKey = "VAPID_SUBJECT", remoteRef = { key = "tripit", property = "VAPID_SUBJECT" } },
        { secretKey = "CALENDAR_TOKEN_SECRET", remoteRef = { key = "tripit", property = "CALENDAR_TOKEN_SECRET" } },
        # HMAC secret signing the short-lived OTA Web-bundle zip URLs (ADR-0014
        # addendum; the Shell's native downloader can't send auth headers).
        { secretKey = "BUNDLE_TOKEN_SECRET", remoteRef = { key = "tripit", property = "BUNDLE_TOKEN_SECRET" } },
        { secretKey = "DOCUMENT_ENCRYPTION_KEY", remoteRef = { key = "tripit", property = "DOCUMENT_ENCRYPTION_KEY" } },
        { secretKey = "IMAP_PASSWORD", remoteRef = { key = "tripit", property = "IMAP_PASSWORD" } },
        # spam@viktorbarzin.me password — used only by the ingest-plans CronJob
        # (forward-to-parse via the @viktorbarzin.me -> spam@ catch-all).
        { secretKey = "PLANS_IMAP_PASSWORD", remoteRef = { key = "tripit", property = "PLANS_IMAP_PASSWORD" } },
        # Proactive nudges (travel-agent merged into tripit): Slack bot token for
        # chat.postMessage + Dawarich read API key for the current-location
        # lookup. Seeded into secret/tripit from secret/travel-agent and
        # secret/owntracks respectively.
        { secretKey = "SLACK_BOT_TOKEN", remoteRef = { key = "tripit", property = "SLACK_BOT_TOKEN" } },
        { secretKey = "DAWARICH_API_KEY", remoteRef = { key = "tripit", property = "DAWARICH_API_KEY" } },
        # Linked-email verification submits SMTP as spam@; reuse its existing
        # password (no new secret) as SMTP_PASSWORD.
        { secretKey = "SMTP_PASSWORD", remoteRef = { key = "tripit", property = "PLANS_IMAP_PASSWORD" } },
        # Live flight status — AeroDataBox key (RapidAPI free BASIC plan, 600
        # units/month). Seed secret/tripit AERODATABOX_API_KEY before applying.
        { secretKey = "AERODATABOX_API_KEY", remoteRef = { key = "tripit", property = "AERODATABOX_API_KEY" } },
        # UK rail status — Realtime Trains (data.rtt.io) long-life refresh token.
        { secretKey = "RTT_API_TOKEN", remoteRef = { key = "tripit", property = "RTT_API_TOKEN" } },
        # Planner subsystem (merged trip-planner): Slack v0-signature secret + TREK
        # creds + claude-agent token. SLACK_BOT_TOKEN above is reused (nudges + planner).
        { secretKey = "SLACK_SIGNING_SECRET", remoteRef = { key = "tripit", property = "SLACK_SIGNING_SECRET" } },
        { secretKey = "TREK_USER", remoteRef = { key = "tripit", property = "TREK_USER" } },
        { secretKey = "TREK_PASSWORD", remoteRef = { key = "tripit", property = "TREK_PASSWORD" } },
        { secretKey = "CLAUDE_AGENT_TOKEN", remoteRef = { key = "tripit", property = "CLAUDE_AGENT_TOKEN" } },
        # tripit's Spotify app for Local sound (ADR-0074), registered 2026-11-03.
        { secretKey = "SPOTIFY_CLIENT_ID", remoteRef = { key = "tripit", property = "SPOTIFY_CLIENT_ID" } },
        { secretKey = "SPOTIFY_CLIENT_SECRET", remoteRef = { key = "tripit", property = "SPOTIFY_CLIENT_SECRET" } },
        # Read-only Nextcloud app-password for the calendar-conflict column
        # (tripit issue #19) — CalDAV PROPFIND/REPORT only. Single-account: this
        # is the owner's (admin's) calendar, so every tripit user's conflict
        # check reflects viktor's availability (v1 caveat, documented in-app).
        { secretKey = "NEXTCLOUD_CALDAV_APP_PASSWORD", remoteRef = { key = "tripit", property = "NEXTCLOUD_CALDAV_APP_PASSWORD" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.tripit]
}

# DB credentials from Vault database engine (7-day rotation).
# Builds the asyncpg DSN consumed by the FastAPI app as DB_CONNECTION_STRING.
# Pre-req in dbaas: CNPG cluster has DB `tripit`, role `tripit`, and Vault
# role `static-creds/pg-tripit`.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tripit-db-creds"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tripit-db-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DB_CONNECTION_STRING = "postgresql+asyncpg://tripit:{{ .password }}@${var.postgresql_host}:5432/tripit"
            DB_PASSWORD          = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-tripit"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.tripit]
}

# RWX NFS PVC for the documents vault. Mounted at /data/documents on the
# Deployment app container and on every worker CronJob (they all share the
# same document store, hence RWX). Lives under /srv/nfs on the Proxmox host,
# so the daily-backup pipeline auto-discovers and versions it.
module "documents_nfs" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "tripit-documents-host"
  namespace          = kubernetes_namespace.tripit.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/tripit-documents"
  storage            = "5Gi"
  access_modes       = ["ReadWriteMany"]
  storage_class_name = "nfs-pve"
}

# RWO encrypted PVC for the PERSONAL document vault (passports, IDs). Separate
# from the RWX NFS trip-doc store: owner-private identity docs get LUKS2 at-rest
# (proxmox-lvm-encrypted) UNDER the app-layer AES-256-GCM ciphertext (defense in
# depth). RWO is safe because the Deployment is replicas=1 + Recreate (single
# writer); only the app container mounts it, not the worker CronJobs.
resource "kubernetes_persistent_volume_claim" "personal_documents" {
  wait_until_bound = false
  metadata {
    name      = "tripit-personal-documents"
    namespace = kubernetes_namespace.tripit.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "2Gi"
      }
    }
  }
  lifecycle {
    # Autoresizer grows requests.storage up to storage_limit; PVCs can't shrink.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

locals {
  mail_listener_labels = {
    app       = "tripit-mail-listener"
    component = "mail-listener"
  }

  # Shared verbatim by the realtime listener and the 15-minute repair CronJob
  # so their extraction/routing behavior cannot drift.
  mail_ingest_env = {
    # claude-agent-service only (tripit ADR-0067), same as app_env.
    LLM_MODE            = "claude_agent"
    MAIL_INGEST_ENABLED = "true"
    # Forwarded Reels require POI-level Nominatim, isolated from the global
    # city-level OpenMeteo geocoder used by weather/tours (ADR-0031).
    REEL_GEOCODER_PROVIDER = "nominatim"
    IMAP_HOST              = "mailserver.mailserver.svc.cluster.local"
    IMAP_PORT              = "993"
    IMAP_USER              = "spam@viktorbarzin.me"
    IMAP_FOLDER            = "INBOX"
    IMAP_USE_SSL           = "true"
    # OR the two headers: IMAP's TO matches the To header ONLY, so a forward
    # that Cc'd plans@ was never fetched and left no inbound_emails row at all
    # (a Wizz return, 2026-09-12). Reply-all with plans@ in Cc is a shape Viktor
    # actually uses, so the filter has to see it.
    IMAP_SEARCH = "OR TO \"plans@viktorbarzin.me\" CC \"plans@viktorbarzin.me\""
  }
}

resource "kubernetes_deployment" "tripit" {
  metadata {
    name      = "tripit"
    namespace = kubernetes_namespace.tripit.metadata[0].name
    labels = merge(local.labels, {
      tier = local.tiers.aux
    })
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }

  spec {
    # Single leader: APScheduler-style reminders + the RWX document store want
    # one writer. Recreate avoids two pods racing the same NFS volume.
    replicas = 1
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
      }

      spec {
        image_pull_secrets {
          name = "registry-credentials"
        }
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        init_container {
          name    = "alembic-migrate"
          image   = local.image
          command = ["alembic", "upgrade", "head"]

          env_from {
            secret_ref { name = "tripit-secrets" }
          }
          env_from {
            secret_ref { name = "tripit-db-creds" }
          }

          resources {
            requests = { cpu = "50m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        # The proxmox-lvm-encrypted block PVC mounts root-owned; the app runs as
        # uid 10001. chown it so the non-root app can write. Scoped to THIS block
        # volume only (a pod-level fsGroup would also recursively chown the NFS
        # doc vault, whose CSI fsGroupPolicy=File — risky on a root-squashed
        # export). The NFS vault handles its own perms and is left untouched.
        init_container {
          name    = "chown-personal-documents"
          image   = "busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
          command = ["sh", "-c", "chown -R 10001:999 /data/personal-documents"]
          security_context {
            run_as_user = 0
          }
          volume_mount {
            name       = "personal-documents"
            mount_path = "/data/personal-documents"
          }
          resources {
            requests = { cpu = "10m", memory = "16Mi" }
            limits   = { memory = "32Mi" }
          }
        }

        container {
          name  = "tripit"
          image = local.image

          port {
            container_port = 8080
          }

          env_from {
            secret_ref { name = "tripit-secrets" }
          }
          env_from {
            secret_ref { name = "tripit-db-creds" }
          }
          # TELEMETRY_WRITE_KEY, SENTRY_DSN and SENTRY_BROWSER_DSN (telemetry.tf).
          env_from {
            secret_ref {
              name     = local.telemetry_secret
              optional = true
            }
          }

          dynamic "env" {
            for_each = local.app_env
            content {
              name  = env.key
              value = env.value
            }
          }

          volume_mount {
            name       = "documents"
            mount_path = "/data/documents"
          }

          volume_mount {
            name       = "personal-documents"
            mount_path = "/data/personal-documents"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 30
            period_seconds        = 30
          }

          resources {
            requests = { cpu = "100m", memory = "384Mi" }
            limits   = { memory = "768Mi" }
          }
        }

        volume {
          name = "documents"
          persistent_volume_claim {
            claim_name = module.documents_nfs.claim_name
          }
        }

        volume {
          name = "personal-documents"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.personal_documents.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].spec[0].init_container[0].image,                              # CI_SETS_IMAGE: alembic-migrate, set with the app image
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }

  depends_on = [
    kubernetes_manifest.external_secret,
    kubernetes_manifest.db_external_secret,
  ]
}

# Realtime email trigger (#134): Dovecot IMAP IDLE wakes this dedicated worker,
# which runs the SAME reconciliation as ingest-plans. Distinct labels are
# load-bearing: service/tripit selects app=tripit and must never route HTTP to
# this non-HTTP pod. Recreate keeps one listener; the PostgreSQL advisory lease
# still serializes it against the repair CronJob.
resource "kubernetes_deployment" "mail_listener" {
  metadata {
    name      = "tripit-mail-listener"
    namespace = kubernetes_namespace.tripit.metadata[0].name
    labels = merge(local.mail_listener_labels, {
      tier = local.tiers.aux
    })
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }

  spec {
    replicas                  = 1
    progress_deadline_seconds = 900
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.mail_listener_labels
    }

    template {
      metadata {
        labels = local.mail_listener_labels
      }

      spec {
        termination_grace_period_seconds = 600

        image_pull_secrets {
          name = "registry-credentials"
        }
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        container {
          name    = "listener"
          image   = local.image
          command = ["python", "-m", "tripit_api", "listen-mail"]

          env_from {
            secret_ref { name = "tripit-secrets" }
          }
          env_from {
            secret_ref { name = "tripit-db-creds" }
          }
          # TELEMETRY_WRITE_KEY, SENTRY_DSN and SENTRY_BROWSER_DSN (telemetry.tf).
          env_from {
            secret_ref {
              name     = local.telemetry_secret
              optional = true
            }
          }

          dynamic "env" {
            for_each = merge(local.app_env, local.mail_ingest_env)
            content {
              name  = env.key
              value = env.value
            }
          }

          # spam@ mailbox password; explicit env overrides the unrelated Gmail
          # IMAP_PASSWORD that arrives through tripit-secrets env_from.
          env {
            name = "IMAP_PASSWORD"
            value_from {
              secret_key_ref {
                name = "tripit-secrets"
                key  = "PLANS_IMAP_PASSWORD"
              }
            }
          }

          volume_mount {
            name       = "documents"
            mount_path = "/data/documents"
          }

          readiness_probe {
            exec {
              command = ["sh", "-c", "test -f /tmp/tripit-mail-listener-ready"]
            }
            initial_delay_seconds = 5
            period_seconds        = 5
            failure_threshold     = 3
          }

          resources {
            requests = { cpu = "50m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        volume {
          name = "documents"
          persistent_volume_claim {
            claim_name = module.documents_nfs.claim_name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }

  depends_on = [
    kubernetes_manifest.external_secret,
    kubernetes_manifest.db_external_secret,
  ]
}

# Worker CronJobs share the app image + secret/env wiring. Defined via a map so
# the jobs stay identical except for schedule, subcommand, and the suspend flag.
locals {
  cronjobs = {
    # Hourly, which is the fastest tier flight_poller.py will actually spend a
    # call on. The sweep decides per flight: hourly inside 24h of departure,
    # two-hourly out to the 48h POLL_HORIZON, nothing beyond it. So the schedule
    # is the carrier and the pacing in the code is the bill.
    #
    # An AeroDataBox call costs 2 units, not 1 — the adapter asks for
    # withLocation and the position data is billed on top. Measured on the live
    # plan counter 2026-09-04: 300 requests had spent all 600 units. A flight
    # therefore costs 36 calls = 72 units end to end, so Viktor's measured rate
    # (26 flights over the 12 months to 2026-09, peak 5 in a month) spends 360
    # units in a peak month, 60% of the 600-unit BASIC plan, and only breaks past
    # ~8 flights in one month. Sweeps with nothing due make no call at all, so
    # idle weeks cost nothing. Polling every in-window flight on every run, which
    # is what ran before, cost ~720 units for a single flight and hit 100% of the
    # quota on 2026-09-04.
    poll-flights = {
      schedule  = "0 * * * *"
      command   = ["python", "-m", "tripit_api", "poll-flights"]
      suspend   = false
      extra_env = {}
    }
    run-reminders = {
      schedule  = "*/30 * * * *"
      command   = ["python", "-m", "tripit_api", "run-reminders"]
      suspend   = false
      extra_env = {}
    }
    # Segment Watchers (tripit ADR-0059): re-send the iTIP invitation for every
    # Watcher whose Segment moved or whose flight was delayed, and cancel the
    # ones that are gone. Without this the feature only ever sends the FIRST
    # invitation, and the promise in that mail ("if the flight changes, you will
    # get an updated copy") is not kept.
    #
    # Every 15 minutes, matching run-reminders: a Watcher is typically someone
    # collecting the traveller, so a delay reaches them in the same quarter-hour
    # the poller sees it. Cost is bounded by the standing Watcher population
    # rather than by traffic, and a sweep with nothing to say sends nothing --
    # the worker compares a fingerprint of the rendered event, so an edit to a
    # field the event does not carry is silent.
    #
    # SMTP_* and EMAIL_PROVIDER come from app_env, SMTP_PASSWORD from the
    # tripit-secrets ES, exactly as the API's own send path uses them, so a
    # correction leaves by the route the first invitation did.
    watcher-sync = {
      schedule  = "5 * * * *"
      command   = ["python", "-m", "tripit_api", "watcher-sync"]
      suspend   = false
      extra_env = {}
      # A sweep is seconds; bound it so a hung run cannot block later ones
      # under concurrency_policy=Forbid (same reasoning as ingest-plans).
      active_deadline_seconds = 600
    }
    # Forward-to-parse — the SOLE ingest channel: forward any booking
    # confirmation to plans@viktorbarzin.me (which the @viktorbarzin.me catch-all
    # delivers into the spam@ mailbox). The realtime listener is the normal
    # trigger; this remains the independent 15-minute repair path. Both poll
    # spam@ read-only, filtered by IMAP SEARCH to mail addressed To plans@, so only
    # deliberate forwards are processed, not the rest of the catch-all junk. The
    # sender is routed to a registered user (primary email or a verified linked
    # address); mail from anyone else is ignored — there is no default-owner
    # fallback. On a parsed/failed outcome the sender is emailed an "Added to
    # trip" / "Couldn't import" notice (EMAIL_PROVIDER/SMTP_* from app_env;
    # SMTP_PASSWORD via the tripit-secrets ES). IMAP_PASSWORD is overridden to
    # spam@'s password via imap_pw_secret_key (secret/tripit PLANS_IMAP_PASSWORD),
    # because env_from otherwise injects the Gmail app-password. (The old
    # Gmail-scrape ingest-mail CronJob was removed 2026-06-05.) Since tripit
    # ADR-0069 the same pass also scans each user's Mailbox links: IMAP accounts
    # users connect in Settings, with their app passwords sealed in the
    # mailbox_links table (decrypted with DOCUMENT_ENCRYPTION_KEY from
    # tripit-secrets). That scan has a 300 s budget inside the 600 s deadline.
    ingest-plans = {
      schedule           = "20 * * * *"
      command            = ["python", "-m", "tripit_api", "ingest-mail"]
      suspend            = false
      imap_pw_secret_key = "PLANS_IMAP_PASSWORD"
      # A sweep is normally <90s; with concurrency_policy=Forbid a hung run would
      # block every future sweep, so bound it (2026-07-15 ingest resilience).
      active_deadline_seconds = 600
      extra_env               = local.mail_ingest_env
    }
    # Proactive nudges (travel-agent merged into tripit, beads code-muqi).
    # London-local schedules (timeZone honoured by K8s 1.27+). NUDGES_ENABLED
    # gates the workers. Delivery is PWA web-push ONLY — Slack nudge fan-out was
    # retired once PWA notifications covered the same ground, so SLACK_PROVIDER is
    # left at its `fake` default here (the SLACK_BOT_TOKEN in tripit-secrets still
    # backs the inbound planner Slack webhook, not nudges). The app_env base
    # already sets WEATHER_PROVIDER=openmeteo + PUSH_PROVIDER=webpush, and the
    # current-location lookup reads the same DAWARICH_URL as the Travel year
    # (see app_env), reaching it in-cluster through DAWARICH_INTERNAL_URL.
    # LOCATION_PROVIDER=dawarich switches that lookup on; its own instance-wide
    # DAWARICH_API_KEY arrives via env_from tripit-secrets.
    transport-nudge = {
      schedule = "0 8 * * *"
      timezone = "Europe/London"
      command  = ["python", "-m", "tripit_api", "run-transport-nudge"]
      suspend  = false
      extra_env = {
        NUDGES_ENABLED    = "true"
        LOCATION_PROVIDER = "dawarich"
      }
    }
    weather-brief = {
      schedule = "0 21 * * *"
      timezone = "Europe/London"
      command  = ["python", "-m", "tripit_api", "run-weather-brief"]
      suspend  = false
      extra_env = {
        NUDGES_ENABLED    = "true"
        LOCATION_PROVIDER = "dawarich"
      }
    }
    # Travel year Country days (tripit ADR-0060): copy each user's own Location
    # history into country_days, which the Travel year page reads (it never calls
    # Dawarich on page load). Nightly this re-syncs the current year, plus the
    # previous one within 90 days of 1 January; a link whose backfill never
    # completed gets every year from 2022. Saving a link also starts a backfill
    # in the API pod, which is why the Deployment carries the same env.
    #
    # Per-user links, not the global DAWARICH_API_KEY the nudges above use: that
    # key covers the whole Dawarich instance, and reading country days through it
    # would show every TripIt user Viktor's movements. Each LocationLink row holds
    # the user's own key sealed with DOCUMENT_ENCRYPTION_KEY, which reaches this
    # job through env_from tripit-secrets, and a base_url only when the user
    # linked a Dawarich other than DAWARICH_URL (see app_env).
    #
    # In-cluster with a Host header: one year of /api/v1/residency took 19-39s
    # (measured 2026-09-21), and the public host 504s at Traefik's 30s
    # responseHeaderTimeout. The bare svc URL is refused 403 by Rails host
    # authorization (APPLICATION_HOSTS=dawarich.viktorbarzin.me); the same
    # request with Host: dawarich.viktorbarzin.me passes. The app does this for
    # DAWARICH_URL's origin only, through DAWARICH_INTERNAL_URL (both in app_env).
    #
    # A backfill is one residency call per year since 2022, up to ~40s each, so
    # 30 minutes leaves room for every linked user while still bounding a hung
    # run under concurrency_policy=Forbid.
    sync-country-days = {
      schedule                = "40 3 * * *"
      timezone                = "Europe/London"
      command                 = ["python", "-m", "tripit_api", "sync-country-days"]
      suspend                 = false
      active_deadline_seconds = 1800
      extra_env               = {}
    }
    # Tour-guide overnight audio fill (tripit#30, ADR-0011): synthesizes the
    # narration audio queue against Chatterbox, which the tts stack scales up
    # 02:00–06:00 Europe/London behind a free-VRAM preflight. 02:20 gives the
    # scale-up + first model load headroom; the 04:30 pass re-runs the same
    # idempotent worker as insurance (skipped window / mid-window guard yield /
    # slow FP16 synthesis). Outside the window the worker records a
    # `tts_unreachable` run and exits quietly — that is the normal daytime state.
    fill-tour-audio = {
      schedule  = "20 2 * * *"
      timezone  = "Europe/London"
      command   = ["python", "-m", "tripit_api", "fill-tour-audio"]
      suspend   = false
      extra_env = {}
    }
    fill-tour-audio-retry = {
      schedule  = "30 4 * * *"
      timezone  = "Europe/London"
      command   = ["python", "-m", "tripit_api", "fill-tour-audio"]
      suspend   = false
      extra_env = {}
    }
    # Local sound auto-fill (tripit ADR-0075). Hourly: for each user's Auto-fill
    # playlist, add songs when they are on a trip, 50 km or more from home, and
    # have reached a place 25 km from the trip's earlier picks. Most runs read one
    # Dawarich point and stop. A pick that runs is one Claude curation through
    # claude-agent-service (about a minute) plus Spotify search, so the deadline
    # leaves room for a slow curation (the curator's own timeout is 14 minutes).
    sound-autofill = {
      schedule                = "7 * * * *"
      command                 = ["python", "-m", "tripit_api", "sound-autofill"]
      suspend                 = false
      active_deadline_seconds = 1800
      extra_env               = {}
    }
  }
}

# Worker pods carry their own app label, never local.labels: service/tripit
# selects app=tripit, and a running worker pod is a ready endpoint with nothing
# on :8080, so a request routed to it is refused. Until 2026-12-13 they shared
# app=tripit and every hourly run (watcher-sync at :05, sound-autofill at :07,
# ingest-plans at :20, ...) took a share of tripit's HTTP traffic: datenight's
# Sunday history refresh read the in-cluster .ics feed at 19:05, got
# ECONNREFUSED from the watcher-sync pod and fired DateNightJobFailed.
locals {
  worker_labels = {
    app       = "tripit-worker"
    component = "worker"
  }
}

resource "kubernetes_cron_job_v1" "tripit_worker" {
  for_each = local.cronjobs

  metadata {
    name      = "tripit-${each.key}"
    namespace = kubernetes_namespace.tripit.metadata[0].name
    labels    = local.labels
  }
  spec {
    schedule                      = each.value.schedule
    timezone                      = lookup(each.value, "timezone", null)
    suspend                       = each.value.suspend
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    starting_deadline_seconds     = 300

    job_template {
      metadata {
        labels = local.worker_labels
      }
      spec {
        # 1 gave only 2 pod attempts ~10s apart, so a sub-minute cluster-DNS /
        # IMAP blip failed the whole job (the 2026-07-15 ingest failures). 3
        # attempts span the K8s backoff window past a typical blip.
        backoff_limit              = 3
        active_deadline_seconds    = lookup(each.value, "active_deadline_seconds", null)
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = local.worker_labels
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "registry-credentials"
            }
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            container {
              name    = "worker"
              image   = local.image
              command = each.value.command

              env_from {
                secret_ref { name = "tripit-secrets" }
              }
              env_from {
                secret_ref { name = "tripit-db-creds" }
              }
              # TELEMETRY_WRITE_KEY, SENTRY_DSN and SENTRY_BROWSER_DSN (telemetry.tf).
              env_from {
                secret_ref {
                  name     = local.telemetry_secret
                  optional = true
                }
              }

              dynamic "env" {
                for_each = merge(local.app_env, each.value.extra_env)
                content {
                  name  = env.key
                  value = env.value
                }
              }

              # Per-job IMAP_PASSWORD override from a secret key. An explicit env
              # takes precedence over env_from, so a job that polls a different
              # mailbox (ingest-plans -> spam@) gets its own password instead of
              # the default IMAP_PASSWORD (vbarzin@gmail.com) from tripit-secrets.
              dynamic "env" {
                for_each = lookup(each.value, "imap_pw_secret_key", null) != null ? [1] : []
                content {
                  name = "IMAP_PASSWORD"
                  value_from {
                    secret_key_ref {
                      name = "tripit-secrets"
                      key  = each.value.imap_pw_secret_key
                    }
                  }
                }
              }

              volume_mount {
                name       = "documents"
                mount_path = "/data/documents"
              }

              resources {
                requests = { cpu = "50m", memory = "256Mi" }
                limits   = { memory = "512Mi" }
              }
            }
            volume {
              name = "documents"
              persistent_volume_claim {
                claim_name = module.documents_nfs.claim_name
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }

  depends_on = [
    kubernetes_manifest.external_secret,
    kubernetes_manifest.db_external_secret,
  ]
}

resource "kubernetes_service" "tripit" {
  metadata {
    name      = "tripit"
    namespace = kubernetes_namespace.tripit.metadata[0].name
    labels    = local.labels
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "8080"
    }
  }

  spec {
    type     = "ClusterIP"
    selector = local.labels

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

# Kyverno ClusterPolicy `sync-tls-secret` auto-clones the wildcard TLS
# secret into every namespace, so we don't need a setup_tls_secret module.

# Main host — the SPA shell is served PUBLICLY so an unauthenticated visitor
# gets the app's own landing page (Log in / Sign up) instead of a forced
# Authentik 302. The app gates itself (it probes /api/me); all data + the
# authenticated surface live under /api, which module.ingress_app_api below
# serves under TripIt's OWN session auth (tripit ADR-0028 #96 — Authentik
# forward-auth was removed). The static SPA assets carry no secrets and no
# auth-trusting code, and strip-auth-headers ensures a spoofed X-authentik-* can
# never reach the backend through this public path.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": serves the public SPA shell + landing page; the app gates
  # itself and every data route lives behind /api (self-authenticated by
  # module.ingress_app_api, tripit ADR-0028). Static assets are non-sensitive.
  auth             = "none"
  anti_ai_scraping = false # installable PWA, not scrapable content — Anubis PoW would break it
  dns_type         = "proxied"
  namespace        = kubernetes_namespace.tripit.metadata[0].name
  name             = "tripit"
  homepage_group   = "Productivity"
  port             = 8080
  tls_secret_name  = var.tls_secret_name
  # Photos tab bursts hundreds of thumbnail GETs (now via the gated /api host);
  # keep the dedicated 100/1000 limiter here too for the SPA's own asset bursts.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-strip-auth-headers@kubernetescrd",
    "traefik-tripit-rate-limit@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/description" = "Self-hosted travel itinerary planner"
    "gethomepage.dev/icon"        = "mdi-airplane-takeoff"
    "gethomepage.dev/name"        = "TripIt"
  }
}

# /api is served by TripIt's OWN authentication now (ADR-0028 #96 cutover):
# Authentik forward-auth is REMOVED so the website can carry a TripIt session
# cookie (the outpost would 302 a cookie-only request away). The app
# self-authenticates — get_current_user accepts a TripIt session FIRST; a request
# with no session 401s and the SPA shows the landing page. strip-auth-headers is
# REQUIRED here: with forward-auth gone, AUTH_MODE=hybrid's forward-auth arm would
# otherwise trust a client-injected X-authentik-email — stripping inbound
# X-authentik-* closes that header-injection bypass. (The Shell keeps using
# Authentik bearers on the separate tripit-api.* host until #94; the full
# AUTH_MODE collapse to TripIt-session-only follows then.) anti_ai_scraping=false
# so Anubis PoW doesn't break programmatic API calls. The auth=none carve-outs
# below (calendar, emails/confirm, planner/slack) are longer prefixes and keep
# winning for their own sub-paths.
module "ingress_app_api" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": /api self-authenticates via TripIt's own session (ADR-0028 #96);
  # strip-auth-headers (below) blocks any client-injected X-authentik-* so the
  # hybrid forward-auth arm cannot be tricked. No session => 401 => SPA landing.
  auth             = "none"
  anti_ai_scraping = false
  dns_type         = "none" # main module.ingress owns the DNS record for this host
  namespace        = kubernetes_namespace.tripit.metadata[0].name
  name             = "tripit-app-api"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "tripit"
  full_host        = "tripit.viktorbarzin.me"
  ingress_path     = ["/api"]
  port             = 8080
  tls_secret_name  = var.tls_secret_name
  # Same photo-thumbnail burst profile as before — keep the dedicated limiter.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-strip-auth-headers@kubernetescrd",
    "traefik-tripit-rate-limit@kubernetescrd",
  ]
}

# /metrics stays gated behind forward-auth (it is scraped in-cluster via the
# Service and never needs to be public); split out of the /api ingress by the
# #96 cutover, which made /api self-authenticated.
module "ingress_metrics" {
  source    = "../../modules/kubernetes/ingress_factory"
  auth      = "required"
  dns_type  = "none"
  namespace = kubernetes_namespace.tripit.metadata[0].name
  name      = "tripit-metrics"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "tripit"
  full_host        = "tripit.viktorbarzin.me"
  ingress_path     = ["/metrics"]
  port             = 8080
  tls_secret_name  = var.tls_secret_name
}

# Calendar feed carve-out for the same host: path /api/calendar served by the
# bare tripit service, bypassing Authentik.
module "ingress_calendar" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": GET /api/calendar/{token}.ics is token-gated by an HMAC
  # secret (CALENDAR_TOKEN_SECRET), not Authentik — external calendar clients
  # (Apple Calendar, Google, Thunderbird) can't complete the Authentik login
  # dance, so forward-auth would break ICS subscriptions. The token is the gate.
  auth             = "none"
  anti_ai_scraping = false
  dns_type         = "none" # main `module.ingress` owns the DNS record for this host
  namespace        = kubernetes_namespace.tripit.metadata[0].name
  name             = "tripit-calendar"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "tripit"
  full_host        = "tripit.viktorbarzin.me"
  ingress_path     = ["/api/calendar"]
  port             = 8080
  tls_secret_name  = var.tls_secret_name
}

# Linked-email confirm carve-out: GET /api/emails/confirm?token=… is gated by the
# verification token mailed to the address (not Authentik), so the emailed link
# works without a session — same shape as the calendar feed carve-out.
module "ingress_emails_confirm" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": GET /api/emails/confirm?token=… is gated by the verification
  # token mailed to the address (not Authentik), so the emailed link works
  # without a session — same rationale as the calendar feed carve-out.
  auth             = "none"
  anti_ai_scraping = false
  dns_type         = "none" # main `module.ingress` owns the DNS record for this host
  namespace        = kubernetes_namespace.tripit.metadata[0].name
  name             = "tripit-emails-confirm"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "tripit"
  full_host        = "tripit.viktorbarzin.me"
  ingress_path     = ["/api/emails/confirm"]
  port             = 8080
  tls_secret_name  = var.tls_secret_name
}

# Planner Slack webhook carve-out: POST /api/planner/slack/{events,interactions,commands}
# is gated by Slack v0 HMAC signature verification (SLACK_SIGNING_SECRET) in-app, not
# Authentik — Slack posts events server-to-server and can't do the forward-auth dance.
module "ingress_planner_slack" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": Slack Events/Interactivity webhooks are gated by Slack v0
  # signature verification in-app (SLACK_SIGNING_SECRET), not Authentik.
  auth             = "none"
  anti_ai_scraping = false
  dns_type         = "none" # main `module.ingress` owns the DNS record for this host
  namespace        = kubernetes_namespace.tripit.metadata[0].name
  name             = "tripit-planner-slack"
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "tripit"
  full_host        = "tripit.viktorbarzin.me"
  ingress_path     = ["/api/planner/slack"]
  port             = 8080
  tls_secret_name  = var.tls_secret_name
}

# Bearer-only API host for the native Shell (tripit ADR-0017, viktor/tripit#49):
# the Shell's WebView can't do the forward-auth cookie dance, and CORS
# preflights would die at the outpost, so this host carries no Authentik
# middleware at all.
module "ingress_api" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": requests are gated by the backend itself — it validates
  # OIDC bearer JWTs from the tripit-app Authentik provider (AUTH_MODE=hybrid,
  # tripit slice 2; 401 for everything else). strip-auth-headers deletes
  # inbound X-authentik-* so the hybrid fallback header can never be spoofed
  # through this host.
  auth             = "none"
  anti_ai_scraping = false
  dns_type         = "proxied"
  namespace        = kubernetes_namespace.tripit.metadata[0].name
  name             = "tripit-api"
  # No Turnstile gate: machine-only API (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile = false
  # secondary/non-UI ingress: no homepage tile (dedupe sweep 2026-07-14)
  homepage_enabled = false
  service_name     = "tripit"
  port             = 8080
  tls_secret_name  = var.tls_secret_name
  # Same photo-grid burst profile as the main tripit host (the Android Shell's
  # gallery fetches thumbnails through this host) — share the dedicated
  # 100/1000 tripit-rate-limit instead of the default 10/50.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-strip-auth-headers@kubernetescrd",
    "traefik-tripit-rate-limit@kubernetescrd",
  ]
}
