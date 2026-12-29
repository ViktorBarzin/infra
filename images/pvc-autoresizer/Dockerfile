# pvc-autoresizer with our patches on top of the release.
#
# The binary is rebuilt from the source of the release tag that UPSTREAM
# names, with patches/*.patch applied, and replaces the one in the official
# image. Everything else is the official image.
#
# Approved workaround (Viktor, 2026-12-29) for upstream
# topolvm/pvc-autoresizer#418. Removal: switch stacks/pvc-autoresizer back to
# the official image once a release includes the leader-election flags, then
# delete this directory and .github/workflows/build-pvc-autoresizer.yml.
#   0001: topolvm/pvc-autoresizer#418, flags for leader election
#         (--leader-election=false and the lease timings). The release
#         hardcodes leader election, so the leader renews its Lease every
#         2 s: about 0.49 etcd writes/s for a loop that runs every 10 min.
#
# A release bump only moves UPSTREAM (Renovate opens a pull request for a
# minor). The build clones the matching tag; if a patch no longer applies,
# the build fails and the running image stays: check whether upstream merged
# it.
ARG UPSTREAM=ghcr.io/topolvm/pvc-autoresizer:0.23.0@sha256:e73bdc719ce99cd77f3f1ca6347b5a652484bd30616c710f80807c175e444605

FROM golang:1.26@sha256:32e4116251cf38ec753a68834050bf4c973d3fd6678ffc02a0d932d1bcd4b0f3 AS build
ARG UPSTREAM
WORKDIR /src
RUN set -e; ref=${UPSTREAM%@*}; tag=v${ref##*:}; \
    git clone -q --depth 1 --branch "$tag" https://github.com/topolvm/pvc-autoresizer.git . && \
    git log -1 --format='%H %s'
COPY patches/ /patches/
RUN for p in /patches/*.patch; do [ -e "$p" ] || continue; git apply "$p" || exit 1; done
# The same build as upstream's Dockerfile.
RUN CGO_ENABLED=0 GOARCH=amd64 go build -ldflags="-w -s" -a -o pvc-autoresizer cmd/*.go

FROM ${UPSTREAM}
COPY --from=build /src/pvc-autoresizer /pvc-autoresizer
