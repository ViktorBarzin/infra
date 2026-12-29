# The eurooffice Nextcloud app (Euro-Office/eurooffice-nextcloud) at a release
# tag with our patches/*.patch on top, until upstream ships them.
#
# The image holds only the app tree, the same files as the release tarball
# Euro-Office publishes to the app store, minus appinfo/signature.json.
# stacks/nextcloud mounts it read-only at custom_apps/eurooffice as an image
# volume. Nextcloud verifies a non-shipped app only when signature.json
# exists, so the unsigned tree passes the integrity check; never build from
# the signed app-store tarball.
#
# Patches (git format-patch, one file per commit; remove a patch once
# upstream ships it):
#   none yet
# With no patches left, drop the image volume in stacks/nextcloud so the
# app-store copy on the PVC (custom_apps/eurooffice) returns, and delete this
# directory and .github/workflows/build-eurooffice-nextcloud.yml.
#
# A release bump only moves CONNECTOR_VERSION; Renovate does it (the
# customManagers:dockerfileVersions preset reads the comment above it). If a
# patch no longer applies, the build fails and the running image stays; check
# whether upstream merged it. The app's version stays upstream's, so only a
# CONNECTOR_VERSION bump makes Nextcloud run an app upgrade on the next start
# (stacks/nextcloud/files/upgrade-hook.sh).

# renovate: datasource=github-tags depName=Euro-Office/eurooffice-nextcloud
ARG CONNECTOR_VERSION=v11.0.7

# The release build uses node from package.json engines, falling back to 24
# (nextcloud-releases appstore-build-publish.yml).
FROM node:24-bookworm AS js
ARG CONNECTOR_VERSION
RUN git clone -q --depth 1 --branch "$CONNECTOR_VERSION" --recurse-submodules --shallow-submodules \
      https://github.com/Euro-Office/eurooffice-nextcloud.git /build
WORKDIR /build
COPY patches/ /patches/
RUN for p in /patches/*.patch; do [ -e "$p" ] || continue; echo "apply $p"; git apply "$p" || exit 1; done
RUN npm ci --no-audit --no-fund && npm run build
# node_modules is not shipped; dropping it keeps the copy below small.
RUN rm -rf node_modules

# composer's post-install-cmd runs mozart, which writes firebase/php-jwt into
# lib/Vendor as OCA\Eurooffice\Vendor; vendor/ itself is not shipped.
# The tree must not sit under a path containing "src": mozart 0.7.1 strips
# the package's autoload dir ("src") from every path it reads, so in /src
# it looks for vendor/firebase/php-jwt/Key.php and fails.
FROM composer:2 AS app
COPY --from=js /build /build
WORKDIR /build
RUN composer install --no-dev --optimize-autoloader --no-interaction --no-progress
# Prune what the release prunes: krankerl removes every .nextcloudignore entry
# (all anchored paths). The submodules' .git files point at nothing outside a
# clone, so they go too.
RUN set -eu; \
    while read -r p; do \
      case $p in ''|'#'*) continue ;; esac; \
      p=${p#/}; p=${p%/}; \
      rm -rf "./$p"; \
    done < .nextcloudignore; \
    rm -f assets/document-templates/.git assets/document-formats/.git; \
    if [ -e appinfo/signature.json ]; then echo "appinfo/signature.json must not ship" >&2; exit 1; fi; \
    if [ -e tests ] || [ -e phpunit.xml ] || [ -e assets/document-templates/sample ]; then \
      echo "dev files leaked into the app tree" >&2; exit 1; fi; \
    locales=$(find assets/document-templates/new -path '*/new.docx' | wc -l); \
    echo "bundled locales: $locales"; \
    [ "$locales" -ge 40 ] || { echo "empty-document templates missing ($locales locales)" >&2; exit 1; }; \
    [ -d lib/Vendor/Firebase/JWT ] || { echo "mozart did not write lib/Vendor" >&2; exit 1; }; \
    [ -f js/eurooffice-main.mjs ] || { echo "the JS build is missing" >&2; exit 1; }; \
    chmod -R a+rX,go-w . && \
    mkdir /out && mv /build /out/eurooffice

# The image root is the app tree.
FROM scratch
COPY --from=app /out/eurooffice/ /
