FROM alpine:3.22
RUN apk add --no-cache postgresql17-client
COPY purge.sh /usr/local/bin/purge.sh
USER nobody
# Unhealthy = the last run failed, for example because Umami has a new table.
HEALTHCHECK --interval=5m --timeout=5s --start-period=10m CMD test -f /tmp/umami-purge-ok
ENTRYPOINT ["/usr/local/bin/purge.sh"]
