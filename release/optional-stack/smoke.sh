#!/usr/bin/env bash
set -euo pipefail
output=$(realpath "$1")
mkdir -p "$output"
app=localhost/maos-security:noble-proof-amd64
pg=localhost/maos-pg16-nonroot:verify-amd64
redis=localhost/maos-redis742:narrow-proof-amd64
suffix=$$
net=maos-noble-synthetic-net-$suffix
npg=maos-noble-synthetic-postgres-$suffix
nredis=maos-noble-synthetic-redis-$suffix
napp=maos-noble-synthetic-app-$suffix
vol=maos-noble-synthetic-pgvol-$suffix
tag='maos-purpose=isolated-noble-proof'
DBPASS=$(python3 -c 'import secrets; print(secrets.token_hex(20))')
REDISPASS=$(python3 -c 'import secrets; print(secrets.token_hex(20))')
JWT_VALUE=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
for n in "$npg" "$nredis" "$napp"; do ! podman container exists "$n"; done
! podman network exists "$net"
! podman volume exists "$vol"
podman network create --internal --label "$tag" "$net"
podman volume create --label "$tag" "$vol"
cleanup(){
 local rc=$? n
 for n in "$napp" "$nredis" "$npg"; do
  if podman container exists "$n"; then
   podman logs "$n" > "$output/$n.log" 2>&1 || :
   podman stop --time 15 "$n" >/dev/null || :
   podman rm "$n" >/dev/null || :
  fi
 done
 podman volume rm "$vol" >/dev/null || :
 podman network rm "$net" >/dev/null || :
 exit "$rc"
}
trap cleanup EXIT
test "$(podman network inspect "$net" --format '{{.Internal}}')" = true
podman run -d --pull=never --network "$net" --network-alias postgres --name "$npg" --label "$tag" --cap-drop=ALL --security-opt=no-new-privileges -v "$vol:/var/lib/postgresql/data" -e "POSTGRES_PASSWORD=${DBPASS}" -e POSTGRES_USER=maosproof -e POSTGRES_DB=maosproof "$pg"
podman run -d --pull=never --network "$net" --network-alias redis --name "$nredis" --label "$tag" --security-opt=no-new-privileges "$redis" redis-server --save '' --appendonly no --requirepass "${REDISPASS}"

for ((i=1;i<=45;i++)); do
 if podman exec "$npg" sh -ec 'test "$(cat /proc/1/comm)" = postgres && pg_isready -U maosproof -d maosproof'; then break; fi
 sleep 1
done
test "$(podman exec -e "REDISCLI_AUTH=${REDISPASS}" "$nredis" redis-cli PING)" = PONG
DB_DSN="postgresql+asyncpg://maosproof:${DBPASS}@postgres:5432/maosproof"
REDIS_DSN="redis://:${REDISPASS}@redis:6379/0"
common=(--pull=never --network "$net" --cap-drop=ALL --security-opt=no-new-privileges --label "$tag" -e "DATABASE_URL=${DB_DSN}" -e "REDIS_URL=${REDIS_DSN}" -e APP_ENV=testing -e "JWT_SECRET_KEY=${JWT_VALUE}" -e LLM_PROVIDER=ollama -e LLM_MODEL=isolated-no-inference -e OLLAMA_BASE_URL=http://127.0.0.1:9)
podman run --rm "${common[@]}" "$app" python -m app.cli migrate
podman run -d "${common[@]}" --name "$napp" "$app"
for ((i=1;i<=40;i++)); do
 if podman exec "$napp" python -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8000/live",timeout=2).close()' >/dev/null 2>&1; then break; fi
 sleep 1
done
podman exec -i "$napp" python - <<'PY'
import asyncio, json, os, urllib.request
from pathlib import Path
import asyncpg, redis.asyncio as redis
assert os.geteuid()!=0
status=Path('/proc/1/status').read_text().splitlines()
assert any(x.startswith('CapEff:') and int(x.split()[1],16)==0 for x in status)
assert any(x.startswith('NoNewPrivs:') and x.split()[1]=='1' for x in status)
def route(p):
 with urllib.request.urlopen('http://127.0.0.1:8000'+p,timeout=6) as response:
  assert response.status==200
  return json.load(response)
assert route('/live')['status']=='alive'
r=route('/ready'); assert r['status']=='ready',r
assert {c['name']:c['status'] for c in r['checks']}=={'postgres_schema':'ok','configuration':'ok','redis_notifications':'ok'}, r
print('/live and /ready return HTTP 200, all dependency checks ok')
async def clients():
 conn=await asyncpg.connect(os.environ['DATABASE_URL'].replace('postgresql+asyncpg:','postgresql:',1))
 try:
  assert await conn.fetchval("select version_num from alembic_version")=='029_headless_01'
  assert await conn.fetchval("select product from maos_instance where id=1")=='headless-1'
 finally: await conn.close()
 cache=redis.from_url(os.environ['REDIS_URL'],decode_responses=True)
 try:
  await cache.set('maos:noble:isolated-proof-key','synthetic',ex=30)
  assert await cache.get('maos:noble:isolated-proof-key')=='synthetic'
  assert await cache.delete('maos:noble:isolated-proof-key')==1
 finally: await cache.aclose()
 print('asyncpg exact migration revision and marker, Redis authenticated SET/GET/DEL PASS')
asyncio.run(clients())
PY
for n in "$napp" "$nredis" "$npg"; do
 test -z "$(podman port "$n")"
done
echo 'Internal bridge (no host port mappings), synthetic PostgreSQL and Redis only; inference did not run.'
