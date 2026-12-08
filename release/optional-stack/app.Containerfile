FROM ghcr.io/astral-sh/uv:0.9.7@sha256:ba4857bf2a068e9bc0e64eed8563b065908a4cd6bfb66b531a9c424c8e25e142 AS uv
FROM docker.io/library/python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 AS bootstrap-certs
FROM docker.io/library/ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS native-runtime
ARG UBUNTU_APT_SNAPSHOT=20261208T000000Z
RUN --mount=type=bind,from=bootstrap-certs,source=/etc/ssl/certs/ca-certificates.crt,target=/tmp/bootstrap-ca-certificates.crt,ro \
    printf 'Types: deb\nURIs: https://snapshot.ubuntu.com/ubuntu/%s/\nSuites: noble noble-updates noble-security\nComponents: main\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' "$UBUNTU_APT_SNAPSHOT" > /etc/apt/sources.list.d/ubuntu.sources \
 && test -z "$(grep -hE '^[[:space:]]*deb([[:space:]]|-src)' /etc/apt/sources.list 2>/dev/null || :)" \
 && apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=/dev/null -o Acquire::https::CaInfo=/tmp/bootstrap-ca-certificates.crt update \
 && DEBIAN_FRONTEND=noninteractive apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=/dev/null -o Acquire::https::CaInfo=/tmp/bootstrap-ca-certificates.crt install -y --no-install-recommends ca-certificates python3.12=3.12.3-1ubuntu0.18 libstdc++6 libgcc-s1 \
 && test -s /etc/ssl/certs/ca-certificates.crt \
 && test -s /usr/share/doc/python3.12/copyright \
 && test -s /var/lib/dpkg/status \
 && dpkg-query -W python3.12 libc6 libstdc++6 libgcc-s1 \
 && apt-get -s purge mount > /tmp/maos-mount-purge.sim \
 && cat /tmp/maos-mount-purge.sim \
 && test "$(awk '/^(Remv|Purg) /{print $2}' /tmp/maos-mount-purge.sim)" = mount \
 && apt-get -y purge mount && rm /tmp/maos-mount-purge.sim \
 && test ! -e /usr/bin/mount && test ! -e /usr/bin/umount \
 && rm -rf /var/lib/apt/lists/*

FROM native-runtime AS wheel-builder
COPY --from=uv /uv /usr/local/bin/uv
ENV UV_PYTHON_DOWNLOADS=never UV_LINK_MODE=copy POETRY_NO_INTERACTION=1
WORKDIR /lock
RUN uv venv --python /usr/bin/python3.12 /opt/poetry-tools \
 && uv pip install --python /opt/poetry-tools/bin/python --only-binary=:all: --no-cache poetry==1.8.5 poetry-plugin-export==1.8.0
COPY backend/pyproject.toml backend/poetry.lock backend/README.md ./
RUN /opt/poetry-tools/bin/poetry check --lock \
 && /opt/poetry-tools/bin/poetry export --only main --format requirements.txt --output /requirements.txt \
 && uv venv --python /usr/bin/python3.12 /opt/venv \
 && uv pip install --python /opt/venv/bin/python --no-deps --require-hashes --only-binary=:all: --no-cache -r /requirements.txt \
 && uv pip check --python /opt/venv/bin/python \
 && /opt/venv/bin/python -c "import importlib.util as u,asyncpg,cffi,greenlet,pydantic_core,uvloop; assert u.find_spec('pip') is None and u.find_spec('poetry') is None"
COPY scripts/ops/license_inventory.py /tmp/license_inventory.py
COPY release/third-party /tmp/third-party
COPY release/optional-stack/stack-provenance.json /tmp/third-party/stack.json
RUN /opt/venv/bin/python /tmp/license_inventory.py --os-profile ubuntu-noble --output /licenses --supplements /tmp/third-party

FROM native-runtime AS release-source
COPY backend/app /release/app
RUN rm -rf /release/app/tests

FROM native-runtime AS runtime
ARG VCS_REF
LABEL org.opencontainers.image.revision=$VCS_REF \
      org.opencontainers.image.source="https://github.com/hzjanuary/multi-agent-system" \
      org.opencontainers.image.base.digest="sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391" \
      org.opencontainers.image.description="Unpublished experimental Noble Multi-Agent OS image"
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PATH=/opt/venv/bin:$PATH
WORKDIR /app
RUN groupadd --system app && useradd --system --gid app --home-dir /app --shell /usr/sbin/nologin app
COPY --from=wheel-builder /opt/venv /opt/venv
COPY --from=release-source --chown=app:app /release/app ./app
COPY --chown=app:app backend/maos_examples ./maos_examples
COPY --chown=app:app backend/alembic.ini ./alembic.ini
COPY --chown=app:app backend/alembic ./alembic
COPY --from=wheel-builder --chown=app:app /licenses ./licenses
COPY --chown=app:app LICENSE NOTICE ./licenses/project/
USER app
EXPOSE 8000
CMD ["uvicorn","app.main:app","--host","0.0.0.0","--port","8000"]
