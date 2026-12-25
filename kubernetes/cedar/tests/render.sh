#!/bin/bash
# Renders Cedar for stage and prod with the real genk8s and made-up Terraform
# outputs (render.json), so it needs no credentials. Usage: tests/render.sh [out-dir]
set -euo pipefail

cedar=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "${cedar}/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
sha=0123456789abcdef0123456789abcdef01234567

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "${work}/bin" "${work}/scripts" "${work}/tf/app/stage" "${work}/tf/app/prod" "${work}/kubernetes/cedar"
cp "${repo}/scripts/genk8s.sh" "${work}/scripts/"
cp -R "${cedar}/templates" "${cedar}/stage" "${work}/kubernetes/cedar/"
# Sorted, as the real command prints them: the order is part of genk8s's hash.
cat > "${work}/bin/tofu" <<TOFU
#!/bin/bash
jq --sort-keys '{cedar: {value: .["'"\$(basename "\$PWD")"'"]}}' "${cedar}/tests/render.json"
TOFU
chmod +x "${work}/bin/tofu"
render() { (cd "${work}/kubernetes/cedar" && PATH="${work}/bin:${PATH}" ../../scripts/genk8s.sh); }

# An environment with no pinned image must not render a StatefulSet.
if output=$(render 2>&1); then fail "prod rendered without an image tag"; fi
grep -q 'CEDAR_IMAGE_TAG} is not set for prod' <<<"${output}" || fail "unexpected error: ${output}"
[[ ! -e "${work}/kubernetes/cedar/prod/statefulset.yaml" ]] || fail "wrote prod/statefulset.yaml without an image tag"
echo "ok: refuses to render without an image tag"

mkdir -p "${work}/kubernetes/cedar/prod"
echo "CEDAR_IMAGE_TAG=${sha}" > "${work}/kubernetes/cedar/prod/images.env"
render > /dev/null

diff -r "${cedar}/stage" "${work}/kubernetes/cedar/stage" || fail "stage/ is not what the templates render"
echo "ok: the committed stage files match the templates"

# Replacing prod's settings with stage's must give stage's files exactly.
for file in "${work}"/kubernetes/cedar/prod/*.yaml; do
  name=$(basename "${file}")
  sed -e 's/gpo-eng-prod/gpo-eng-stage/g' -e 's/gpo-cedar-backups-prod/gpo-cedar-backups-stage/' \
    -e 's/cedar\.gpotools\.ca/cedar.gpotoolsstage.ca/' -e 's/storage: 50Gi/storage: 8Gi/' -e 's/sectionName: tls$/sectionName: tls-tools/' \
    -e "s/:${sha}\$/:staging/" "${file}" | grep -v '^# genk8s:hash=' > "${work}/prod-as-stage"
  grep -v '^# genk8s:hash=' "${cedar}/stage/${name}" | diff - "${work}/prod-as-stage" \
    || fail "prod/${name} differs from stage by more than its settings"
done
echo "ok: prod differs from stage only in project, hostname, gateway listener, bucket, disk size, and image tag"

# The gateway ignores a route that names a listener it does not have.
for environ in stage prod; do
  listener=$(yq '.spec.parentRefs[0].sectionName' "${work}/kubernetes/cedar/${environ}/httproute.yaml")
  serves=$(listener="${listener}" yq '.spec.listeners[] | select(.name == strenv(listener)) | .hostname' "${repo}/kubernetes/gateway/${environ}/gateway.yaml")
  host=$(yq '.spec.hostnames[0]' "${work}/kubernetes/cedar/${environ}/httproute.yaml")
  [[ -n "${serves}" && "*.${host#*.}" == "${serves}" ]] || fail "${environ}: the gateway has no listener ${listener} for ${host}"
done
echo "ok: each environment's gateway has the listener the route names"

if grep -rn ':staging' "${work}"/kubernetes/cedar/prod/*.yaml; then fail "prod uses a :staging image"; fi
[[ $(grep -c "image: .*/cedar-.*:${sha}\$" "${work}/kubernetes/cedar/prod/statefulset.yaml") -eq \
   $(grep -c 'image: .*/cedar-' "${work}/kubernetes/cedar/prod/statefulset.yaml") ]] || fail "a prod image is not pinned"
echo "ok: every prod image is pinned to the promoted commit"

if [[ -n "${1:-}" ]]; then mkdir -p "$1" && cp -R "${work}/kubernetes/cedar/stage" "${work}/kubernetes/cedar/prod" "$1/"; fi
