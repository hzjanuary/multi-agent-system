#!/usr/bin/env bash
# Explicit independent opt-in only. This never calls or changes the default build.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
test -z "$(git status --porcelain)"
test "$(podman info --format '{{.Host.Arch}} {{.Host.Security.Rootless}}')" = 'amd64 true'
revision=$(git rev-parse HEAD)
out=$(realpath -m "$1")
test ! -e "$out"
mkdir -p "$out/proof" "$out/work/source"
stage=bootstrap
report_failure() {
    local rc=$?
    if (( rc != 0 )); then
        printf 'status=FAIL\nstage=%s\nexit=%d\n' "$stage" "$rc" |
          tee "$out/proof/failure-stage.txt" >&2
    fi
    return "$rc"
}
trap report_failure EXIT
tool="$out/work/trivy"
cache="$out/work/cache"
python3 release/optional-stack/archive_gate.py install "$tool"
"$tool" --cache-dir "$cache" image --download-db-only
git archive "$revision" | tar xf - -C "$out/work/source"
src="$out/work/source"
recipes="$src/release/optional-stack"
app=localhost/maos-security:noble-proof-amd64
pg=localhost/maos-pg16-nonroot:verify-amd64
redis=localhost/maos-redis742:narrow-proof-amd64
printf '%s\n' "$revision" > "$out/proof/source-sha.txt"
podman --version > "$out/proof/podman-version.txt"
"$tool" --version > "$out/proof/trivy-version.txt"
cp "$cache/db/metadata.json" "$out/proof/trivy-db-metadata.json"
sha256sum "$cache/db/trivy.db" | cut -d' ' -f1 > "$out/proof/trivy-db-sha256.txt"
for ref in "$app" "$pg" "$redis"; do
  if podman image exists "$ref"; then
    echo "Refusing to overwrite existing local optional image: $ref" >&2
    exit 1
  fi
done
stage=app-build
podman build --platform linux/amd64 --format oci --ignorefile "$recipes/app.context.ignore" --file "$recipes/app.Containerfile" --target runtime --build-arg "VCS_REF=$revision" --tag "$app" "$src" > "$out/work/app-build.log" 2>&1
stage=app-content
podman run --rm -i --pull=never --network none --cap-drop ALL --security-opt no-new-privileges "$app" python - < scripts/ci/check-release-image.py | tee "$out/proof/app-content.txt"
base='docker.io/library/postgres:16-alpine@sha256:5f667e716d3899b935aa34bea216fafc64aab6aa26636dae2db76881b526e614'
stage=postgres-pull
podman pull --platform linux/amd64 "$base" > "$out/work/pg-pull.log" 2>&1
pgctx="$out/work/pg-context"
mkdir "$pgctx"
cp "$recipes/postgres.Containerfile" "$recipes/POSTGRESQL-COPYRIGHT" "$pgctx"
test "$(sha256sum "$pgctx/POSTGRESQL-COPYRIGHT" | cut -d' ' -f1)" = 3d6af92ff8a4c2cdf69afb1cf44edea727922f5cd0cf8b5f72b11cdecac8fdfd
stage=postgres-build
podman build --squash-all --format oci --identity-label=false --platform linux/amd64 --pull=never --network none --file "$pgctx/postgres.Containerfile" --tag "$pg" "$pgctx" > "$out/work/pg-build.log" 2>&1
stage=postgres-config
python3 - "$base" "$pg" <<'PYPG' > "$out/proof/postgres-stock-config.txt"
import json
import subprocess
import sys

def inspect(image):
    return json.loads(subprocess.check_output(["podman", "image", "inspect", image]))[0]["Config"]

stock, candidate = (inspect(x) for x in sys.argv[1:])
assert all(
    (candidate.get("Labels") or {}).get(k) == v
    for k, v in (stock.get("Labels") or {}).items()
)
for key in ("Env", "Entrypoint", "Cmd", "Volumes", "ExposedPorts", "StopSignal"):
    assert stock.get(key) == candidate.get(key), key
assert candidate["User"] == "70:70"
print("PASS: inherited stock PostgreSQL labels/config; explicit nonroot user")
PYPG
stage=redis-build
rctx="$out/work/redis-context"
mkdir "$rctx"
cp "$recipes/redis.Containerfile" "$rctx"
podman build --format oci --platform linux/amd64 --file "$rctx/redis.Containerfile" --tag "$redis" "$rctx" > "$out/work/redis-build.log" 2>&1
gate=0
for item in "app=$app" "postgres=$pg" "redis=$redis"; do
  kind=$(printf '%s' "$item" | cut -f1 -d=)
  ref=$(printf '%s' "$item" | cut -f2- -d=)
  item_dir="$out/work/$kind"
  mkdir "$item_dir"
stage=archive-and-security-$kind
  podman save --format oci-archive --output "$item_dir/image.oci.tar" "$ref"
  python3 - "$item_dir" <<'PY'
import pathlib,sys,tarfile
d=pathlib.Path(sys.argv[1]); (d/'oci-layout').mkdir()
with tarfile.open(d/'image.oci.tar') as ar: ar.extractall(d/'oci-layout',filter='data')
PY
  args=(--input "$item_dir/oci-layout" --platform linux/amd64 --skip-db-update --skip-java-db-update --offline-scan --ignorefile /dev/null)
  "$tool" --cache-dir "$cache" image "${args[@]}" --list-all-pkgs --scanners vuln --format json --output "$item_dir/trivy-raw.json" > "$item_dir/trivy.log" 2>&1
  "$tool" --cache-dir "$cache" image "${args[@]}" --format cyclonedx --output "$item_dir/sbom.cdx.json" > "$item_dir/sbom.log" 2>&1
  python3 release/optional-stack/archive_gate.py verify "$kind" "$ref" "$item_dir" "$item_dir/trivy-raw.json" "$cache/db" || gate=1
  if test -f "$item_dir/gate.json"; then cp "$item_dir/gate.json" "$out/proof/$kind-gate.json"; fi
done
test "$(sha256sum "$cache/db/trivy.db" | cut -d' ' -f1)" = "$(cat "$out/proof/trivy-db-sha256.txt")"
test "$gate" = 0
stage=synthetic-smoke
bash "$recipes/smoke.sh" "$out/work" > "$out/work/smoke.log" 2>&1
printf 'PASS: exact head; internal synthetic migration/readiness and authenticated Redis contract only\n' > "$out/proof/synthetic-smoke.txt"
(cd "$out/proof" && sha256sum *.json *.txt) > "$out/proof/SHA256SUMS"
