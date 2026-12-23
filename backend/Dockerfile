FROM python:3.12-slim@sha256:12316debbfb86890f6b2d825820612741ba527ad5a44e3902759141d572bfe8f AS base
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    POETRY_VERSION=1.8.5 \
    POETRY_NO_INTERACTION=1 \
    POETRY_VIRTUALENVS_CREATE=false
WORKDIR /app
RUN pip install --no-cache-dir "poetry==${POETRY_VERSION}"
COPY backend/pyproject.toml backend/poetry.lock ./

FROM base AS dev
RUN poetry install --with dev --no-root
COPY backend/app ./app
COPY backend/maos_examples ./maos_examples
COPY backend/alembic.ini ./
COPY backend/alembic ./alembic
CMD ["pytest"]

FROM base AS requirements
RUN poetry export --only main --format requirements.txt --output /requirements.txt

FROM ghcr.io/astral-sh/uv:0.9.7@sha256:ba4857bf2a068e9bc0e64eed8563b065908a4cd6bfb66b531a9c424c8e25e142 AS uv-build-tool
FROM docker.io/library/python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 AS ubuntu-bootstrap-certs
# Use the signed Noble glibc packages (USN-9730-1) and separately pin the
# shadow-utils security update (USN-9867-1), retaining the Python snapshot.
FROM docker.io/library/ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391 AS runtime-os
RUN --mount=type=bind,from=ubuntu-bootstrap-certs,source=/etc/ssl/certs/ca-certificates.crt,target=/tmp/bootstrap-ca-certificates.crt,ro \
    printf 'Types: deb\nURIs: https://snapshot.ubuntu.com/ubuntu/20261214T000000Z/\nSuites: noble noble-updates noble-security\nComponents: main\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' > /etc/apt/sources.list.d/ubuntu.sources \
 && test -z "$(grep -hE '^[[:space:]]*deb([[:space:]]|-src)' /etc/apt/sources.list 2>/dev/null || :)" \
 && apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=/dev/null -o Acquire::https::CaInfo=/tmp/bootstrap-ca-certificates.crt update \
 && DEBIAN_FRONTEND=noninteractive apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=/dev/null -o Acquire::https::CaInfo=/tmp/bootstrap-ca-certificates.crt install -y --no-install-recommends ca-certificates python3.12=3.12.3-1ubuntu0.18 libstdc++6 libgcc-s1 libc-bin=2.39-0ubuntu8.13 libc6=2.39-0ubuntu8.13 \
 && test -s /etc/ssl/certs/ca-certificates.crt \
 && printf 'Types: deb\nURIs: https://snapshot.ubuntu.com/ubuntu/20261218T000000Z/\nSuites: noble-security\nComponents: main\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' > /tmp/shadow-security.sources \
 && apt-get -o Dir::Etc::sourcelist=/tmp/shadow-security.sources -o Dir::Etc::sourceparts=/dev/null update \
 && DEBIAN_FRONTEND=noninteractive apt-get -o Dir::Etc::sourcelist=/tmp/shadow-security.sources -o Dir::Etc::sourceparts=/dev/null install -y --no-install-recommends \
      login=1:4.13+dfsg1-4ubuntu3.4 passwd=1:4.13+dfsg1-4ubuntu3.4 \
 && for pkg in login passwd; do test "$(dpkg-query -W -f='${Version}' "$pkg")" = "1:4.13+dfsg1-4ubuntu3.4" || exit 1; done \
 && test "$(dpkg-query -W -f='${Version}' python3.12)" = 3.12.3-1ubuntu0.18 \
 && rm /tmp/shadow-security.sources \
 && test -s /usr/share/doc/python3.12/copyright \
 && test -s /var/lib/dpkg/status \
 && dpkg-query -W python3.12 libc-bin libc6 libstdc++6 libgcc-s1 \
 && for pkg in libc-bin libc6; do test "$(dpkg-query -W -f='${Version}' "$pkg")" = 2.39-0ubuntu8.13 || exit 1; done \
 && apt-get -s purge mount > /tmp/maos-mount-purge.sim \
 && cat /tmp/maos-mount-purge.sim \
 && test "$(awk '/^(Remv|Purg) /{print $2}' /tmp/maos-mount-purge.sim)" = mount \
 && apt-get -y purge mount && rm /tmp/maos-mount-purge.sim \
 && test ! -e /usr/bin/mount && test ! -e /usr/bin/umount \
 && rm -rf /var/lib/apt/lists/*

# Production only: build the application venv with the same native interpreter
# and libraries as the final stage. The existing Poetry export supplies the lock;
# no Debian binaries, Python packages or Poetry tools are copied into runtime.
FROM runtime-os AS runtime-dependencies
COPY --from=uv-build-tool /uv /usr/local/bin/uv
COPY --from=requirements /requirements.txt /requirements.txt
ENV UV_PYTHON_DOWNLOADS=never UV_LINK_MODE=copy
RUN uv venv --python /usr/bin/python3.12 /opt/venv \
 && uv pip install --python /opt/venv/bin/python --no-deps --require-hashes --only-binary=:all: --no-cache -r /requirements.txt \
 && uv pip check --python /opt/venv/bin/python \
 && /opt/venv/bin/python -c "import importlib.util as u,asyncpg,cffi,greenlet,meteorjson,pydantic_core,uvloop; assert all(u.find_spec(name) is None for name in ('pip', 'poetry', 'ensurepip', 'orjson'))"

COPY scripts/ops/license_inventory.py /tmp/license_inventory.py
COPY release/third-party /tmp/third-party
RUN /opt/venv/bin/python /tmp/license_inventory.py --os-profile ubuntu-noble --output /licenses --supplements /tmp/third-party

FROM base AS release-source
COPY backend/app ./app
RUN rm -rf app/tests

FROM runtime-os AS runtime
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PATH=/opt/venv/bin:$PATH
WORKDIR /app
COPY --from=runtime-dependencies /opt/venv /opt/venv
RUN groupadd --system app && useradd --system --gid app --home-dir /app --shell /usr/sbin/nologin app
COPY --from=release-source --chown=app:app /app/app ./app
COPY --chown=app:app backend/maos_examples ./maos_examples
COPY --chown=app:app backend/alembic.ini ./
COPY --chown=app:app backend/alembic ./alembic
COPY --from=runtime-dependencies --chown=app:app /licenses ./licenses
COPY --chown=app:app LICENSE NOTICE ./licenses/project/
ARG VCS_REF
LABEL org.opencontainers.image.revision=$VCS_REF \
      org.opencontainers.image.source="https://github.com/hzjanuary/multi-agent-system" \
      org.opencontainers.image.base.digest="sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391"
USER app
EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
