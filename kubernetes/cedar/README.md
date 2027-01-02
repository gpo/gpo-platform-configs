# Cedar

Cedar, the Tax Receipts & Contributions tool, from `gpo/cedar` (`apps/cedar/`). One StatefulSet pod runs the `api` and `web` containers; PostgreSQL is a CNPG cluster; receipt PDFs and uploaded payment documents live on the pod's PVC. A nightly job backs up both ([docs/cedar-backups.md](../../docs/cedar-backups.md)). `gpo/cedar` CI builds and pushes the images with the `staging` tag on every merge to `main`, then deletes the pod; the new pod pulls `staging` and its `migrate` init container applies pending Prisma migrations before the api starts. The app's own deploy notes are `apps/cedar/DEPLOY.md` in `gpo/cedar`.

`templates/` renders to `stage/` and `prod/`, which differ only in their settings: the project, hostname, gateway listener, bucket, and disk size from `tf/app/<env>`, the image tag in `<env>/images.env`, and `<env>/configmap.yaml`. Stage runs the `staging` tag; prod runs a promoted commit ([docs/promoting-images.md](../../docs/promoting-images.md)).

Every command below targets stage, except where it says otherwise. Set up access once:

```sh
gcloud container clusters get-credentials gpo-stage --zone=northamerica-northeast2-a --project=gpo-eng-stage
gcloud auth configure-docker northamerica-northeast2-docker.pkg.dev
```

## Ship a new version by hand

CI does this on every merge; by hand, from the root of a `gpo/cedar` checkout at the commit to ship. `--platform=linux/amd64` matters on Apple Silicon: an arm64 image fails on the GKE nodes.

```sh
REGISTRY=northamerica-northeast2-docker.pkg.dev/gpo-eng-stage/gpo
SHA=$(git rev-parse --short HEAD)
for target in api api-tools web; do
  docker buildx build --platform=linux/amd64 --file=apps/cedar/Dockerfile --target="${target}" \
    --build-arg="GIT_SHA=${SHA}" \
    --tag="${REGISTRY}/cedar-${target}:staging" --tag="${REGISTRY}/cedar-${target}:${SHA}" --push .
done
```

Restart the app so the pod pulls the new `staging` images; the `migrate` init container applies migrations first:

```sh
kubectl --namespace=cedar delete pod cedar-app-0
kubectl --namespace=cedar rollout status statefulset/cedar-app
curl https://cedar.gpotoolsstage.ca/version.json  # sha must equal ${SHA}
```

If the pod is stuck in `Init`, the migration failed: `kubectl --namespace=cedar logs cedar-app-0 --container=migrate`.

## Load the mock data

`oneoff/seed-fixtures-job.yaml` runs `prisma/seed.ts` (ridings, periods, limits, the `@gpo.test` users) and `prisma/seed-fixtures.ts` (mock contributors, contributions, and issued receipts). Both are idempotent, and `seed.ts` leaves existing users' passwords alone. Stage only: never apply it to prod.

The fixtures write receipt PDFs to the app's ReadWriteOnce PVC, so the app is scaled down while the Job runs:

```sh
kubectl --namespace=cedar scale statefulset/cedar-app --replicas=0
kubectl --namespace=cedar delete job cedar-seed-fixtures --ignore-not-found
kubectl --namespace=cedar apply --filename=kubernetes/cedar/oneoff/seed-fixtures-job.yaml
kubectl --namespace=cedar wait --for=condition=complete job/cedar-seed-fixtures --timeout=10m
kubectl --namespace=cedar logs job/cedar-seed-fixtures
kubectl --namespace=cedar scale statefulset/cedar-app --replicas=1
```

If the Job fails, read its logs before re-running; the app stays down until the last command runs.

## Create the first administrator

Cedar has no sign-up, so a new environment needs one administrator before anyone can sign in. Run this in your own terminal, not through an AI session: it asks for a password.

```sh
kubernetes/cedar/oneoff/first-admin.sh gke_gpo-eng-prod_northamerica-northeast2-a_gpo-prod
```

