FROM docker.io/library/redis:7.4.12-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe
RUN printf '%s\n' 'https://dl-cdn.alpinelinux.org/alpine/v3.22/main' > /tmp/maos-apk-repositories \
 && apk --repositories-file /tmp/maos-apk-repositories add --no-cache --upgrade \
    busybox=1.37.0-r21 busybox-binsh=1.37.0-r21 ssl_client=1.37.0-r21 \
    libcrypto3=3.5.10-r0 libssl3=3.5.10-r0 \
 && apk info -v busybox busybox-binsh ssl_client libcrypto3 libssl3 \
 && rm /tmp/maos-apk-repositories
LABEL org.opencontainers.image.base.name="docker.io/library/redis:7.4.12-alpine" \
      org.opencontainers.image.base.digest="sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe" \
      org.multiagentos.experimental.scope="Unpublished optional Redis security verification; Alpine signed package updates only"
