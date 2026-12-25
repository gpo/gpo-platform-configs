#!/bin/bash
# Creates Cedar's first administrator. Asks for the password without showing it,
# and leaves no copy behind. Usage: first-admin.sh <kubectl context>
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <kubectl context>" >&2
  exit 2
fi
k() { kubectl --context="${context}" --namespace=cedar "$@"; }
context=$1
manifest="$(dirname "$0")/first-admin-job.yaml"

read -r -p 'Email: ' email
read -r -p 'Name: ' name
IFS= read -r -s -p 'Password (12 characters or more): ' password; echo
IFS= read -r -s -p 'Password again: ' again; echo

if [[ "${password}" != "${again}" ]]; then echo 'The passwords differ. Nothing was changed.' >&2; exit 1; fi
if [[ ${#password} -lt 12 ]]; then echo 'The password is shorter than 12 characters. Nothing was changed.' >&2; exit 1; fi
if [[ "${password}" =~ ^[[:space:]] || "${password}" =~ [[:space:]]$ ]]; then
  echo 'The password starts or ends with a space. Nothing was changed.' >&2; exit 1
fi

# The image the app's own migrations ran with, so the code matches the database.
image=$(k get statefulset cedar-app \
  --output=jsonpath='{.spec.template.spec.initContainers[?(@.name=="migrate")].image}')

trap 'k delete secret cedar-first-admin --ignore-not-found' EXIT
k delete job cedar-first-admin --ignore-not-found
k delete secret cedar-first-admin --ignore-not-found
# printf is part of the shell, so the password is never a command's argument.
printf '%s' "${password}" | k create secret generic cedar-first-admin \
  --from-literal=email="${email}" --from-literal=name="${name}" --from-file=password=/dev/stdin
unset password again

kubectl set image --local --filename="${manifest}" "first-admin=${image}" --output=yaml | k create --filename=-
for _ in $(seq 150); do
  state=$(k get job cedar-first-admin --output=jsonpath='{.status.succeeded}/{.status.failed}')
  if [[ "${state}" != "/" ]]; then break; fi
  sleep 2
done
k logs job/cedar-first-admin
[[ "${state}" == "1/" ]]
