#!/bin/bash
# Runs the cedar-backup job's own images, settings, and scripts against a local
# Postgres and a fake bucket that enforces the backup account's permissions,
# then restores the result. Needs Docker, jq, and yq. All data is made up.
set -Eeuo pipefail

cedar=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "${cedar}/../.." && pwd)
id="cedar-backup-test-$$"
work=$(cd "$(mktemp -d)" && pwd -P)
job="${cedar}/stage/backup.yaml"
bucket=gpo-cedar-backups-stage
lock="hashtext('address_register_load')"

cleanup() {
  docker ps --all --quiet --filter "label=${id}" | xargs docker rm --force --volumes > /dev/null 2>&1 || true
  docker network rm "${id}" > /dev/null 2>&1 || true
  rm -rf "${work}"
}
trap cleanup EXIT
trap 'echo "FAIL: line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; touch "${work}/failed"; exit 1; }
start() { local name=$1; shift; docker run --detach --label "${id}" --network "${id}" --name "${id}-${name}" --network-alias "${name}" "$@" > /dev/null; }
sql() { local db=$1; shift; docker exec --interactive "${id}-db" psql --username=postgres --dbname="${db}" --no-psqlrc --quiet --tuples-only --no-align --set=ON_ERROR_STOP=1 "$@"; }

# The job's container, as the job runs it, with the folders its volumes are mounted from.
# Usage: job_container <dump|upload> <db or "-"> <backup dir> <stored files dir> <docker options>
job_container() {
  # shellcheck disable=SC2034 # the volumes' names, read with ${!volume}
  local name=$1 db=$2 backup=$3 receipts=$4 scripts="${work}/scripts"; shift 4
  local spec image; spec=$(yq --output-format=json ".spec.jobTemplate.spec.template.spec | (.initContainers + .containers)[] | select(.name == \"${name}\")" "${job}")
  image=$(jq -r .image <<<"${spec}")
  local env=(--env PGHOST=db --env PGUSER=gpo --env PGPASSWORD=test --env "PGDATABASE=${db}"
    --env CLOUDSDK_API_ENDPOINT_OVERRIDES_STORAGE=http://bucket:8080/ --env CLOUDSDK_AUTH_DISABLE_CREDENTIALS=True)
  while read -r pair; do env+=(--env "${pair}"); done < <(jq -r '.env[] | select(.value) | "\(.name)=\(.value)"' <<<"${spec}")
  local volume path mode mounts=()
  while read -r volume path mode; do mounts+=(--volume "${!volume}:${path}:${mode}"); done \
    < <(jq -r '.volumeMounts[] | "\(.name) \(.mountPath) \(if .readOnly then "ro" else "rw" end)"' <<<"${spec}")
  docker run --label "${id}" --network "${id}" --platform "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${image}")" \
    --user 1000:1000 --memory "$(jq -r '.resources.limits.memory | sub("i$"; "")' <<<"${spec}")" \
    "${mounts[@]}" "${env[@]}" \
    "$@" "${image}" bash "/scripts/${name}.sh"
}
new_dir() { mkdir -p "${work}/$1" && chmod 777 "${work}/$1" && echo "${work}/$1"; }
until_dumping() { # <backup dir> <pid>
  until [[ -n $(find "$1" -name cedar.dump -size +1000000c) ]]; do kill -0 "$2" 2> /dev/null || fail "no dump: $(cat "$1.log")"; sleep 0.1; done
}
store() { # <root> <kind> <contents> : writes a file the way Cedar stores one, and prints its key
  local sum; sum=$(printf '%s' "$3" | sha256sum | cut -d' ' -f1)
  mkdir -p "$1/artifacts/$2" && printf '%s' "$3" > "$1/artifacts/$2/${sum}.pdf" && echo "$2/${sum}.pdf"
}
objects() { docker exec "${id}-fake" wget -qO- "http://localhost:4443/storage/v1/b/$1/o?maxResults=5000" | jq -r '.items[]?.name' | sort; }

mkdir -p "${work}/scripts"
for script in dump.sh upload.sh; do yq ".data.\"${script}\"" "${cedar}/resources/backup-scripts.yaml" > "${work}/scripts/${script}"; done

