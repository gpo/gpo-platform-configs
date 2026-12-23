# Cedar

Cedar, the Tax Receipts & Contributions tool, from `gpo/cedar` (`apps/cedar/`). One StatefulSet pod runs the `api`, `web`, and `sweep-worker` containers; PostgreSQL is a CNPG cluster; receipt PDFs live on the pod's PVC. `gpo/cedar` CI builds and pushes the images with the `staging` tag on every merge to `main`, then deletes the pod; the new pod pulls `staging` and its `migrate` init container applies pending Prisma migrations before the API and worker start. The app's own deploy notes are `apps/cedar/DEPLOY.md` in `gpo/cedar`.

Every command below targets stage. Set up access once:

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
curl https://cedar.gpotoolsstage.ca/api/version   # gitSha must equal ${SHA}
curl https://cedar.gpotoolsstage.ca/version.json  # same, for the SPA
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

## Sweep worker (stage)

The `sweep-worker` container shares Cedar's one-replica pod and API image. After
migrations finish, it checks queue compatibility, then starts
`node dist/sweeps/worker.js`. It uses the API's database Secret and reads Qomon
settings from the database. CI restarts it with the API and web containers.

Scheduling is disabled by default in `stage/configmap.yaml`. To enable it, set
`SWEEP_SCHEDULE_ENABLED: 'true'`; the supplied cron and timezone are `0 2 * * *`
and `America/Toronto`. Use sandbox Qomon settings on stage, and restart
`cedar-app-0` after changing the ConfigMap.

Readiness checks database and queue availability every 30 seconds, not sweep
progress. A worker startup or readiness failure makes the whole pod unready,
affecting API/web traffic; compatibility failures appear in worker logs.

Deploy the Cedar image with the 25-second worker drain timeout before this
configuration. Shutdown uses Kubernetes' default 30-second grace period.
Interrupted sweeps require manual reconciliation; there are no automatic retries
or recovery. Prefer restarting between active sweeps.

Verify rollout and look for `Sweep worker ready`:

```sh
kubectl --namespace=cedar rollout status statefulset/cedar-app --timeout=10m
kubectl --namespace=cedar logs cedar-app-0 --container=sweep-worker
```
