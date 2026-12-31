# Euro-Office Document Server with our sdkjs and web-apps patches on top of the release.
#
# The editor engine (sdkjs) is rebuilt from the exact commits the release
# pins, with patches/*.patch applied, and the embed API comes from
# the same release with web-apps/*.patch. The rest is the official image.
#
# Remove a patch once upstream ships it; when both sets are empty, switch
# stacks/eurooffice back to the official image and delete this directory.
#   web-apps/0001: prepare a document-free desktop editor for the connector.
#   patches/0001: Euro-Office/sdkjs, send the open auth while the editor builds its
#         interface (saves about 0.4 s when the server must convert).
#   patches/0002: overlap common font downloads with toolbar setup in
#         prepared editors. Depends on web-apps/0001 and patches/0001.
#   patches/0003: resolve mapped numbering symbols after reading the
#         level font. Remove when Euro-Office/sdkjs#480 ships.
#
# A release bump only moves BASE_IMAGE (Renovate does it): the build reads
# the sdkjs and sdkjs-forms commits that release pins from its tag in
# Euro-Office/DocumentServer. If a patch no longer applies, the build fails
# and the running image stays; check whether upstream merged it.
ARG BASE_IMAGE=ghcr.io/euro-office/documentserver:v9.3.9@sha256:3ec9b42a7cae7eddea198a458a0ad1bb3aaf660a878b00ebe610030a580ae152

FROM ${BASE_IMAGE} AS release
FROM node:20-bookworm@sha256:8f693eaa7e0a8e71560c9a82b55fd54c2ae920a2ba5d2cde28bac7d1c01c9ba5 AS sdkjs
ARG BASE_IMAGE
WORKDIR /src
RUN set -e; image=${BASE_IMAGE%@*}; tag=${image##*:}; \
    git init -q ds && \
    git -C ds fetch -q --depth 1 --filter=blob:none https://github.com/Euro-Office/DocumentServer.git "refs/tags/$tag" && \
    for name in sdkjs sdkjs-forms; do \
      ref=$(git -C ds ls-tree FETCH_HEAD "$name" | awk '{print $3}'); \
      echo "$name $ref"; \
      git init -q $name && \
      git -C $name fetch -q --depth 1 https://github.com/Euro-Office/$name.git "$ref" && \
      git -C $name checkout -q FETCH_HEAD; \
    done; \
    git -C ds show FETCH_HEAD:VERSION > /src/VERSION
RUN cd sdkjs/build && npm ci --no-audit --no-fund
COPY patches/ /patches/
RUN cd sdkjs && for p in /patches/*.patch; do [ -e "$p" ] || continue; git apply "$p" || exit 1; done
COPY test-bullets.cjs /test-bullets.cjs
RUN cd sdkjs && node /test-bullets.cjs
RUN cd sdkjs/build && \
    export BUILD_ROOT=/out SDK_ADDONS=/src/sdkjs-forms PRODUCT_VERSION=$(cat /src/VERSION) && \
    for editor in word cell slide visio; do npm run build:$editor || exit 1; done

# api.js is plain source with three release substitutions. Check it against
# the unmodified image before patching. The entrypoint fills HASH_POSTFIX.
COPY --from=release /var/www/euro-office/documentserver/web-apps/apps/api/documents/api.js.tpl /release.tpl
COPY web-apps/ /web-patches/
COPY test-prepare.cjs /test-prepare.cjs
RUN set -eu; \
    ref=$(git -C ds ls-tree FETCH_HEAD web-apps | awk '{print $3}'); \
    api=apps/api/documents/api.js; \
    git init -q web-apps; cd web-apps; \
    git fetch -q --depth 1 --filter=blob:none https://github.com/Euro-Office/web-apps.git "$ref"; \
    git checkout -q FETCH_HEAD -- "$api"; \
    version=$(cat /src/VERSION); \
    render_api() { sed -e "s/{{PRODUCT_VERSION}}/$version/g" -e 's/{{APP_CUSTOMER_NAME}}/Euro Office/g' -e "s/?_dc=0/?_dc=$version-0/g" "$api"; }; \
    render_api > /original.tpl; cmp /original.tpl /release.tpl; \
    for p in /web-patches/*.patch; do [ -e "$p" ] || continue; git apply "$p"; done; \
    render_api > /out/api.js.tpl; node /test-prepare.cjs /out/api.js.tpl

FROM release
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/api.js.tpl /var/www/euro-office/documentserver/web-apps/apps/api/documents/api.js.tpl
ARG SDK=/var/www/euro-office/documentserver/sdkjs
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/word/sdk-all-min.js /out/sdkjs/word/sdk-all.js ${SDK}/word/
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/cell/sdk-all-min.js /out/sdkjs/cell/sdk-all.js ${SDK}/cell/
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/slide/sdk-all-min.js /out/sdkjs/slide/sdk-all.js ${SDK}/slide/
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/visio/sdk-all-min.js /out/sdkjs/visio/sdk-all.js ${SDK}/visio/
# x2t writes its script caches only when they are missing.
RUN find ${SDK} -name sdk-all.cache -delete