docker network create "${id}" > /dev/null
start db --env POSTGRES_PASSWORD=test "$(yq '.spec.jobTemplate.spec.template.spec.initContainers[0].image' "${job}")"
start fake fsouza/fake-gcs-server:1.52.2 -scheme http -port 4443 -backend memory -external-url http://bucket:8080
bucket() { local name=$1; shift; start "${name}" --volume "${cedar}/tests/bucket-permissions.py:/proxy.py:ro" python:3.13-alpine python /proxy.py fake "$@"; }
bucket bucket 2
bucket no-files 2 files/
bucket no-monthly 2 monthly/
until docker exec "${id}-db" pg_isready --username=postgres --host=127.0.0.1 > /dev/null 2>&1; do sleep 0.3; done
for name in "${bucket}" big no-files no-monthly; do
  docker exec "${id}-fake" wget -qO- --header='Content-Type: application/json' --post-data="{\"name\":\"${name}\"}" http://localhost:4443/storage/v1/b > /dev/null
done

sql postgres --command="CREATE ROLE gpo LOGIN PASSWORD 'test'" --command='CREATE DATABASE cedar OWNER gpo' --command='CREATE DATABASE big OWNER gpo' --command='CREATE DATABASE restored OWNER gpo'
sql cedar <<SQL
SET ROLE gpo;
CREATE EXTENSION pg_trgm;
CREATE TABLE artifact (uri text PRIMARY KEY);
CREATE TABLE payment (id serial PRIMARY KEY, donor text);
INSERT INTO payment (donor) SELECT 'Donor ' || g FROM generate_series(1, 5000) g;
CREATE FUNCTION no_delete() RETURNS trigger LANGUAGE plpgsql AS \$\$ BEGIN RAISE 'never deleted'; END \$\$;
CREATE TRIGGER no_delete BEFORE DELETE ON payment FOR EACH ROW EXECUTE FUNCTION no_delete();
CREATE SCHEMA address_register;
CREATE TABLE address_register.street AS SELECT g AS id, 'Street ' || g AS name FROM generate_series(1, 2000) g;
CREATE INDEX ON address_register.street USING GIN (name gin_trgm_ops);
SQL

