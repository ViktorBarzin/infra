FROM alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f
# nsenter (util-linux-misc) to reach the host's systemd; jq for options.json.
RUN apk add --no-cache util-linux-misc jq
COPY lib.sh run.sh /app/
CMD ["/app/run.sh"]
