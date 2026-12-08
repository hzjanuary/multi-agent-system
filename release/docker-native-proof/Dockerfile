# syntax=docker/dockerfile:1.20.0@sha256:26147acbda4f14c5add9946e2fd2ed543fc402884fd75146bd342a7f6271dc1d
# Draft only; not a released image. Build for the Docker daemon's native Linux architecture.
FROM docker.io/library/postgres:16-alpine@sha256:5f667e716d3899b935aa34bea216fafc64aab6aa26636dae2db76881b526e614 AS stock
FROM stock AS prepared
USER 0:0
RUN set -eu; \
    test -x /usr/local/bin/gosu; \
    test -L /usr/local/bin/su-exec; \
    test "$(readlink /usr/local/bin/su-exec)" = gosu; \
    test "$(id -u postgres):$(id -g postgres)" = 70:70; \
    test "$(stat -c '%u:%g:%a' /var/lib/postgresql/data)" = 70:70:1777; \
    test ! -e /usr/local/share/licenses/postgresql/COPYRIGHT; \
    rm /usr/local/bin/gosu /usr/local/bin/su-exec
COPY --chmod=0644 POSTGRESQL-COPYRIGHT /usr/local/share/licenses/postgresql/COPYRIGHT
# rm/COPY stamp their parent directories. Restore the pinned stock timestamp
# for each existing ancestor without copying stock files back or changing any
# permissions, owners, xattrs, or link targets. The mount isn't an image layer.
RUN --mount=type=bind,from=stock,source=/usr/local,target=/mnt,ro set -eu; \
    for relative in . bin share share/licenses share/licenses/postgresql; do \
        reference="/mnt/$relative"; \
        descendant="/usr/local/$relative"; \
        if test -d "$reference"; then \
            test ! -L "$reference"; \
            test -d "$descendant"; \
            test ! -L "$descendant"; \
            touch -m -r "$reference" "$descendant"; \
        fi; \
    done
# BuildKit RUN writes temporary /etc mount stubs. A literal directory COPY
# retains stock /etc/mtab without resolving its absent procfs target; the
# fresh destination's 0755 root:root header matches this exact pinned stock.
# Keep whole-rootfs verification mandatory; no following RUN before scratch.
COPY --link --from=stock /etc /etc

# This final rootfs has no stock image ancestry; COPY creates its only filesystem layer.
# Reconstruct the pinned stock amd64/arm64 Config exactly except for intentional
# nonroot UID and new source lineage labels. Preserve original GOSU_VERSION as
# upstream metadata only; neither gosu nor the compatibility alias is present.
FROM scratch AS runtime
COPY --from=prepared / /
ARG VCS_REF
LABEL org.opencontainers.image.base.name="docker.io/library/postgres:16-alpine" \
      org.opencontainers.image.base.digest="sha256:5f667e716d3899b935aa34bea216fafc64aab6aa26636dae2db76881b526e614" \
      org.opencontainers.image.source="https://github.com/hzjanuary/multi-agent-system" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.title="Multi-Agent OS PostgreSQL 16 nonroot"
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    GOSU_VERSION=1.20 \
    LANG=en_US.utf8 \
    PG_MAJOR=16 \
    PG_VERSION=16.16 \
    PG_SHA256=9d5cd8633043b75740d5d59749c6b7365e6aeb53c47098b1a5e80bb18f87881a \
    DOCKER_PG_LLVM_DEPS="llvm22-dev 		clang22" \
    PGDATA=/var/lib/postgresql/data
WORKDIR /
VOLUME ["/var/lib/postgresql/data"]
EXPOSE 5432
STOPSIGNAL SIGINT
USER 70:70
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["postgres"]
