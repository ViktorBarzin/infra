# Euro-Office Document Server with our sdkjs patches on top of the release.
#
# The editor engine (sdkjs) is rebuilt from the exact commits the release
# pins, with patches/*.patch applied, and only its bundles replace the
# release's. Everything else is the official image.
#
# Remove a patch once upstream ships it; when patches/ is empty, switch
# stacks/eurooffice back to the official image and delete this directory.
#   0001: Euro-Office/sdkjs, send the open auth while the editor builds its
#         interface (saves about 0.4 s when the server must convert).
#
# A release bump only moves BASE_IMAGE (Renovate does it): the build reads
# the sdkjs and sdkjs-forms commits that release pins from its tag in
# Euro-Office/DocumentServer. If a patch no longer applies, the build fails
# and the running image stays; check whether upstream merged it.
ARG BASE_IMAGE=ghcr.io/euro-office/documentserver:v9.3.9@sha256:3ec9b42a7cae7eddea198a458a0ad1bb3aaf660a878b00ebe610030a580ae152

FROM node:20-bookworm@sha256:8f693eaa7e0a8e71560c9a82b55fd54c2ae920a2ba5d2cde28bac7d1c01c9ba5 AS sdkjs
ARG BASE_IMAGE
WORKDIR /src
RUN set -e; tag=${BASE_IMAGE##*:}; \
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
RUN cd sdkjs/build && \
    export BUILD_ROOT=/out SDK_ADDONS=/src/sdkjs-forms PRODUCT_VERSION=$(cat /src/VERSION) && \
    for editor in word cell slide visio; do npm run build:$editor || exit 1; done

FROM ${BASE_IMAGE}
ARG SDK=/var/www/euro-office/documentserver/sdkjs
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/word/sdk-all-min.js /out/sdkjs/word/sdk-all.js ${SDK}/word/
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/cell/sdk-all-min.js /out/sdkjs/cell/sdk-all.js ${SDK}/cell/
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/slide/sdk-all-min.js /out/sdkjs/slide/sdk-all.js ${SDK}/slide/
COPY --from=sdkjs --chown=ds:ds --chmod=444 /out/sdkjs/visio/sdk-all-min.js /out/sdkjs/visio/sdk-all.js ${SDK}/visio/
# x2t writes its script caches only when they are missing.
RUN find ${SDK} -name sdk-all.cache -delete
