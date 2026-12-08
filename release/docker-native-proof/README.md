# Optional Docker-native PostgreSQL proof (not a release)

This job answers one question: can Docker BuildKit produce a native amd64
PostgreSQL 16.16 image that preserves the official package filesystem and
configuration while running nonroot without a lower layer containing the
unused gosu binary? Nothing here is a default install, support promise, or
approval to replace the Compose image. The optional Podman proof is separate.
The existing release/default CI and all its thresholds remain unchanged.

The same-repository draft workflow accepts only the reviewed
`experiment/optional-noble-stack` branch and no PR from a fork. Docker builds
from the committed archive, picks the pinned official image, reconstructs
its verified GPG/OS/package provenance from the exact original filesystem,
and keeps the final stock config except nonroot UID 70:70 and specific
OCI labels. The final stage starts at scratch with one raw filesystem layer.
The archive gate independently compares pinned official raw layers and image
configuration against the exact candidate Docker image ID. The two intentional
removals are gosu and the upstream PostgreSQL 16 `su-exec` symlink to gosu;
the PostgreSQL LICENSE is added from the existing verified source copy. This
variant does not support custom init scripts that call either removed helper.
Timestamp comparison uses integer modification times (not synthetic export
access/change times). Ownership, modes, xattrs, hardlinks, symlinks, file
bytes, filesystem entries and layer IDs are checked, and uncertain formats
are fail-closed rather than excluded.

The fresh official Trivy DB is held fixed for both the exact output-archive
scan and SBOM. The existing zero HIGH/CRITICAL gate, including issues without
a fix, remains unchanged; unsupported OS coverage and UNKNOWN also fail.
The job uploads only fixed summaries and artifact identities, not image
archives, raw vulnerability/SBOM files, logs or PostgreSQL fixtures.

The isolated Docker smoke requires fresh named volumes, an exact
PostgreSQL 16.15 legacy-created named volume, same-UID upgrade, stored rows
after restart, isolated rollback, and logical restore. All are fixtures
inside a fresh hosted Docker runner with no published ports, real database,
provider calls or credentials. Direct downgrade is not an operator
instruction; existing installations need backup, verification and an
approved migration/rollback runbook. Native ARM or Docker Desktop behavior,
the full app/Redis stack, canonical release CI and a production deployment
are not proved by the new job.
