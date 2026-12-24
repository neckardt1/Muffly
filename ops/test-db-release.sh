#!/usr/bin/env bash
# Run the public entry point against a synthetic TLS source and disposable Rehearsal.
set -euo pipefail
umask 077
if (( $# < 1 || $# > 2 )); then
    echo "Usage: $0 <local PostgreSQL 17 image> [candidate SQL file]" >&2
    exit 2
fi
runner=$(realpath "$(dirname "$0")/db-release.py")
python3 "$(dirname "$runner")/test-mixed-release.py"
plan_file=()
if [[ $# == 2 ]]; then plan_file=("$(realpath "$2")"); fi
docker_host=${DOCKER_HOST-unix:///var/run/docker.sock}
case "$docker_host" in
    unix:///var/run/docker.sock|unix:///run/user/"$(id -u)"/docker.sock) ;;
    *) echo "Use the local system or operator rootless Docker socket" >&2; exit 2 ;;
esac
docker=(docker --host="$docker_host")
work=$(mktemp -d)
image=$("${docker[@]}" image inspect --format '{{.Id}}' "$1")
box=$("${docker[@]}" create --log-driver=none --tmpfs /var/lib/postgresql/data \
    -p 127.0.0.1::5432 --entrypoint bash "$image" -ec '
    umask 077
    openssl rand -hex 32 > /tmp/fixture-password
    chown postgres:postgres /tmp/fixture-password
    export POSTGRES_PASSWORD_FILE=/tmp/fixture-password
    { printf "127.0.0.1:*:postgres:postgres:"; cat /tmp/fixture-password; } > /tmp/fixture-passfile
    gosu postgres openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=synthetic \
        -addext subjectAltName=IP:127.0.0.1 -keyout /tmp/server.key -out /tmp/server.crt 2>/dev/null
    exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/server.crt -c ssl_key_file=/tmp/server.key')
cleanup() {
    "${docker[@]}" rm -fv "$box" >/dev/null
    rm -rf "$work"
}
trap cleanup EXIT
cd "$work"
"${docker[@]}" start "$box" >/dev/null
"${docker[@]}" exec "$box" sh -ec 'i=0; until [ "$(cat /proc/1/comm)" = postgres ] && pg_isready -q; do i=$((i+1)); [ "$i" -lt 60 ]; sleep 1; done'
port=$("${docker[@]}" port "$box" 5432/tcp)
export NECKARDT_APPS_RUNNER_DIR="$work/state"
mkdir -p state repo
"${docker[@]}" cp "$box:/tmp/server.crt" state/root.crt
"${docker[@]}" cp "$box:/tmp/fixture-passfile" state/passfile
chmod 0600 state/passfile
python3 - "${port##*:}" "$image" <<'PY'
import json, sys
from pathlib import Path
Path("state/config.json").write_text(json.dumps(dict(host="127.0.0.1", port=int(sys.argv[1]),
    user="postgres", database="postgres", passfile=str(Path("state/passfile").resolve()), image=sys.argv[2])))
PY
cd repo
git init -q -b main
git config user.name Fixture
git config user.email fixture@example.invalid
migrations=apps/backend/supabase/migrations
mkdir -p apps/backend/supabase/functions/drill
echo 'export const value = 0;' > apps/backend/supabase/functions/drill/index.ts
mkdir -p "$migrations"
initial=20260101000000_initial
change=20260102000000_add_label
echo 'create table public.fixture (id bigint generated always as identity primary key, label text unique);' > "$migrations/$initial.sql"
git add .
git commit -qm baseline
base=$(git rev-parse HEAD)
sql=("${docker[@]}" exec -i -u postgres "$box" psql -Xqv ON_ERROR_STOP=1)
"${sql[@]}" < "$migrations/$initial.sql"
"${sql[@]}" <<'SQL'
create schema supabase_migrations;
create table supabase_migrations.schema_migrations(version text primary key, name text, statements text[]);
insert into supabase_migrations.schema_migrations values ('20260101000000','initial',
array['create table public.fixture (id bigint generated always as identity primary key, label text unique)']);
insert into public.fixture(label) values ('fixture-A'), ('fixture-B');
SQL
cat > "$migrations/$change.sql" <<'SQL'
-- Release fixture
alter table public.fixture add column enabled boolean default true;
insert into public.fixture(label) values ('fixture-C');
SQL
git add .
git commit -qm candidate
head=$(git rev-parse HEAD)
git update-ref refs/remotes/origin/main "$head"
"$runner" backup "$base"

# Run the candidate before merge, with the source passfile unavailable.
git update-ref refs/remotes/origin/main "$base"
git checkout -q --detach "$base"
mv ../state/passfile ../offline-passfile
if "$runner" rehearse-candidate "$base" "$head"; then exit 1; fi
if "$runner" rehearse-candidate "$base" "$head" --apply; then exit 1; fi
approve() {
    python3 - "$base" "$1" "$change.sql" "$2" <<'PYTHON'
import hashlib, json, sys
from pathlib import Path
base, head, migration, approved_base = sys.argv[1:]
state = Path("../state")
archive, = state.glob("*.dump")
record = dict(base=approved_base, migration=migration, archive=archive.name,
              sha256=hashlib.sha256(archive.read_bytes()).hexdigest())
(state / (head + ".rehearsal.json")).write_text(json.dumps(record))
PYTHON
}
approve "$head" "$head"
if "$runner" rehearse-candidate "$base" "$head"; then exit 1; fi
approve "$head" "$base"
git checkout -q --detach "$head"
echo 'export const value = 1;' > apps/backend/supabase/functions/drill/index.ts
git commit -qam 'mixed candidate'
mixed=$(git rev-parse HEAD)
approve "$mixed" "$base"
echo 'select 1;' > "$migrations/20260103000000_unexpected.sql"
git add .
git commit -qm 'unexpected extra SQL'
extra=$(git rev-parse HEAD)
approve "$extra" "$base"
git checkout -q --detach "$base"
if "$runner" rehearse-candidate "$base" "$extra"; then exit 1; fi
"$runner" rehearse-candidate "$base" "$head"
"$runner" rehearse-candidate "$base" "$mixed"
test "$(find ../state -maxdepth 1 -name '*.dump' | wc -l)" = 1
test "$("${sql[@]}" -Atc 'select count(*) from public.fixture')" = 2
mv ../offline-passfile ../state/passfile
git update-ref refs/remotes/origin/main "$head"
git checkout -q main
if DOCKER_HOST=tcp://127.0.0.1:1 "$runner" deploy "$base" "$head"; then exit 1; fi
test "$(find ../state -maxdepth 1 -name '*.dump' | wc -l)" = 1
"$runner" rehearse "$base" "$head"
"$runner" deploy "$base" "$head"
test "$("${sql[@]}" -Atc 'select count(*) from public.fixture')" = 2

# A wrong CA must stop before credentials, a backup or an apply.
mv ../state/root.crt ../state/good.crt
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=wrong \
    -keyout ../wrong.key -out ../state/root.crt 2>/dev/null
if "$runner" deploy "$base" "$head" --apply; then exit 1; fi
mv ../state/good.crt ../state/root.crt

mv ../state/passfile ../good-passfile
: > ../state/passfile
if "$runner" deploy "$base" "$head" --apply; then exit 1; fi
mv ../good-passfile ../state/passfile

# A changed ledger name or SQL under the same version must stop before a write.
"${sql[@]}" -c "update supabase_migrations.schema_migrations set name='different'"
if "$runner" deploy "$base" "$head" --apply; then exit 1; fi
"${sql[@]}" -c "update supabase_migrations.schema_migrations set name='initial'"
"${sql[@]}" -c "update supabase_migrations.schema_migrations set statements = array['select 42']"
if "$runner" deploy "$base" "$head" --apply; then exit 1; fi
"${sql[@]}" -c "update supabase_migrations.schema_migrations set statements = array['create table public.fixture (id bigint generated always as identity primary key, label text unique)']"

# Absence is allowed, but either supplied probe must still block a bad release.
mkdir ../state/checks
echo 'select false' > "../state/checks/$base.restore.sql"
if "$runner" deploy "$base" "$head" --apply; then exit 1; fi
test "$("${sql[@]}" -Atc 'select count(*) from public.fixture')" = 2
mv "../state/checks/$base.restore.sql" "../state/checks/$head.smoke.sql"
if "$runner" deploy "$base" "$head" --apply; then exit 1; fi
test "$("${sql[@]}" -Atc 'select count(*) from public.fixture')" = 2
echo "select array_agg(label order by id) = array['fixture-A', 'fixture-B'] and (select last_value from public.fixture_id_seq) = 2 from public.fixture;" > "../state/checks/$base.restore.sql"
echo "select array_agg(id order by id) = array[1,2,3]::bigint[] and bool_and(enabled) from public.fixture;" > "../state/checks/$head.smoke.sql"
"$runner" deploy "$base" "$head" --apply
test "$("${sql[@]}" -Atc 'select count(*) from public.fixture where enabled')" = 3
python3 "$(dirname "$runner")/test-pinned-baseline.py" "$box" "$head" "${plan_file[@]}"
echo 'Disposable TLS source and Rehearsal passed.'
