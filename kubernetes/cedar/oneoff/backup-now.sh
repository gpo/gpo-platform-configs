#!/bin/bash
# Runs the nightly backup now, and waits until it finishes or fails.
# Usage: backup-now.sh <kubectl context>
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <kubectl context>" >&2
  exit 2
fi
context=$1
job=cedar-backup-manual
k() { kubectl --context="${context}" --namespace=cedar "$@"; }

finished=
trap '[[ -n "${finished}" ]] || echo "THE BACKUP FAILED" >&2' EXIT
trap 'finished=yes; echo "stopped waiting: if the backup had started, it is still running, and may still fail" >&2; exit 130' INT TERM

k delete job "${job}" --ignore-not-found --cascade=foreground
k create job --from=cronjob/cedar-backup "${job}"
echo 'waiting for it to finish (at most 2 hours)'
# Read from the job, not its pods: it tries a failed pod once more. It ends
# itself after 2 hours.
state=
for _ in $(seq 1500); do
  state=" $(k get job "${job}" --output=jsonpath='{.status.conditions[?(@.status=="True")].type}' || true) "
  if [[ "${state}" == *' Complete '* || "${state}" == *' Failed '* ]]; then break; fi
  sleep 5
done
complete=
if [[ "${state}" == *' Complete '* ]]; then complete=yes; fi

if [[ -z "${complete}" ]]; then k describe job "${job}" || true; fi
# One "Copying file" line for each new receipt would bury the reason for a failure.
k logs --selector="batch.kubernetes.io/job-name=${job}" --all-containers --prefix --tail=-1 | grep -v 'Copying file' || true

if [[ -z "${complete}" ]]; then exit 1; fi
finished=yes
k delete job "${job}" || true
echo 'the backup finished'
