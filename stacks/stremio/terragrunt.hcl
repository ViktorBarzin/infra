include "root" {
  path = find_in_parent_folders()
}

dependency "platform" {
  config_path  = "../platform"
  skip_outputs = true
}

# stremio — self-hosted Stremio streaming server with NVENC transcoding (infra#80).
# Custom image (ghcr.io/viktorbarzin/stremio-nvenc): tsaridas layout re-based to
# glibc + jellyfin-ffmpeg 4.4.1-4 NVENC, bundled web client. Public,
# NON-PROXIED (bypasses Cloudflare's CDN-video ToS); Authentik forward-auth gates
# every path incl. the /{infohash} torrent path, and a NetworkPolicy limits
# in-cluster callers to Traefik and the aiostreams P2P relay. One time-slice of the shared T4 + a reserved 1500 MiB gpumem seat that
# fits under the 14000 advertised budget once portal-stt is decommissioned.
# Torrenting kept enabled as a backup (Sofia egress). HITL: agent drafts;
# operator presence-claims the T4 + applies from the MAIN checkout (git-crypt).
