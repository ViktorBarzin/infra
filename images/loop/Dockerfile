# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# loop: supercronic for Loops (ADR-0069, modules/kubernetes/loop). A Loop's
# init container runs this image once per pod start: loop-install copies the
# static supercronic binary and the Loop's crontab into an emptyDir at /loop,
# checks the crontab, and exits. The Loop container then runs
# /loop/supercronic from the job's own image, so the job keeps its image and
# script and needs no cron of its own.
# busybox gives the install script a shell and cp; Renovate moves its digest.
FROM busybox:1.37.0-musl@sha256:ab3c17bffe320906cb217e1ef8d840a2c188a4a133b53216f6f10acb6360981d

# Upgrade by hand: change the version, take the SHA1SUM from the release notes
# (https://github.com/aptible/supercronic/releases), check it against the
# downloaded file, and put the file's sha256 here. The build fails if the
# download does not match.
ADD --checksum=sha256:e618162b8c48b42027460defcfebf68349011c99c65e263a9965623a035be48f --chmod=0755 \
    https://github.com/aptible/supercronic/releases/download/v0.2.52/supercronic-linux-amd64 /usr/local/bin/supercronic
COPY --chmod=0755 loop-install /usr/local/bin/loop-install

# nobody: the install works in pods that require a non-root user, and an
# emptyDir is writable by every user.
USER 65534:65534
ENTRYPOINT ["/usr/local/bin/loop-install"]
