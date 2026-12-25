#!/bin/bash
# After a restore, finds what Cedar did after the dump, by comparing the
# databases "cedar" (restored) and "cedar_damaged". Changes neither.
# Usage: compare-restored.sh <kubectl context> <output folder>
set -euo pipefail
export LC_ALL=C

if [[ $# -ne 2 || ! -d "$2" ]]; then
  echo "usage: $0 <kubectl context> <output folder>" >&2
  exit 2
fi
context=$1
out=$2
sql() {
  local database=$1; shift
  kubectl --context="${context}" --namespace=cedar exec --stdin cedar-1 --container=postgres -- \
    psql --dbname="${database}" --no-psqlrc --quiet --set=ON_ERROR_STOP=1 "$@"
}

tab=$'\t'

# The highest number in use, in case the counter itself is damaged. CiviCRM's
# receipts count: Cedar's numbers follow its last one.
counters() { # <database> <label>
  sql "$1" --tuples-only --no-align > "${out}/$1-counters.txt" <<'SQL'
SELECT greatest(
    (SELECT max(counter) FROM receipt_sequence WHERE prefix = 'GPO-'),
    (SELECT max(substring("receiptNumber" FROM '\d+$')::bigint) FROM receipt WHERE "numberSource" <> 'FOREIGN'),
    0),
  greatest((SELECT last_value FROM contact_contributor_id_seq), (SELECT max("contributorId"::bigint) FROM contact));
SQL
  IFS='|' read -r receipt contributor < "${out}/$1-counters.txt"
  printf '%-21s %-14s %s\n' "$2" "${receipt}" "${contributor}"
}

finished=
trap '[[ -n "${finished}" ]] || echo "THE COMPARISON DID NOT FINISH: the reason is above" >&2' EXIT

printf '%-21s %-14s %s\n' '' 'last receipt' 'last contributor'
counters cedar 'restored database'
restored_receipt=${receipt}
counters cedar_damaged 'damaged database'
damaged_receipt=${receipt}

since=$(sql cedar --tuples-only --no-align --command="SELECT coalesce(max(at) - interval '1 day', '-infinity') FROM change_log_entry")

for database in cedar cedar_damaged; do
  # Without CiviCRM's receipts, except those whose status changed in Cedar.
  # Contributions by date and amount: their ids change when CiviCRM's history is
  # imported again.
  sql "${database}" --csv > "${out}/${database}-receipts.csv" <<'SQL'
SELECT r."receiptNumber" AS receipt, r.status, r."deliveredAt" IS NOT NULL AS delivered,
  r."contactNameSnapshot" AS contributor, c."contributorId" AS contributor_id, sum(a."amountCents") AS cents,
  string_agg((b."acceptedAt" AT TIME ZONE 'UTC' AT TIME ZONE 'America/Toronto')::date || ' ' || a."amountCents", ', '
    ORDER BY b."acceptedAt", a."amountCents") AS contributions
FROM receipt r
JOIN contact c ON c.id = r."contactId"
LEFT JOIN receipt_allocation a ON a."receiptId" = r.id
LEFT JOIN contribution b ON b.id = a."contributionId"
WHERE r."numberSource" <> 'LEGACY'
  OR r.id IN (SELECT "subjectId" FROM change_log_entry WHERE "subjectType" = 'Receipt' AND before ? 'status')
GROUP BY r.id, c.id
ORDER BY 1;
SQL

  # Everyone who may hold a receipt: its contributor, and whoever the same
  # payment was recorded under before it was moved or two contributors merged.
  # Cedar never marks a receipt issued outside it as delivered, but its
  # contributor has it.
  sql "${database}" --tuples-only --no-align --field-separator="${tab}" > "${out}/${database}-holders.txt" <<'SQL'
SELECT c."contributorId", r."receiptNumber", r."deliveredAt" IS NOT NULL OR r."numberSource" = 'FOREIGN',
  r."numberSource" = 'LEGACY'
FROM (
  SELECT id AS receipt, "contactId" AS contact FROM receipt
  UNION
  SELECT a."receiptId", other."contactId"
  FROM receipt_allocation a
  JOIN contribution b ON b.id = a."contributionId"
  JOIN contribution other ON other."paymentId" = b."paymentId"
) holder
JOIN receipt r ON r.id = holder.receipt
JOIN contact c ON c.id = holder.contact;
SQL

  sql "${database}" --tuples-only --no-align --field-separator="${tab}" > "${out}/${database}-statuses.txt" <<'SQL'
SELECT "receiptNumber", status, "numberSource" = 'LEGACY' AND id IN (
  SELECT "subjectId" FROM change_log_entry WHERE "subjectType" = 'Receipt' AND before ? 'status')
FROM receipt;
SQL

  # Leaves out CiviCRM's import, and what issuing and sending a receipt write:
  # the receipts are compared on their own.
  sql "${database}" --csv --set=since="${since}" > "${out}/${database}-changes.csv" <<'SQL'
SELECT at, "subjectType", "subjectId", reason, before, after
FROM change_log_entry
WHERE at > :'since'
  AND reason NOT IN (
    SELECT reason FROM change_log_entry WHERE "subjectType" = 'Receipt' AND after ->> 'numberSource' = 'LEGACY')
  AND "subjectType" <> 'ReceiptAllocation'
  AND NOT ("subjectType" = 'AddressSnapshot' AND after ->> 'source' IN ('issuance', 'reissue', 'correction', 'foreign-receipt'))
  AND NOT ("subjectType" = 'Receipt'
    AND coalesce(after, '{}') ?| ARRAY['receiptNumber', 'pdfArtifactId', 'deliveryChannel', 'deliveredAt'])
ORDER BY at, id;
SQL
done

for database in cedar cedar_damaged; do sort "${out}/${database}-receipts.csv" > "${out}/${database}-receipts.sorted"; done
{
  echo "  $(head -1 "${out}/cedar-receipts.csv")"
  # Sorted by receipt number, which puts a receipt's two lines together.
  {
    comm -23 "${out}/cedar-receipts.sorted" "${out}/cedar_damaged-receipts.sorted" | sed 's/^/< /'
    comm -13 "${out}/cedar-receipts.sorted" "${out}/cedar_damaged-receipts.sorted" | sed 's/^/> /'
  } | sort --field-separator=, --key=1.3,1 --key=1.1,1.1
} > "${out}/differences.txt"
{
  echo "  $(head -1 "${out}/cedar-changes.csv")"
  # diff exits with 1 when the files differ.
  diff "${out}/cedar-changes.csv" "${out}/cedar_damaged-changes.csv" || [[ $? -eq 1 ]]
} > "${out}/changes.txt"

# Cancelled in the damaged database, but valid in the restored one, or valid once
# CiviCRM's history is imported into it.
awk -F'\t' 'FILENAME == ARGV[1] { restored[$1] = $2; next }
  $2 == "CANCELLED" && (($1 in restored) ? restored[$1] != "CANCELLED" : $3 == "t") { print $1 }' \
  "${out}/cedar-statuses.txt" "${out}/cedar_damaged-statuses.txt" | sort > "${out}/cancel-again.txt"

# Whoever may hold a receipt the restored database lacks. Also the holders of the
# receipts to cancel again: their money can be receipted once those are cancelled,
# but it may have been refunded.
awk -F'\t' -v OFS='\t' '
  FILENAME == ARGV[1] { again[$1]; next }
  FILENAME == ARGV[2] { restored[$2]; next }
  $2 in again { print $1, "t"; next }
  !($2 in restored) && $4 == "f" { print $1, $3 }' \
  "${out}/cancel-again.txt" "${out}/cedar-holders.txt" "${out}/cedar_damaged-holders.txt" > "${out}/lost-holders.txt"
cut -f1 "${out}/lost-holders.txt" | sort -u > "${out}/held.txt"
awk -F'\t' '$2 == "t" { print $1 }' "${out}/lost-holders.txt" | sort -u > "${out}/held-sent.txt"

# A number that was given out but has no receipt, not even in the damaged database.
sql cedar_damaged --tuples-only --no-align --set=first="${restored_receipt}" --set=last="${damaged_receipt}" > "${out}/unknown-numbers.txt" <<'SQL'
SELECT 'GPO-' || lpad(n::text, 8, '0')
FROM generate_series(
  greatest(:first, (SELECT max(substring("receiptNumber" FROM '\d+$')::bigint) FROM receipt WHERE "numberSource" = 'LEGACY')) + 1,
  :last) AS n
WHERE NOT EXISTS (SELECT 1 FROM receipt WHERE "receiptNumber" = 'GPO-' || lpad(n::text, 8, '0'));
SQL

lines() { echo $(($(grep -c "$1" "$2" || true))); }
cat <<EOT

differences.txt       $(lines '^[<>]' "${out}/differences.txt") lines: receipts that differ
unknown-numbers.txt   $(lines . "${out}/unknown-numbers.txt") receipt numbers with no receipt
cancel-again.txt      $(lines . "${out}/cancel-again.txt") receipts cancelled since the dump, and valid again
changes.txt           $(lines '^[<>]' "${out}/changes.txt") lines: everything else that changed
held.txt              $(lines . "${out}/held.txt") contributors whose payments to hold in step 11
held-sent.txt         $(lines . "${out}/held-sent.txt") of them, without those whose lost receipts Cedar had not sent
EOT
finished=yes
