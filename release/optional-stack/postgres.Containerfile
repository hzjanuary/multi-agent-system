FROM docker.io/library/postgres:16-alpine@sha256:5f667e716d3899b935aa34bea216fafc64aab6aa26636dae2db76881b526e614
USER 0:0
RUN test -x /usr/local/bin/gosu && rm /usr/local/bin/gosu
COPY --chmod=0644 POSTGRESQL-COPYRIGHT /usr/local/share/licenses/postgresql/COPYRIGHT
LABEL org.opencontainers.image.base.name="docker.io/library/postgres:16-alpine" \
      org.opencontainers.image.base.digest="sha256:5f667e716d3899b935aa34bea216fafc64aab6aa26636dae2db76881b526e614" \
      org.opencontainers.image.title="Multi-Agent OS PostgreSQL 16 nonroot verification candidate" \
      org.opencontainers.image.description="Unpublished defensive test variant using the official entrypoint; removes unused gosu and runs as the upstream Alpine postgres account"
USER 70:70
