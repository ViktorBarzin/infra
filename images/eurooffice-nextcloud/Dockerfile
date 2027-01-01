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
# upstream ships it; they come from branch perf/open-in-files, made with
# `git format-patch v11.0.7..perf/open-in-files`, minus its vitest commit,
# which only adds a test runner that upstream main already has):
#   0002 refactor(editor): editor.js's body moves into editorCore.js as
#        startEditor(), so the Files page can start the editor without a
#        second page. Needed by 0004; remove with 0004.
#   0003 fix(csp): Files pages allow the Document Server frame and script,
#        the same set as /apps/eurooffice/<id>. Needed by 0004 wherever
#        Nextcloud's own CSP reaches the browser; remove with 0004.
#   0004 perf(files): clicking a document starts the editor in the Files page
#        instead of a frame of /apps/eurooffice/<id>; the config request starts
#        about 95 ms after the click instead of 910 ms, and document-ready
#        comes about 0.25 s sooner locally (more where a Nextcloud page load
#        is slower). Remove once upstream ships the Files-page editor.
#   0005 prepare the desktop editor on configured Files hosts. Requires
#        web-apps/0001 for reuse. An older API still opens normally. Remove
#        both patches when upstream supports preparing the editor.
# With no patches left, drop the image volume and files/connector-sync.sh in
# stacks/nextcloud (the PVC keeps our last build in custom_apps/eurooffice
# until `occ app:update eurooffice` takes the next app-store release), and
# delete this directory and .github/workflows/build-eurooffice-nextcloud.yml.
#
# A release bump only moves CONNECTOR_VERSION; Renovate does it (the
# customManagers:dockerfileVersions preset reads the comment above it). If a
# patch no longer applies, the build fails and the running image stays; check
# whether upstream merged it.
#
# Each patch set gets its own app version, <release>.<n>, where n is the first
# 32 bits of the patches' sha256 in decimal (no patches: the release version).
# Nextcloud's cache key for app JS is md5 of the app version, and .htaccess
# serves those `?v=` files as immutable for 6 months. The entry files keep
# fixed names but import hashed chunks, so a patch change, or a rollback to an
# older digest, under the same version would leave browsers on an entry that
# asks for chunks the image no longer has. A new version also differs from the
# installed one, so every patch-set change, rollbacks included, makes the next
# start run an app-only `occ upgrade` (stacks/nextcloud/files/upgrade-hook.sh);
# Nextcloud upgrades on any version change, downgrades too. A rebuild of the
# same release and patches keeps the version and the digest. The app store
# compares versions, so it offers only a newer release, never the plain one.

# renovate: datasource=github-tags depName=Euro-Office/eurooffice-nextcloud
ARG CONNECTOR_VERSION=v11.0.7

# The release build uses node from package.json engines, falling back to 24
# (nextcloud-releases appstore-build-publish.yml).
FROM node:24-bookworm@sha256:94e2ee3f505eff24c7ce2b866a6df9285f9652c42c9beefd1070ec3effc13e1f AS js
ARG CONNECTOR_VERSION
RUN git clone -q --depth 1 --branch "$CONNECTOR_VERSION" --recurse-submodules --shallow-submodules \
      https://github.com/Euro-Office/eurooffice-nextcloud.git /build
WORKDIR /build
COPY patches/ /patches/
RUN for p in /patches/*.patch; do [ -e "$p" ] || continue; echo "apply $p"; git apply "$p" || exit 1; done
# The patch-set version (header). The glob sorts, so the hash is stable.
RUN set -eu; \
    if ls /patches/*.patch >/dev/null 2>&1; then \
      n=$(printf '%d' "0x$(cat /patches/*.patch | sha256sum | cut -c1-8)"); \
      sed -i "s|<version>\([0-9.]*\)</version>|<version>\1.$n</version>|" appinfo/info.xml; \
    fi; \
    [ "$(grep -c '<version>' appinfo/info.xml)" = 1 ] || { echo "appinfo/info.xml must hold one <version>" >&2; exit 1; }; \
    grep '<version>' appinfo/info.xml
RUN npm ci --no-audit --no-fund && npm run build
# node_modules is not shipped; dropping it keeps the copy below small.
RUN rm -rf node_modules

# composer's post-install-cmd runs mozart, which writes firebase/php-jwt into
# lib/Vendor as OCA\Eurooffice\Vendor; vendor/ itself is not shipped.
# The tree must not sit under a path containing "src": mozart 0.7.1 strips
# the package's autoload dir ("src") from every path it reads, so in /src
# it looks for vendor/firebase/php-jwt/Key.php and fails.
FROM composer:2@sha256:e9b7acaf51666397cca0df2e570b7e1bf01a3bb8154737244025b6e215baaa0e AS app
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
    mkdir /out && mv /build /out/eurooffice && \
    find /out -exec touch -h -d @0 {} +

# Reproducible: mtimes are 0 (above) and the workflow sets SOURCE_DATE_EPOCH=0
# with rewrite-timestamp, so the same app tree gives the same digest. A base
# image bump (node, composer) or a re-run then moves no digest and restarts
# no Nextcloud.

# The image root is the app tree.
FROM scratch
COPY --from=app /out/eurooffice/ /
