# stremio-library: the runtime of the "Our server" Stremio addon
# (stacks/stremio/files, mounted from a ConfigMap at /app). The addon itself
# is standard-library Python; the image adds ffmpeg and ffsubsync, which time
# English subtitles to the sound of the playing file (subtitles.py).
# Renovate moves the FROM line (digest and patch bumps land; minors and
# majors open a pull request); other pins change deliberately.
FROM python:3.14.5-slim-trixie@sha256:c845af9399020c7e562969a13689e929074a10fd057acd1b1fad06a2fb068e97

# A static ffmpeg (about 80 MB) in place of Debian's, which brings 650 MB of
# libraries for codecs the addon never uses. Only ffmpeg is needed: ffsubsync
# runs on a WAV file that the addon extracts itself.
COPY --from=docker.io/mwader/static-ffmpeg:9.1@sha256:dd09509d8c2152bfa601c8c20e3dd166bde906d37951b9f7e8bbd922267f5ac9 /ffmpeg /usr/local/bin/ffmpeg

# pip is removed once the pins are installed: nothing pip-installs at runtime.
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --disable-pip-version-check -r /tmp/requirements.txt \
    && rm /tmp/requirements.txt \
    && pip uninstall -y pip \
    && ffsubsync --version

USER 65534:65534