It asks for an email, a name, and the password twice. The password goes into a temporary Secret, which the script deletes when it ends. The Job refuses if an active system administrator exists, so running it twice changes nothing. The administrator adds everyone else under **Admin > Users**.

If the password turns out to be wrong and nobody else can sign in, deactivate the account and run the script again with the same email, which sets the new password and reactivates it:

```sh
kubectl --context=gke_gpo-eng-prod_northamerica-northeast2-a_gpo-prod --namespace=cedar exec --stdin cedar-1 --container=postgres -- \
  psql --dbname=cedar --set=ON_ERROR_STOP=1 <<'SQL'
UPDATE app_user SET active = false WHERE email = 'you@example.org';
SQL
```

If the script was interrupted or lost its connection, the Secret with the password may still be there. This deletes it, and says so either way:

```sh
kubectl --context=gke_gpo-eng-prod_northamerica-northeast2-a_gpo-prod --namespace=cedar delete secret cedar-first-admin
```

`NotFound` means it was already gone.

## Real email

Production sends through Resend when all three of these are true. Until then, Cedar marks each email as sent and each receipt as delivered, and sends nothing.

| What | Where |
|---|---|
| The `cedar-email` secret has a value | Google Secret Manager, project `gpo-eng-prod`; `prod/email.yaml` copies it into the cluster |
| Cedar has restarted since | It reads the settings only when it starts |
| **Send real email** is on | Cedar, **Admin > Emails** |

To stop sending, turn that switch off. Cedar looks at it every 15 seconds, and finishes the emails it has already picked up, at most 50.

To add or replace the key, run this in your own terminal, not through an AI session. It asks for the sender, the API key, and the webhook's signing secret:

```sh
kubernetes/cedar/oneoff/email-secret.sh
```

Then copy the new value into the cluster. The second command should print a time in the last minute, in UTC, and `SecretSynced`:

```sh
CONTEXT=gke_gpo-eng-prod_northamerica-northeast2-a_gpo-prod
kubectl --context="${CONTEXT}" --namespace=cedar annotate externalsecret cedar-email force-sync="$(date +%s)" --overwrite
kubectl --context="${CONTEXT}" --namespace=cedar get externalsecret cedar-email --output=jsonpath='{.status.refreshTime} {.status.conditions[0].reason}{"\n"}'
```

Restart Cedar so that it reads the new value, but not during an import or while a batch of receipts is being issued:

```sh
kubectl --context="${CONTEXT}" --namespace=cedar rollout restart statefulset/cedar-app
kubectl --context="${CONTEXT}" --namespace=cedar rollout status statefulset/cedar-app --timeout=5m
```

## Grow the disk for stored files

`receipts_disk_size` in `tf/app/<env>/outputs.tf` sets the size when an environment is created. Kubernetes refuses to change it on an existing StatefulSet, so leave it alone and grow the live disk instead. A disk can grow but not shrink.

1. Check that the storage class lets a disk grow. This should print `true`:

   ```sh
   CONTEXT=gke_gpo-eng-prod_northamerica-northeast2-a_gpo-prod
   kubectl --context="${CONTEXT}" get storageclass standard --output=jsonpath='{.allowVolumeExpansion}{"\n"}'
   ```

2. Ask for the new full size. Cedar keeps running:

   ```sh
   kubectl --context="${CONTEXT}" --namespace=cedar patch pvc receipts-cedar-app-0 --patch='{"spec":{"resources":{"requests":{"storage":"50Gi"}}}}'
   ```

3. Check again after a few minutes. Cedar should see the new size:

   ```sh
   kubectl --context="${CONTEXT}" --namespace=cedar exec cedar-app-0 --container=api -- df -h /data
   ```

If the disk is ever lost, its replacement starts at `receipts_disk_size` again. Grow it before you copy the files back.

## Tests

Neither needs credentials or a cluster. CI does not run them; run them after changing the templates, `scripts/genk8s.sh`, or the backup scripts.

```sh
kubernetes/cedar/tests/render.sh   # both environments render from the same templates; needs yq
kubernetes/cedar/tests/backup.sh   # backup and restore, on local Docker, in under two minutes
```
