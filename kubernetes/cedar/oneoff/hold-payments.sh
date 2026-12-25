#!/bin/bash
# Marks payments as not reviewed, so that Cedar refuses to issue a receipt for
# them: every payment of the listed contributors with money not yet receipted.
# The same as Remove review in Cedar, for many at once. Safe to run again.
# Changes nothing while a receipt in cancel-again.txt, beside the file, is valid:
# its payment counts as receipted, but Cedar would let someone reissue it.
# Usage: hold-payments.sh <kubectl context> <file with one contributor id a line>
set -euo pipefail

if [[ $# -ne 2 || ! -f "$2" ]]; then
  echo "usage: $0 <kubectl context> <file with one contributor id a line>" >&2
  exit 2
fi
context=$1
cancel_again=$(dirname "$2")/cancel-again.txt
if [[ ! -f "${cancel_again}" ]]; then
  echo "${cancel_again} is missing. If no receipt was cancelled since the dump, make it empty." >&2
  exit 1
fi
if grep --quiet --invert-match --extended-regexp '^[0-9]+$' "$2"; then
  echo "$2 must hold one contributor id a line, and nothing else. Nothing was changed." >&2
  exit 1
fi

{
  echo 'CREATE TEMP TABLE listed ("contributorId" text);'
  echo '\copy listed FROM STDIN'
  awk 1 "$2" # ends the last line if the file does not
  echo '\.'
  echo 'CREATE TEMP TABLE cancel_again ("receiptNumber" text);'
  echo '\copy cancel_again FROM STDIN'
  awk 1 "${cancel_again}"
  echo '\.'
  cat <<'SQL'
DO $$
DECLARE missing text; valid text;
BEGIN
  SELECT string_agg("receiptNumber", ', ' ORDER BY "receiptNumber") INTO missing
  FROM cancel_again WHERE NOT EXISTS (SELECT 1 FROM receipt WHERE receipt."receiptNumber" = cancel_again."receiptNumber");
  IF missing IS NOT NULL THEN RAISE 'cancel-again.txt has numbers that Cedar does not have, nothing was changed: %', missing; END IF;
  SELECT string_agg("receiptNumber", ', ' ORDER BY "receiptNumber") INTO valid
  FROM receipt JOIN cancel_again USING ("receiptNumber") WHERE status <> 'CANCELLED';
  IF valid IS NOT NULL THEN RAISE 'cancel these receipts first, nothing was changed: %', valid; END IF;
END $$;

CREATE TEMP TABLE held AS
SELECT DISTINCT p.id, p."reviewedAt", p."reviewedByUserId"
FROM listed
JOIN contact c USING ("contributorId")
JOIN contribution b ON b."contactId" = c.id AND b.status = 'ACTIVE'
JOIN payment p ON p.id = b."paymentId"
WHERE b."amountCents" - b."nonDeductibleCents" > (
  SELECT coalesce(sum(a."amountCents"), 0)
  FROM receipt_allocation a JOIN receipt r ON r.id = a."receiptId"
  WHERE a."contributionId" = b.id AND r.status IN ('ISSUED', 'LOST'));

UPDATE payment SET "reviewedAt" = NULL, "reviewedByUserId" = NULL, "updatedAt" = now()
FROM held WHERE held.id = payment.id AND payment."reviewedAt" IS NOT NULL;

INSERT INTO change_log_entry (id, "subjectType", "subjectId", reason, before, after, "correlationId")
SELECT gen_random_uuid(), 'Payment', id, 'held after a restore: a receipt may already have been issued',
  jsonb_build_object('reviewedAt', "reviewedAt", 'reviewedByUserId', "reviewedByUserId"),
  '{"reviewedAt": null, "reviewedByUserId": null}', 'hold-' || now()
FROM held WHERE "reviewedAt" IS NOT NULL;

-- The work queue item Cedar opens for a payment that is not reviewed.
INSERT INTO work_item (id, kind, "subjectType", "subjectId", "contactId", "ruleRef")
SELECT 'review-' || b.id, 'VALIDATION', 'Contribution', b.id, b."contactId", 'REVIEW'
FROM held JOIN contribution b ON b."paymentId" = held.id AND b.status = 'ACTIVE'
ON CONFLICT (id) DO UPDATE SET status = 'OPEN', "resolutionNote" = NULL, "closedAt" = NULL;

SELECT count(*) AS payments_held FROM held;
SELECT DISTINCT "contributorId" AS contributor_not_in_cedar
FROM listed WHERE NOT EXISTS (SELECT 1 FROM contact c WHERE c."contributorId" = listed."contributorId") ORDER BY 1;
SQL
} | kubectl --context="${context}" --namespace=cedar exec --stdin cedar-1 --container=postgres -- \
  psql --dbname=cedar --no-psqlrc --quiet --single-transaction --set=ON_ERROR_STOP=1
