# job-runtime: the tools the frequent infra CronJobs need, baked in so their
# pods stop running `apk add` / `pip install` on every start. Each install
# wrote 14-60 MB to the node's container layer on sdc, and the 11 CronJobs
# that did it ran about 1,500 times a day (measured 2026-10-15).
# Renovate moves the FROM line (digest and patch bumps land; minors and
# majors open a pull request); other pins change deliberately.
FROM python:3.15-alpine3.24@sha256:6947c3eacf26112c4cfe9197abade4e09c985bf27213f8be46a86e0c7a51a71e

# postgresql-client: net-worth-to-ha (wealthfolio) reads the wealthfolio_sync DB
# android-tools (adb): projector-logcat streams the London projector's logcat
RUN apk add --no-cache curl jq sqlite openssh-client postgresql-client android-tools

# pip is removed once the pins are installed: nothing pip-installs at runtime,
# and pip's vendored urllib3, msgpack and setuptools carry High CVEs that no
# pip release has fixed yet (pip 26.2.1, 2026-10).
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --disable-pip-version-check -r /tmp/requirements.txt \
    && rm /tmp/requirements.txt \
    && pip uninstall -y pip
