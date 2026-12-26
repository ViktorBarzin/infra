#!/bin/sh
# Init container for a neko browser pod (modules/kubernetes/neko_web). Copies
# the neko image's stock web client from /var/www into the shared /www volume,
# which the neko container mounts over /var/www, and adds the phone layer to it:
#   - touchpad.js + touchpad.css: trackpad-style touch input and a full-screen
#     picture layout (see touchpad.js);
#   - a viewport that covers the notch and does not zoom the page;
#   - a web app manifest, so "Add to Home Screen" on an iPhone gives a
#     full-screen app with its own icon. When NEKO_TOKEN is set (the proxy, whose
#     hostname already holds it) the start URL also signs in.
# Settings come from /client/layer.env, which the module writes:
#   NEKO_TITLE      page and Home Screen title
#   NEKO_USER       neko user name the page signs in as
#   NEKO_HOST_TOKEN 1 when the hostname is <prefix>-<token>.<domain>
# Patching the image's own files at start-up, rather than shipping a copy of
# index.html, keeps this working when the neko image (and its hashed bundle
# names) is upgraded.
set -eu

. /client/layer.env
: "${NEKO_TITLE:?}" "${NEKO_USER:?}" "${NEKO_HOST_TOKEN:=0}" "${NEKO_TOKEN:=}"

cp -a /var/www/. /www/
cp /client/touchpad.js /client/touchpad.css /www/
# Home Screen icon: a globe instead of neko's cat.
cp /client/icon-180.png /www/apple-touch-icon.png
cp /client/icon-192.png /www/android-chrome-192x192.png
cp /client/icon-512.png /www/android-chrome-512x512.png

head='<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">'
head="$head"'<meta name="apple-mobile-web-app-capable" content="yes">'
head="$head"'<meta name="mobile-web-app-capable" content="yes">'
head="$head"'<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">'
head="$head"'<meta name="apple-mobile-web-app-title" content="'"$NEKO_TITLE"'">'
# The layer's URLs carry a checksum of its files. Brave on iOS kept running a
# cached touchpad.js after an update, without asking the server, although every
# response says Cache-Control: no-cache; it does fetch the new index.html, so a
# changed URL there makes it load the new files.
v=$(cat /client/touchpad.js /client/touchpad.css | cksum | cut -d' ' -f1)
head="$head"'<link rel="stylesheet" href="touchpad.css?v='"$v"'">'
head="$head"'<script src="touchpad.js?v='"$v"'" data-user="'"$NEKO_USER"'" data-host-token="'"$NEKO_HOST_TOKEN"'"></script>'

sed -i "s#<meta name=\"viewport\"[^>]*>#$head#" /www/index.html
sed -i "s#<title>[^<]*</title>#<title>$NEKO_TITLE</title>#" /www/index.html
# Fail the pod loudly if a new neko release changed the markup we patch.
grep -q 'touchpad.js' /www/index.html

start="/"
if [ -n "$NEKO_TOKEN" ]; then start="/?usr=${NEKO_USER}&pwd=${NEKO_TOKEN}"; fi
cat > /www/site.webmanifest <<EOF
{
  "name": "${NEKO_TITLE} browser",
  "short_name": "${NEKO_TITLE}",
  "start_url": "${start}",
  "scope": "/",
  "display": "fullscreen",
  "background_color": "#000000",
  "theme_color": "#000000",
  "icons": [
    {"src": "android-chrome-192x192.png", "sizes": "192x192", "type": "image/png"},
    {"src": "android-chrome-512x512.png", "sizes": "512x512", "type": "image/png"}
  ]
}
EOF
