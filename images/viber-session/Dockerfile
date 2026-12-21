# viber-session: Viber Desktop for Linux, headless, one pod per account
# (specs/003-viber; the pod <-> CLI seam is contracts/pod-helper.md).
#
# The image carries no Viber binary: Viber's licence does not allow
# redistribution and this image is public on ghcr. entrypoint.sh downloads
# the pinned .deb onto the account's volume at first start and checks its
# SHA-256 (research.md R3, build.pinned-viber).
#
# Renovate moves the FROM lines; other pins change deliberately.

FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09 AS build

RUN apt-get update \
    && apt-get install -y --no-install-recommends g++ gcc libc6-dev pkg-config qt6-base-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
COPY hexkey_shim.c store_dump.cpp ./
# -fno-builtin and -fno-tree-loop-distribute-patterns keep the shim's
# fallback byte loop from compiling back into a call to memcpy.
RUN gcc -O2 -Wall -Wextra -shared -fPIC -fno-builtin -fno-tree-loop-distribute-patterns \
        -o hexkey_shim.so hexkey_shim.c -ldl \
    && g++ -O2 -Wall -Wextra -fPIC -std=c++17 -o viber-store-dump store_dump.cpp \
        $(pkg-config --cflags --libs Qt6Core Qt6Sql)

FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09

# Viber 29.7.0.15's Depends (dpkg-deb -f viber.deb Depends), in their
# Ubuntu 24.04 names; then the virtual screen, the tools viber-helper drives,
# procps for the stack's readiness probe (pgrep), and fonts so Cyrillic
# renders. The store harness needs no Qt from Ubuntu:
# it runs against Viber's own Qt (LD_LIBRARY_PATH, QT_PLUGIN_PATH).
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        libegl1 libgl1 libice6 libsm6 libx11-xcb1 libx11-6 libxcomposite1 \
        libxdamage1 libxext6 libxfixes3 libxrandr2 libxss1 libxtst6 libasound2t64 \
        libbrotli1 libbz2-1.0 libdbus-1-3 libdrm2 libexpat1 libfontconfig1 \
        libfreetype6 libgbm1 libglib2.0-0t64 libgssapi-krb5-2 libnspr4 libnss3 \
        libpng16-16t64 libpulse0 libudev1 libva-drm2 libva2 libwayland-client0 \
        libwayland-cursor0 libwayland-egl1 libxcb-dri3-0 libxcb-glx0 libxcb-icccm4 \
        libxcb-image0 libxcb-keysyms1 libxcb-randr0 libxcb-render-util0 \
        libxcb-render0 libxcb-shape0 libxcb-shm0 libxcb-sync1 libxcb-xfixes0 \
        libxcb-xkb1 libxcb1 libxkbcommon-x11-0 libxkbcommon0 libxkbfile1 zlib1g libzstd1 \
        xvfb xdotool xclip python3 python3-pyatspi at-spi2-core dbus-daemon \
        imagemagick zbar-tools qrencode curl ca-certificates util-linux procps \
        fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix

COPY --from=build /src/hexkey_shim.so /usr/local/lib/hexkey_shim.so
COPY --from=build /src/viber-store-dump /usr/local/bin/viber-store-dump
COPY entrypoint.sh idle_watchdog.sh /usr/local/bin/
COPY viber_helper.py /usr/local/bin/viber-helper

# uid 1000 is the base image's "ubuntu" user; it becomes "viber" with HOME=/data.
RUN userdel -r ubuntu \
    && useradd --uid 1000 --user-group --home-dir /data --no-create-home --shell /usr/sbin/nologin viber \
    && mkdir -p /data /run/viber && chown 1000:1000 /data /run/viber \
    && chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/idle_watchdog.sh /usr/local/bin/viber-helper

ENV HOME=/data LANG=C.UTF-8
USER 1000:1000
WORKDIR /data
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
