#!/bin/bash
# Lists the records whose stored file is not on Cedar's disk, or is cut off.
# Read-only: its temporary tables end with the session.
# Usage: missing-files.sh <kubectl context>
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <kubectl context>" >&2
  exit 2
fi
context=$1
k() { kubectl --context="${context}" --namespace=cedar "$@"; }

present=$(k exec cedar-app-0 --container=api -- sh -c 'if [ -d /data/artifacts ]; then find /data/artifacts -type f -printf "%P\t%s\n"; fi')
{
  echo 'CREATE TEMP TABLE present (uri text, bytes bigint);'
  echo '\copy present FROM STDIN'
  if [[ -n "${present}" ]]; then printf '%s\n' "${present}"; fi
  echo '\.'
  # Follows every foreign key to the file table, so a new kind of record is
  # included without a change here.
  cat <<'SQL'
CREATE TEMP TABLE missing (stored_at timestamp, kind text, record_table text, record text, file text);
DO $$
DECLARE link record;
BEGIN
  FOR link IN
    SELECT c.conrelid::regclass AS record_table, a.attname AS file_column
    FROM pg_constraint c JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
    WHERE c.contype = 'f' AND c.confrelid = 'artifact'::regclass
  LOOP
    EXECUTE format(
      $q$INSERT INTO missing
         SELECT f."createdAt", f.kind, %L,
           coalesce(to_jsonb(r) ->> 'receiptNumber', 'payment ' || (to_jsonb(r) ->> 'paymentId'), r.id::text), f.uri
         FROM artifact f JOIN %s r ON r.%I = f.id
         WHERE NOT EXISTS (SELECT 1 FROM present p WHERE p.uri = f.uri AND p.bytes = coalesce(f."byteSize", p.bytes))$q$,
      link.record_table, link.record_table, link.file_column);
  END LOOP;
END $$;
SELECT * FROM missing ORDER BY stored_at, record;
SQL
} | k exec --stdin cedar-1 --container=postgres -- psql --dbname=cedar --no-psqlrc --quiet --set=ON_ERROR_STOP=1
