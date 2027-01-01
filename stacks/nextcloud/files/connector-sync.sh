#!/bin/sh
# Copies our eurooffice connector build (main.tf local.connector_image, an
# image volume at /opt/eurooffice-app) over the PVC's custom_apps/eurooffice,
# on every start, before the upgrade hook, so a new build gets its app-only
# `occ upgrade` in the same start.
#
# Why a copy and not the image volume at custom_apps/eurooffice: CRI-O mounts
# image volumes before the other volumes, so the PVC subPath mounts on
# /var/www, /var/www/html and custom_apps hide any image volume below them
# (known CRI-O limitation, review notes of cri-o/cri-o#10652). From the CRI-O
# switch of the workers on 2026-12-31 until this copy, Nextcloud ran the
# app-store connector without our patches. Remove this copy and mount the
# image at custom_apps/eurooffice again once CRI-O mounts image volumes in
# path order.
set -eu
rsync -rlt --delete /opt/eurooffice-app/ /var/www/html/custom_apps/eurooffice/
echo "connector-sync: custom_apps/eurooffice matches the mounted build"
