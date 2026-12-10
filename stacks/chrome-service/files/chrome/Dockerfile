# chrome-service browser image (ADR-0002, infra-owned, built off-infra on GHA).
#
# The Playwright base provides Xvfb + every browser runtime dep + fonts. On top
# we install REAL Google Chrome for its licensed proprietary codecs (H.264/AAC):
# the bundled open-source Chromium ships with those codecs COMPILED OUT, so
# H.264/AAC video (Instagram Reels, X, most .mp4) fails in the noVNC view with
# MEDIA_ERR_SRC_NOT_SUPPORTED. Swapping libffmpeg.so does NOT help (Playwright's
# Chromium has the codecs compiled out, not just the lib stripped), and Chrome
# for Testing is also codec-less — only google-chrome-stable carries them.
#
# main.tf launches /opt/google/chrome/chrome instead of the bundled
# /ms-playwright/chromium-*/chrome. connect_over_cdp callers (tripit fare scrape,
# homelab browser, snapshot-harvester) attach to whatever Chrome runs here.
#
# The base tag does not have to match callers' `playwright==X.Y.Z`: workers run
# google-chrome-stable (latest at build time), never the bundled Chromium, so the
# base only supplies Xvfb, python3, system libs and fonts. Keep it on the newest
# tag so its Ubuntu packages stay patched (Trivy CVEs). The base is rebuilt
# only when Playwright releases, so the build also runs `apt-get upgrade`:
# Ubuntu security fixes that land between Playwright releases (libbrotli1 for
# CVE-2026-111497, a CISA known-exploited CVE, in 2026-12) reach the image on
# the next rebuild instead of waiting for a new base tag.
#
# npm is removed: nothing in the worker runs it (worker_entrypoint.sh starts
# Chrome and the python CDP bridge), and the npm the base bundles carries tar,
# undici, ip-address and brace-expansion copies with HIGH CVEs. /root/.npm goes
# with it; the base leaves an npm cache and debug log there that hold an
# expired Azure SAS URL, which Trivy reports as an exposed secret.
FROM mcr.microsoft.com/playwright:v1.64.0-noble@sha256:06a9939e57531807f8d5fd76ce44b53165ffb7d7501d87ab10e285c20b1e971f

RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends wget gnupg ca-certificates \
 && wget -qO- https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg \
 && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends google-chrome-stable \
 && rm -rf /var/lib/apt/lists/* \
 && rm -rf /usr/lib/node_modules/npm /usr/bin/npm /usr/bin/npx /root/.npm

# Fail the build if Chrome isn't runnable / the path moved.
RUN /opt/google/chrome/chrome --version