settings() {
  # The fake bucket allows what the backup account's two roles do.
  diff <(cat "${repo}"/tf/modules/app/cedar/*.tf | awk '$1 == "role" { role = $3 } $1 == "members" || ($1 == "member" && role ~ /roles\/storage\./) { print role, $3 } $1 == "policy_data" { print $1, $3 }') - <<'ACCESS' || fail "who can use the backup bucket changed: only the project's Owners may read or delete a backup"
"roles/storage.legacyBucketOwner" ["projectOwner:${data.google_client_config.current.project}"]
"roles/storage.legacyObjectOwner" ["projectOwner:${data.google_client_config.current.project}"]
"roles/storage.objectCreator" [google_service_account.backup.member]
"roles/storage.legacyBucketReader" [google_service_account.backup.member]
policy_data data.google_iam_policy.backups.policy_data
ACCESS
  ! grep --quiet 'google_storage_bucket_iam_\(member\|binding\)' "${repo}"/tf/modules/app/cedar/*.tf || fail "a rule outside the bucket's access list would fight with it"
  ok "the backup account can only create and list, and only Owners can read or delete"

  local claim; claim=$(yq '.spec.volumeClaimTemplates[0].metadata.name + "-" + .metadata.name + "-0"' "${cedar}/stage/statefulset.yaml")
  [[ $(yq '.spec.jobTemplate.spec.template.spec.volumes[] | select(.name == "receipts") | .persistentVolumeClaim.claimName' "${job}") == "${claim}" ]] || fail "the job does not mount Cedar's disk, ${claim}"
  ok "the job mounts Cedar's disk"
}

failed_dumps() {
  # 200 MB that does not compress, so a dump is slow enough to interrupt and
  # larger than the 150 MiB from which gcloud can upload in parts.
  sql big --command='SET ROLE gpo' --command="CREATE TABLE filler AS SELECT (SELECT string_agg(uuid_send(gen_random_uuid()), '') FROM generate_series(1, 16384 + g * 0)) AS bytes FROM generate_series(1, 800) g"

  local dir; dir=$(new_dir killed)
  job_container dump big "${dir}" - --name "${id}-killed" > "${dir}.log" 2>&1 &
  until_dumping "${dir}" $!
  # The container can exit before this command does, which fails it with 137.
  docker exec "${id}-killed" bash -c 'for p in /proc/[0-9]*; do [[ $(cat $p/comm 2>/dev/null) == pg_dump ]] && kill -9 ${p#/proc/}; done' || true
  if wait $!; then fail "a killed pg_dump did not fail the job"; fi
  grep -q 'the dump failed' "${dir}.log" || fail "unexpected: $(cat "${dir}.log")"
  ok "a pg_dump killed partway fails the job"

  dir=$(new_dir lost)
  job_container dump big "${dir}" - > "${dir}.log" 2>&1 &
  until_dumping "${dir}" $!
  sql postgres --command="SELECT pg_terminate_backend(pid) FROM pg_locks WHERE locktype = 'advisory' AND granted AND database = (SELECT oid FROM pg_database WHERE datname = 'big')" > /dev/null
  if wait $!; then fail "losing the lock did not fail the job"; fi
  ok "losing the address lock during a dump fails the job"

  dir=$(new_dir big)
  job_container dump big "${dir}" - > "${dir}.log" 2>&1 || fail "big dump: $(cat "${dir}.log")"

  # A pg_dump that reports success, but whose file is cut off.
  local cut; cut=$(new_dir cut)
  printf '%s\n' '#!/bin/bash' '/usr/lib/postgresql/18/bin/pg_dump "$@" && truncate --size=5000000 /backup/cedar.dump' > "${work}/pg_dump"
  chmod 755 "${work}/pg_dump"
  if job_container dump big "${cut}" - --volume "${work}/pg_dump:/usr/local/bin/pg_dump:ro" > "${cut}.log" 2>&1; then fail "a cut-off dump did not fail the job"; fi
  [[ $(wc -c < "${cut}/cedar.dump") -eq 5000000 ]] || fail "the dump was not cut off: $(cat "${cut}.log")"
  ok "a cut-off dump fails the job before the upload"

  [[ $(wc -c < "${dir}/cedar.dump") -gt $((150 * 1024 * 1024)) ]] || fail "the big dump is under 150 MiB"
  mkdir -p "${work}/no-files"
  for _ in 1 2; do
    job_container upload - "${dir}" "${work}/no-files" --env BACKUP_BUCKET=big > "${dir}.log" 2>&1 || fail "big upload: $(tail -5 "${dir}.log")"
    sleep 1
  done
  [[ $(objects big | grep -c '^daily/') -eq 2 && $(objects big | grep -c '^monthly/') -eq 1 ]] || fail "big bucket holds: $(objects big)"
  ok "a dump over 150 MiB uploads twice without permission to delete, with no stored files yet"
}

address_load() {
  local dir; dir=$(new_dir waits)
  sql cedar --command="SELECT pg_advisory_lock(${lock})" --command='SELECT pg_sleep(5)' > /dev/null &
  sleep 1
  local began=${SECONDS}
  job_container dump cedar "${dir}" - > "${dir}.log" 2>&1 || fail "dump after a load: $(cat "${dir}.log")"
  [[ $((SECONDS - began)) -ge 3 ]] || fail "the dump did not wait for the address load"
  ok "a dump waits for an address load to finish"

  # A dump held up by a locked table, so there is time to try a load.
  sql cedar --command='BEGIN' --command='LOCK TABLE payment' --command='SELECT pg_sleep(6)' > /dev/null &
  sleep 1
  dir=$(new_dir blocks)
  job_container dump cedar "${dir}" - > "${dir}.log" 2>&1 &
  local dump=$!
  sleep 3
  [[ $(sql cedar --command="SELECT pg_try_advisory_lock(${lock})") == f ]] || fail "an address load could start during a dump"
  wait "${dump}" || fail "dump: $(cat "${dir}.log")"
  ok "an address load refuses to start during a dump"
}

files_and_restore() {
  local data dir receipt cheque half late
  data=$(new_dir data); dir=$(new_dir nightly)
  receipt=$(store "${data}" pdf 'receipt 1'); cheque=$(store "${data}" attachment 'cheque 1')
  half=$(store "${data}" attachment 'a whole deposit slip'); printf 'a who' > "${data}/artifacts/${half}"
  touch "${data}/artifacts/${receipt}.1234.tmp"
  sql cedar --command="INSERT INTO artifact VALUES ('${receipt}'), ('${cheque}'), ('${half}')"

  job_container dump cedar "${dir}" - > "${dir}.log" 2>&1 || fail "dump: $(cat "${dir}.log")"
  if job_container upload - "${dir}" "${data}" > "${dir}.log" 2>&1; then fail "a half-written file did not fail the job"; fi
  grep -q "not uploaded, contents do not match the name: ${half}" "${dir}.log" || fail "unexpected: $(cat "${dir}.log")"
  diff <(printf '%s\n' "files/${cheque}" "files/${receipt}" | sort) <(objects "${bucket}" | grep '^files/') || fail "wrong files after the first night"
  ok "a half-written file fails the job, and the other files are still uploaded"

  store "${data}" attachment 'a whole deposit slip' > /dev/null
  late=$(store "${data}" pdf 'receipt 2'); sql cedar --command="INSERT INTO artifact VALUES ('${late}')"
  sleep 1
  job_container dump cedar "${dir}" - > "${dir}.log" 2>&1 || fail "dump: $(cat "${dir}.log")"
  docker logs "${id}-bucket" 2>&1 | grep -c '/upload/' > "${work}/uploads-before"
  job_container upload - "${dir}" "${data}" > "${dir}.log" 2>&1 || fail "second night: $(cat "${dir}.log")"
  grep -q 'stored files: 4 on disk, 2 new' "${dir}.log" || fail "unexpected: $(tail -3 "${dir}.log")"
  [[ $(objects "${bucket}" | grep -c '^daily/') -eq 2 && $(objects "${bucket}" | grep -c '^monthly/') -eq 1 ]] || fail "wrong dumps: $(objects "${bucket}")"
  ok "the second night adds a daily dump and only the new files"

  local refused
  for refused in files monthly; do
    if job_container upload - "${dir}" "${data}" --env "BACKUP_BUCKET=no-${refused}" --env "CLOUDSDK_API_ENDPOINT_OVERRIDES_STORAGE=http://no-${refused}:8080/" > "${dir}.log" 2>&1; then
      fail "the job succeeded although nothing could be saved in ${refused}/"
    fi
    grep -q "^stored files: 4 on disk, 4 new" "${dir}.log" || fail "unexpected: $(tail -5 "${dir}.log")"
    if objects "no-${refused}" | grep "^${refused}/"; then fail "the bucket did not refuse ${refused}/"; fi
  done
  ok "a file or a monthly copy that cannot be uploaded fails the job"

  local latest; latest=$(objects "${bucket}" | grep '^daily/' | tail -1)
  docker exec "${id}-fake" wget -qO- "http://localhost:4443/storage/v1/b/${bucket}/o/${latest/\//%2F}?alt=media" > "${work}/restore.dump"
  # With the options the guide gives.
  local options; options=$(sed -n 's/.* pg_restore --dbname=[a-z_]* \(.*\) < .*/\1/p' "${repo}/docs/cedar-backups.md" | sort -u)
  [[ -n "${options}" && $(wc -l <<<"${options}") -eq 1 ]] || fail "docs/cedar-backups.md restores with different options: ${options}"
  # shellcheck disable=SC2086
  docker exec --interactive "${id}-db" pg_restore --username=postgres --dbname=restored ${options} < "${work}/restore.dump"
  local counts="SELECT table_schema, table_name, query_to_xml(format('SELECT count(*) FROM %I.%I', table_schema, table_name), false, true, '') FROM information_schema.tables WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('pg_catalog', 'information_schema') ORDER BY 1, 2"
  diff <(sql cedar --command="${counts}") <(sql restored --command="${counts}") || fail "restored row counts differ"
  [[ $(sql restored --command="SELECT count(*) FROM pg_tables WHERE tableowner <> 'gpo' AND schemaname IN ('public', 'address_register')") == 0 ]] || fail "Cedar's user does not own a restored table"
  sql restored --command='SET ROLE gpo' --command="INSERT INTO payment (donor) VALUES ('after the restore')"
  sql restored --command='SELECT uri FROM artifact' | sort > "${work}/named"
  while read -r uri; do
    [[ $(docker exec "${id}-fake" wget -qO- "http://localhost:4443/storage/v1/b/${bucket}/o/$(sed 's|/|%2F|g' <<<"files/${uri}")?alt=media" | sha256sum | cut -d' ' -f1) == "$(basename "${uri}" .pdf)" ]] || fail "${uri} is not in the bucket"
  done < "${work}/named"
  ok "the restored database matches, Cedar's user can write to it, and every file it names is in the bucket"
}

settings
failed_dumps & parts=($!)
address_load & parts+=($!)
files_and_restore & parts+=($!)
for part in "${parts[@]}"; do wait "${part}" || touch "${work}/failed"; done
if docker logs "${id}-bucket" 2>&1 | grep REFUSED; then fail "the job used a permission its account does not have"; fi
[[ ! -e "${work}/failed" ]] || exit 1
ok "the job only created and listed objects"
