#!/usr/bin/env bash
# Disposable Docker DB verification. No user input, provider, real DB, or published port.
set -eu -o pipefail
candidate=$1
legacy=$2
private=$3
suffix=$4
fresh="maos-pg-fresh-$suffix"
existing="maos-pg-legacy-$suffix"
restored="maos-pg-restored-$suffix"
label="maos-proof=docker-native-$suffix"
names=()
volumes=()
PGPASSWORD=$(python3 -c 'import secrets; print(secrets.token_hex(24))')
export PGPASSWORD
password_file="$private/synthetic-pg-password"
password_mount=/run/maos-proof-pg-password

cleanup() {
    local rc=$? n
    trap - EXIT
    for n in "${names[@]}"; do
        docker rm -f "$n" >/dev/null 2>&1 || :
        if docker container inspect "$n" >/dev/null 2>&1; then rc=1; fi
    done
    mkdir -p "$private"
    rm -f "$private/fixture.dump" "$password_file" || rc=1
    if test -e "$password_file" || test -e "$private/fixture.dump"; then rc=1; fi
    for n in "${volumes[@]}"; do
        docker volume rm "$n" >/dev/null || rc=1
        if docker volume inspect "$n" >/dev/null 2>&1; then rc=1; fi
    done
    if (( rc == 0 )); then
        printf '%s\n' 'PASS: named synthetic volumes, containers and logical fixture removed.'
    fi
    exit "$rc"
}
trap cleanup EXIT
# Host parent is private; the container's UID 70 can read the file only through
# the explicit read-only, single-file bind. No secret value enters Docker argv.
test "$(stat -c '%a' "$private")" = 700
test ! -e "$password_file"
printf '%s' "$PGPASSWORD" > "$password_file"
chmod 0444 "$password_file"
new_volume() {
    local n=$1
    ! docker volume inspect "$n" >/dev/null 2>&1
    ! docker container inspect "$n" >/dev/null 2>&1
    docker volume create --label "$label" "$n" >/dev/null
    volumes+=("$n")
    names+=("$n")
}
pg_sql() {
    docker exec -i --env PGPASSWORD "$1" \
      psql -h 127.0.0.1 -U proof -d proof -X -qAt -v ON_ERROR_STOP=1 -c "$2"
}
check_live() {
    local n=$1 image=$2
    test "$(docker inspect --format '{{.Image}}' "$n")" = "$(docker image inspect --format '{{.Id}}' "$image")"
    test "$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$n")" = none
    test "$(docker inspect --format '{{json .Path}} {{json .Args}}' "$n")" = '"docker-entrypoint.sh" ["postgres"]'
    test -z "$(docker port "$n")"
    local count
    for ((count=1; count<=45; count++)); do
        if docker exec "$n" sh -ec 'test "$(cat /proc/1/comm)" = postgres' >/dev/null 2>&1 &&
           test "$(pg_sql "$n" 'SELECT 1' 2>/dev/null || :)" = 1; then
            return 0
        fi
        sleep 1
    done
    return 1
}
start_pg() {
    local n=$1 image=$2 mode=$3
    local -a caps=()
    if test "$mode" = nonroot; then
        caps=(--user 70:70 --cap-drop ALL --security-opt=no-new-privileges)
    fi
    docker run --detach --pull=never --name "$n" --network none --label "$label" \
      --mount "type=volume,source=$n,target=/var/lib/postgresql/data" \
      --mount "type=bind,source=$password_file,target=$password_mount,readonly" \
      --env POSTGRES_USER=proof --env POSTGRES_DB=proof --env "POSTGRES_PASSWORD_FILE=$password_mount" \
      "${caps[@]}" "$image" >/dev/null
    check_live "$n" "$image"
    test "$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/run/maos-proof-pg-password"}}{{.RW}}{{end}}{{end}}' "$n")" = false
    docker exec --user 70:70 "$n" sh -ec 'test -r "$POSTGRES_PASSWORD_FILE"; test "$(stat -c %a "$POSTGRES_PASSWORD_FILE")" = 444'
    docker exec "$n" sh -ec 'test "$(stat -c "%u:%g:%a" "$PGDATA")" = 70:70:700'
    if test "$mode" = nonroot; then
        docker exec "$n" sh -ec 'test "$(id -u):$(id -g)" = 70:70; test "$(cat /proc/1/comm)" = postgres; grep -Eq "^CapEff:[[:space:]]+0+$" /proc/1/status; grep -Eq "^NoNewPrivs:[[:space:]]+1$" /proc/1/status'
    fi
}
seed() {
    pg_sql "$1" "CREATE TABLE proof_fixture (id INTEGER GENERATED ALWAYS AS IDENTITY, marker TEXT NOT NULL); INSERT INTO proof_fixture (marker) VALUES ('pre-upgrade');" >/dev/null
}
count_markers() {
    pg_sql "$1" "SELECT string_agg(id || ':' || marker, ',' ORDER BY id) FROM proof_fixture"
}
stop_pg() {
    docker stop --timeout 20 "$1" >/dev/null
    test "$(docker inspect --format '{{.State.ExitCode}}' "$1")" = 0
    docker rm "$1" >/dev/null
}

new_volume "$fresh"
start_pg "$fresh" "$candidate" nonroot
test "$(pg_sql "$fresh" 'SHOW server_version_num')" = 160016
seed "$fresh"
stop_pg "$fresh"
start_pg "$fresh" "$candidate" nonroot
test "$(count_markers "$fresh")" = '1:pre-upgrade'
stop_pg "$fresh"

new_volume "$existing"
start_pg "$existing" "$legacy" stock
test "$(pg_sql "$existing" 'SHOW server_version_num')" = 160015
seed "$existing"
docker exec --env PGPASSWORD "$existing" pg_dump -h 127.0.0.1 -U proof -d proof --format custom > "$private/fixture.dump"
test -s "$private/fixture.dump"
stop_pg "$existing"
start_pg "$existing" "$candidate" nonroot
test "$(pg_sql "$existing" 'SHOW server_version_num')" = 160016
test "$(count_markers "$existing")" = '1:pre-upgrade'
pg_sql "$existing" "INSERT INTO proof_fixture (marker) VALUES ('post-upgrade')" >/dev/null
stop_pg "$existing"
start_pg "$existing" "$candidate" nonroot
test "$(count_markers "$existing")" = '1:pre-upgrade,2:post-upgrade'
stop_pg "$existing"
# Direct rollback is tested on this disposable same-major fixture, not advised
# for production. The separate logical restore proof uses the pre-upgrade dump.
start_pg "$existing" "$legacy" stock
test "$(pg_sql "$existing" 'SHOW server_version_num')" = 160015
test "$(count_markers "$existing")" = '1:pre-upgrade,2:post-upgrade'
stop_pg "$existing"

new_volume "$restored"
start_pg "$restored" "$candidate" nonroot
docker exec --interactive --env PGPASSWORD "$restored" pg_restore --exit-on-error -h 127.0.0.1 -U proof -d proof < "$private/fixture.dump"
test "$(count_markers "$restored")" = '1:pre-upgrade'
stop_pg "$restored"
printf '%s\n' 'PASS: fresh nonroot, legacy 16.15 volume → 16.16 same UID, persisted after restart, isolated 16.15 rollback and pre-upgrade logical restore.'
