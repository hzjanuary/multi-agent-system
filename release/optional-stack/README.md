# Optional Noble/PostgreSQL/Redis verification lane

Opt-in Linux amd64 verification candidate, not the standard Compose stack or a
release. The default backend Dockerfile, Docker context, Compose pins, image/tool
locks and original hosted release workflow are unchanged. The original default
gate still rejects HIGH/CRITICAL findings; a pass here does not waive that
failure. Mako 1.4.3 is the only shared dependency lock change.

## What this builds

- Backend: stock Ubuntu 24.04 Noble digest, Ubuntu archive keyring, sole HTTPS
  snapshot 20261208T000000Z, and native Ubuntu CPython 3.12.3-1ubuntu0.18.
  The temporary CA bind only bootstraps trust. No Debian executable, extension
  or runtime library copied; final trust/Python/glibc/OpenSSL come from Noble
  dpkg packages. Poetry 1.8.5 and export plugin 1.8.0 are build-only; runtime
  installs hash-checked wheels from the canonical lock into an unseeded native
  venv. Actual Ubuntu CPython and dpkg copyright are recorded. The runtime
  lock is exact; future publication review must record or independently pin
  the transitives of the build-only Poetry tooling.
- PostgreSQL: official 16.16 Alpine 3.25 digest. Keep upstream entrypoint,
  PGDATA and PostgreSQL License. Use upstream 70:70 and omit unused gosu from
  the entire export with Podman's all-layer squash (plain layer deletion is
  insufficient). Raw layer, original entrypoint and license hashes checked.
  Copyright source: https://raw.githubusercontent.com/postgres/postgres/REL_16_16/COPYRIGHT.
- Redis: stock 7.4.12 Alpine 3.22 digest, unchanged engine and entrypoint.
  Install only five exact fixed BusyBox/OpenSSL splits via signed APK. Redis
  is RSALv2 OR SSPLv1, neither OSI-approved; verify distribution obligations.
  Ollama stays out of scope; no default service is replaced.

## Local or independent CI

On Linux amd64 with rootless Podman, Netavark/Aardvark, and Python 3.12+, run

    bash release/optional-stack/verify.sh /tmp/maos-optional-proof-UNIQUE

from an exact committed checkout and with unused output path/image tags. It
builds three local images without pushes. One fetched Trivy DB is frozen for
all scans. Missing/unsupported inventories and UNKNOWN/HIGH/CRITICAL findings
fail closed. New hosted workflow has read permissions only and uploads only
scoped sanitized gate summaries/provenance, never images, source trees, raw
logs, databases or credentials. Its actual hosted result is NOT_RUN.

The Compose file is a standalone opt-in alternative, not an override or
default. Use a disposable Compose project and fresh synthetic variables. It
publishes no ports and declares an internal network. The locally tested
entry point was the Podman driver: fresh synthetic DB, normal CLI migration,
HTTP /live and /ready, exact DB revision/marker, authenticated Redis SET/GET/DEL.
No model call. Compose orchestration, production workload and ARM64 are
not established by the prior local evidence.

## Migration, rollback and actual release gates

Never apply in-place to a user volume. The nonroot PG image cannot repair
misowned mounts. Back up, validate a logical restore to a new correctly
owned 70:70 volume, confirm data integrity, rehearse restart and rollback
to the exact stock 16.16 image on detached synthetic/copied data, then review
an independent migration proposal. Prior same-version synthetic rollback
read both test rows; no downgrade, different distro migration or bind mount
was verified. The verification Redis configuration never persisted data.

Prior Fedora amd64 local OCI proof at e2c3db6 plus the lock patch used
Trivy 0.77.0 DB SHA256 ca3f53f24816cbbb815e3c8422463a17df32759d0b8095279eb9206428ddd91e:

| Image | Critical / High | Other rows | Inventory |
| --- | --- | --- | --- |
| Noble backend | 0 / 0 | 66 Medium, 5 Low | 104 Ubuntu, 58 Python |
| PostgreSQL 16 nonroot | 0 / 0 | none | 45 Alpine |
| Patched Redis 7.4 | 0 / 0 | one Medium (zlib) | 20 Alpine |

Prior results do not transfer PASS to this new exact source or DB. Some
source-built software is not inventoried by APK, so zero scanner rows is not
universal assurance. Independent native architecture, exact hosted source,
artifact/license, Python audit, release security and complete clean-install
verification still apply; replacement of defaults would be a separate reviewed
change, not an option this workflow activates.

Before publishing, follow [the standard checklist](../../docs/release/RELEASE-CHECKLIST.md):
review real hosted checks on the exact candidate and actual protected merge,
resolve HIGH/CRITICAL and document decisions about Medium/Unknown, verify private
vulnerability reporting, archives, notices and owner/reviewer approval. No
bypass, image publication, source tag, or deployment belongs to this candidate.
Do not retag historical releases.
