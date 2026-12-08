#!/usr/bin/env bash
# Runs on a fresh native GitHub Docker runner, not a user or shared daemon.
set -euo pipefail
umask 077
test "${GITHUB_ACTIONS:-}" = true
test "${GITHUB_REPOSITORY:-}" = hzjanuary/multi-agent-system
test "$(uname -s):$(uname -m)" = Linux:x86_64
case "$(docker info --format '{{.OSType}}:{{.Architecture}}')" in
    linux:x86_64|linux:amd64) : ;;
    *) exit 1 ;;
esac
[[ "${GITHUB_RUN_ID:-}-${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]+-[0-9]+$ ]]
test "$1" = "$RUNNER_TEMP/maos-pg-native"
test ! -e "$1"
out=$1
work="$out/private"
proof="$out/proof"
mkdir -p "$proof" "$work"
stage=bootstrap
finish() {
    local rc=$?
    if (( rc != 0 )); then
        printf 'status=FAIL\nstage=%s\nexit=%d\n' "$stage" "$rc" | tee "$proof/failure-stage.txt" >&2
    fi
    find "$proof" -maxdepth 1 -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 -r sha256sum | sed "s|$proof/||" > "$proof/SHA256SUMS"
    rm -rf "$work"
    return "$rc"
}
trap finish EXIT
root="$(git rev-parse --show-toplevel)"
cd "$root"
test -z "$(git status --porcelain)"
rev=$(git rev-parse HEAD)
suffix="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
tag="maos-pg-native-local:ci-$suffix"
stock='docker.io/library/postgres:16-alpine@sha256:5d522d0586817f1c679d9ae2c1952fc2989fefe65d48738982b48501c558f6ee'
legacy='docker.io/library/postgres:16-alpine@sha256:cbf42f0edc946c0bc1b8eeed62403734e1f25dc67a3491455d07a92fdb558b28'
printf '%s\n' "$rev" > "$proof/source-sha.txt"
docker version --format '{{.Server.Version}}' > "$proof/docker-server-version.txt"
! docker image inspect "$tag" >/dev/null 2>&1
stage=source
mkdir -p "$work/source"
git archive "$rev" | tar xf - -C "$work/source"
ctx="$work/source/release/docker-native-proof"
test "$(sha256sum "$ctx/POSTGRESQL-COPYRIGHT" | cut -d' ' -f1)" = 3d6af92ff8a4c2cdf69afb1cf44edea727922f5cd0cf8b5f72b11cdecac8fdfd
stage=verified-registry-bases
docker pull --platform linux/amd64 "$stock" > "$work/stock-pull.log" 2>&1
docker pull --platform linux/amd64 "$legacy" > "$work/legacy-pull.log" 2>&1
test "$(docker image inspect --format '{{.Id}}' "$stock")" = sha256:1041b4d17c2e92c48f1a882907c9a8adc558a9662addf35f351b22e4f629d3ab
test "$(docker image inspect --format '{{.Id}}' "$legacy")" = sha256:6a2e324ebe59af6031c4c1cd96c1d5072c2ebc36563d2196365e43b8297c062d
stage=native-scratch-build
DOCKER_BUILDKIT=1 docker build --platform linux/amd64 --network none --target runtime \
  --build-arg "VCS_REF=$rev" --tag "$tag" --file "$ctx/Dockerfile" "$ctx" > "$work/build.log" 2>&1
id=$(docker image inspect --format '{{.Id}}' "$tag")
stage=archive-identity-and-lineage
docker image save -o "$work/stock.tar" "$stock"
docker image save -o "$work/candidate.tar" "$tag"
python3 "$ctx/verify_pg_archive.py" --stock "$work/stock.tar" --candidate "$work/candidate.tar" \
  --revision "$rev" --arch amd64 --candidate-image-id "$id" > "$proof/native-archive-verification.json"
stage=exact-archive-trivy
tool="$work/trivy"
cache="$work/trivy-cache"
python3 "$work/source/release/optional-stack/archive_gate.py" install "$tool"
"$tool" --cache-dir "$cache" image --download-db-only > "$work/trivy-download.log" 2>&1
db_before=$(sha256sum "$cache/db/trivy.db")
args=(--input "$work/candidate.tar" --platform linux/amd64 --skip-db-update --skip-java-db-update --offline-scan --ignorefile /dev/null)
"$tool" --cache-dir "$cache" image "${args[@]}" --list-all-pkgs --scanners vuln --format json \
  --output "$work/trivy-raw.json" > "$work/trivy.log" 2>&1
"$tool" --cache-dir "$cache" image "${args[@]}" --format cyclonedx --output "$work/sbom.cdx.json" > "$work/sbom.log" 2>&1
test "$(sha256sum "$cache/db/trivy.db")" = "$db_before"
python3 "$ctx/verify_pg_scan.py" "$work" "$proof" "$id" "$rev"
stage=synthetic-fresh-upgrade-restart-rollback-restore
bash "$ctx/smoke_pg.sh" "$tag" "$legacy" "$work" "$suffix" > "$proof/smoke.txt" 2>"$work/smoke.log"
printf '%s\n' 'PASS: Docker amd64 PostgreSQL only; no default stack or publication changed.'
