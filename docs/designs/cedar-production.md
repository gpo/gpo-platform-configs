# Cedar production environment

*   **Author:** Ian Edington
*   **Status:** Proposed
*   **Date:** 2026-12-15

## Overview

Cedar is GPO's tax-receipt web app. It ships as three images (`cedar-api`, `cedar-api-tools`, and `cedar-web`) backed by Postgres run by CloudNativePG (CNPG), and today it runs only on stage. This design stands Cedar up on the existing prod GKE cluster in `gpo-eng-prod`, deployed by ArgoCD from this repo, gpo/gpo-platform-configs. Prod deploys are stable by 2026-12-18; staff launch on 2027-01-02.

Prod runs only images that stage CI built and stage ran. Prod never rebuilds, and git records the cedar commit SHA prod runs, so every prod release links to one commit and one stage build, and rolls back by promoting the previous SHA.

### Glossary

*   **Stage CI:** the gpo/cedar workflow `.github/workflows/cedar-ci.yml`, which builds the three images on every merge to `main` and tags each with the full 40-character commit SHA and `:staging`.
*   **genk8s:** `scripts/genk8s.sh` in this repo. For each environment and each `kubernetes/<app>/templates/<name>.yaml.tmpl`, it reads the `<name>` key of the app's tofu output (`tofu output -json`, then `.<app>.value.<name>`) and of the app's sops file, turns each key into a variable, and renders the template with `envsubst`. It hashes those inputs and the template, and skips the render when the hash is unchanged.
*   **Promote:** copy a stage-built `:<sha>` image into the prod registry under the same tag and record that tag in git.
*   **Singletons:** `tf/infra/singletons/`, the Terraform stack for global resources such as the `gpo.ca` DNS zone. It has no stage tier.
*   **canopy:** another app in this repo, deployed only on stage.

## The Problem

Cedar has no production environment, and staff need one to issue tax receipts.

Stage is not a safe base to build prod from as it stands:

*   **Nothing in git says which image runs.** Stage CI pushes `:<sha>` and the mutable `:staging` tag, then deletes the stage pod so it pulls `:staging` again. The templates hardcode `:staging`.
*   **The database has no backups.** `kubernetes/cedar/resources/pg.yaml` runs one instance with no backup configuration.
*   **Stage CI can reach the cluster.** It authenticates to stage with GitHub OIDC and deletes pods; prod must not inherit that.

## Goals

*   **Stable prod deploys by 2026-12-18.** Stable means: a promote run and its PR put a new `:<sha>` on prod, `https://cedar.gpotools.ca/api/health` returns 200, a staff member logs in and issues a test receipt, and a rollback to the previous SHA does the same.
*   **Prod runs a stage-built image recorded in git** by its `:<sha>` tag, in `kubernetes/cedar/prod/images.env`.
*   **Promotion is one workflow run plus one PR.** Rollback is the same procedure with the previous SHA.
*   **No more than one day of data lost when the database or the disk is lost:** a nightly copy of both to a GCS bucket in Montreal (`northamerica-northeast1`), a different region from the Toronto cluster, and one dump restored on stage before launch. A lost day of entries is rebuilt from logs, sent emails, and Stripe; documents uploaded that day are asked for again.
*   **Nothing in gpo/cedar CI can write to prod.**
*   **Real email by 2027-01-02, lower priority than every goal above.** Prod sends through Resend. The 2026-12-18 go/no-go does not depend on it.

## Non-Goals

*   Serving receipt PDFs and uploaded documents from GCS. They stay on the `receipts` volume in both environments; the move is a backlog ticket (see Future Improvements).
*   Importing data from CiviCRM. Prod starts with an empty database; the team enters reference data through the admin screens.
*   WAL archiving and point-in-time recovery.
*   A database backup taken before each migration. Migrations stay compatible with the previous release instead.
*   A CI check that enforces expand/contract migrations. A PR-template checklist item covers it for launch.
*   CNPG high availability (more than one instance).
*   Monitoring and alerting beyond what exists today.
*   Immutable registry tags, and onboarding other apps to the promote workflow. The workflow is Cedar-only.
*   A mail catcher on stage. Stage keeps Cedar's outbox list (Admin, then Dev tools), which shows every email it would have sent.

## Open Questions

*   **Ridings import:** `POST /admin/ridings/import` and `ontario-ridings.json` are named from the gpo/cedar spike notes and have not been checked against the code.

## Technical Plan (Architecture)

### Release flow

```mermaid
flowchart LR
    M[merge to gpo/cedar main] --> CI[stage CI builds<br/>cedar-api, cedar-api-tools, cedar-web]
    CI --> SR[(stage registry<br/>:sha and :staging)]
    SR --> ST[stage pod<br/>:staging]
    SR -->|promote workflow<br/>crane copy :sha| PR[(prod registry<br/>gpo-eng-prod/gpo)]
    PR --> W[workflow opens PR<br/>updating images.env]
    W --> H[person runs genk8s,<br/>pushes, merges]
    H --> A[ArgoCD syncs prod]
```

Stage keeps its current flow: stage CI pushes each image as both `:<sha>` and `:staging`, then deletes the stage pod. Prod takes a different path:

1.  A person runs the promote workflow in this repo with a full cedar commit SHA. The input is required: stage CI pushes the three images one at a time and cancels runs in progress, so `:staging` can point at different commits across the three images.
2.  The workflow authenticates through GitHub OIDC to the prod promote service account `cedar-promote`. That account can read the stage registry and write the prod registry, and nothing else.
3.  It checks that all three `:<sha>` images exist in the stage registry, then copies each into the prod registry with `crane copy`. It refuses to overwrite a prod tag that already points at a different digest; a tag that already points at the same digest is left as is.
4.  It writes the SHA and the stage CI run link to `kubernetes/cedar/prod/images.env` on the branch `promote/cedar-<sha>` and opens a PR using `GITHUB_TOKEN`. The PR body tells the reviewer to run `scripts/genk8s.sh` and push the rendered manifests.
5.  A person renders, pushes, and merges. ArgoCD syncs on merge.

The workflow does not render. genk8s reads prod tofu outputs and sops, and the workflow would need read access to prod state and the sops key to run it. GitHub does not run `pull_request` workflows on a PR that `GITHUB_TOKEN` opened, so the PR's checks start when the person pushes the render.

Rollback runs the workflow with the previous SHA. It depends on neither registry having a cleanup policy; adding one later must keep every SHA prod has run.

Example `images.env`:

```sh
# promoted from https://github.com/gpo/cedar/actions/runs/<id>
CEDAR_IMAGE_TAG=3f2a9c1e5b7d4a6c8e0f2b4d6a8c0e2f4b6d8a0c
```

The templates build each image reference from `image_repository_uri`, the image name, and `CEDAR_IMAGE_TAG`. Stage's `images.env` sets `CEDAR_IMAGE_TAG=staging`.

### Manifests

*   The templates take `CEDAR_IMAGE_TAG` in place of the hardcoded `:staging` tag. Stage keeps tracking `:staging`.
*   genk8s reads `kubernetes/<app>/<env>/images.env` when it exists and adds its variables to every template's inputs before hashing, so a new tag changes the hash and forces a re-render. When an app has an `images.env`, genk8s fails the render if a template uses a variable that no input sets.
*   `ci-rbac.yaml` moves from `kubernetes/cedar/resources/` to `kubernetes/cedar/stage/`, so the role that lets stage CI delete pods never reaches prod.
*   The `cedar-migration` Job and `job.yaml.tmpl` are removed from both environments. The Job's spec is immutable, so a new image reference fails the sync, and it duplicates the `migrate` init container, which runs on every pod start.
*   Receipt PDFs and uploaded documents stay on the `receipts` volume from the StatefulSet's `volumeClaimTemplates`, in both environments: 20 GB in prod, 8 GB on stage. Prod starts small because a disk is billed by its full size and can grow later. Kubernetes refuses to change the size on an existing StatefulSet, so stage keeps the size it was created with.
*   The prod configmap sets `EMAIL_PROVIDER: 'dev'` and `EMAIL_LIVE_SENDING_ALLOWED: 'false'`, so Cedar sends nothing. The `cedar-email` Secret replaces both when it exists.
*   A prod ArgoCD Application points at `kubernetes/cedar/resources` and `kubernetes/cedar/prod`. canopy's Application moves out of the shared template into a stage-only file, because the template renders for both environments and canopy has no prod module.

### Secrets

Prod needs no secret from sops or Terraform for the 2026-12-18 milestone:

*   `cedar-app`, which holds `DATABASE_URL` under the key `uri`, is generated by CNPG.
*   `cedar-session` is generated in-cluster by the External Secrets `Password` generator in `kubernetes/cedar/resources/externalsecret.yaml`. It needs the External Secrets operator, which prod already runs.

For real email, prod gets a `cedar-email` Secret holding `RESEND_API_KEY`, `RESEND_WEBHOOK_SECRET`, `EMAIL_FROM`, and the two settings that allow sending. External Secrets builds it from a Google Secret Manager secret of the same name, which Terraform creates empty and a person fills in, so no credential is in this repository or in Terraform's state. The settings are in the Secret, not the configmap, because Cedar refuses to start with `EMAIL_PROVIDER: 'resend'` and no key. Without the webhook secret, Cedar rejects Resend's delivery and bounce events. The StatefulSet references the Secret with `optional: true`, so stage needs no copy.

TLS needs no change: the prod gateway's `wildcard-gpotools` certificate covers `*.gpotools.ca`.

### Email DNS

Prod mail is sent from `gpo.ca`. Resend's records (DKIM at `resend._domainkey.gpo.ca`, and SPF and MX on the `send.gpo.ca` subdomain) leave the root SPF record and the existing SendGrid and Help Scout DKIM records in `tf/infra/singletons/cloudflare_domains.tf` untouched.

### Terraform

*   **`tf/infra/prod`:** a GitHub OIDC pool from `tf/modules/infra/gcp/github_oidc`, which already restricts tokens to the `gpo` organization and `refs/heads/main`.
*   **`tf/modules/app/cedar`:** gains a flag that turns the stage CI resources in `ci.tf` on or off, off in prod. It also gains a backup bucket in `northamerica-northeast1`, a `backup_retention` variable that each environment sets, and the `cedar-backup` service account with a Workload Identity binding.
*   **`tf/app/prod`:** adds the cedar module, a `cedar` output, the promote service account, and DNS for `cedar.gpotools.ca`. The promote account's reader binding on the stage registry also goes here, through a provider aliased to `gpo-eng-stage`, so every piece of the promote identity is in one stack.

genk8s output keys under `cedar`, identical in shape for stage and prod:

| Template | Keys |
|---|---|
| `statefulset` | `image_repository_uri`, `hostname`, `receipts_disk_size` |
| `httproute` | `hostname`, `gateway_listener` |
| `serviceaccount` | `backup_service_account_email` |
| `backup` | `backup_bucket` |

### Database backups

A `CronJob` copies the database and the stored files to the backup bucket each night at 03:00 Toronto time; 02:00 does not exist on the night the clocks go forward. An init container running the Postgres image writes a `pg_dump` to an `emptyDir` and reads it back in full. A `google/cloud-sdk` container then uploads the dump, followed by the files the bucket does not have, authenticating through Workload Identity. Between runs it uses no resources, and it adds nothing to the Postgres pod. The job runs on Cedar's node, because the `receipts` disk attaches to one node at a time.

| Folder | Holds | Kept in prod | Why |
|---|---|---|---|
| `daily/` | One dump a night | 30 days | Undo a recent mistake or loss |
| `monthly/` | The month's first good dump | Six years | Contribution records are kept for six years |
| `files/` | One copy of each receipt and uploaded document | No expiry | Cedar never deletes a file, and any restored database can refer to all of them |

*   **The backup account can only add and list objects.** It cannot replace, read, or delete them, so a mistake in the job or a stolen credential cannot destroy earlier backups.
*   **The retention periods have no locked policy.** A lock cannot be undone, and would also block deleting a dump on purpose.
*   **A dump and a load of the Ontario addresses never overlap.** Both hold the same Postgres advisory lock. The dump waits up to 10 minutes for a load; a load refuses to start during a dump.
*   **One damaged file does not stop the backup.** File names are the SHA-256 of their contents. The job uploads the dump and every good file, then fails so the damaged file is noticed.

Restoring follows [docs/cedar-backups.md](../cedar-backups.md), with the GCP access of a project Owner and the operator's own cluster access. Before launch, an operator restores one stage dump into a scratch database and compares row counts.

### Risks and Mitigations

| Risk | Mitigation |
|---|---|
| The `receipts` volume is a zonal persistent disk with no snapshots. Losing it loses the files stored since the last nightly copy. | Accepted for launch. Receipts, CSVs, and forms are generated from the database and can be regenerated. Uploaded cheque images and deposit slips cannot, so that day's uploads are asked for again; `kubernetes/cedar/oneoff/missing-files.sh` lists them. |
| One lost day of database writes. | Rebuilt from logs, sent emails, and Stripe. This has not been rehearsed. |
| Many small PRs, each stage then prod, before 2026-12-18. | Steps 1, 5, and 8 are off the stage-then-prod path; steps 2 and 3 can merge to stage the same day. |
| A promote PR has no checks until a person pushes the render. | The PR body says so; review starts after the render. |
| `cedar-ci` resources move under `count`. | `moved` blocks keep their addresses, so stage CI keeps working. |

## Alternatives Considered

### Alternative A: Prod pulls images from the stage registry

*   **Pros**: No copy step and no prod registry writes.
*   **Cons**: Prod depends on the stage registry being up and on stage never deleting an image prod runs.
*   **Reason for Rejection**: Rejected by author: prod must not depend on the stage registry or its cleanup.

### Alternative B: gpo/cedar CI opens the prod PR through a GitHub App

*   **Pros**: Promotion starts automatically on every cedar merge.
*   **Cons**: Needs a new GitHub App and a cross-repo private key before 2026-12-18, and gives gpo/cedar CI a path to prod.
*   **Reason for Rejection**: Rejected by author: too much new machinery for the deadline, and it breaks the goal that gpo/cedar CI cannot write to prod.

### Alternative C: A person opens the `images.env` PR by hand

*   **Pros**: The workflow needs no `pull-requests: write` permission.
*   **Cons**: The person copies the SHA and run link by hand, which is error-prone.
*   **Reason for Rejection**: Rejected by author: the workflow opens the PR and leaves only the render to a person.

### Alternative D: Pin digests instead of `:<sha>` tags

*   **Pros**: A digest cannot be moved, so git records the exact bytes.
*   **Cons**: A digest does not link to a commit; `images.env` would need the SHA in a comment beside three digests.
*   **Reason for Rejection**: Rejected by author: the `:<sha>` tag links straight to the commit, and moving a tag does not happen in practice. Only the promote service account can write the prod registry, and the workflow refuses to overwrite an existing tag.

### Alternative E: Back up before each migration

*   **Pros**: A failed migration restores to the moment before it ran.
*   **Cons**: Adds a gate to the promote workflow or the init container.
*   **Reason for Rejection**: Rejected by author: nightly backups are enough while migrations stay compatible with the previous release.

### Alternative F: WAL archiving with the Barman Cloud plugin

*   **Pros**: Point-in-time recovery; loses minutes, not a day.
*   **Cons**: A plugin Deployment plus a sidecar in every Postgres pod on a small cluster, and about a day of work including a restore drill.
*   **Reason for Rejection**: Rejected by author: a lost day can be rebuilt from logs, emails, and Stripe.

### Alternative G: CNPG volume-snapshot backups

*   **Pros**: Built into CNPG's `ScheduledBackup`; no extra image.
*   **Cons**: Snapshots of the database disk, restorable only as a whole cluster, and not a portable dump in the Montreal bucket.
*   **Reason for Rejection**: Rejected by Claude during review: a `pg_dump` file is simpler to restore into a scratch database and to copy anywhere.

### Alternative H: Serve stored files from GCS before launch

*   **Pros**: A file survives the loss of the disk from the moment it is stored, not from the next nightly copy.
*   **Cons**: A gpo/cedar code change, a bucket and identity per environment, and a stage file copy on the critical path to 2026-12-18.
*   **Reason for Rejection**: Rejected by author: written as a backlog ticket instead. The nightly copy limits the loss to one day.

### Alternative J: Promote by hand

*   **Pros**: No workflow to build before launch.
*   **Cons**: Every release depends on one person copying images and SHAs correctly.
*   **Reason for Rejection**: Rejected by author: the workflow ships before 2026-12-18.

### Alternative K: A mail catcher (Mailpit) on stage

*   **Pros**: Shows rendered emails.
*   **Cons**: Needs an SMTP provider in gpo/cedar and `EMAIL_LIVE_SENDING_ALLOWED=true` on stage, which weakens the hard stop on sending.
*   **Reason for Rejection**: Rejected by author: the outbox list is enough.

### Alternative M: Kustomize overlays for prod

*   **Pros**: A common tool for per-environment differences.
*   **Cons**: A second rendering system beside genk8s.
*   **Reason for Rejection**: Rejected by Claude: Cedar uses templates and genk8s like the other apps.

### Alternative P: The promote workflow renders the manifests

*   **Pros**: The PR is complete when it opens.
*   **Cons**: The workflow would need read access to prod tofu state and the sops key.
*   **Reason for Rejection**: Rejected by Claude: a person runs genk8s locally with credentials they already hold.

## Future Improvements

*   **Stored files in GCS ([gpo/cedar#229](https://github.com/gpo/cedar/issues/229)):** a GCS backend in `apps/cedar/api/src/artifacts/store.ts` that uses the existing `Artifact.uri` (`<kind>/<sha256>.<ext>`) as the object key, a versioned bucket per environment, and a `gsutil rsync` of each volume before the switch.
*   **Drop the `receipts` volume:** once PDFs are in GCS, delete each StatefulSet with `--cascade=orphan` and let ArgoCD recreate it without `volumeClaimTemplates`, or convert Cedar to a Deployment.
*   **WAL archiving and point-in-time recovery** to the Montreal bucket, once the cluster has room for the plugin's sidecar.
*   **Monitoring and alerting:** uptime checks on `cedar.gpotools.ca` and an alert when the nightly dump fails.

## Detailed Implementation Plan

Steps 2, 3, 4, and 6 follow the stage-then-prod rule in docs/pull-requests.md: a stage PR, then a prod PR. Step 1 is one gpo/cedar PR. Step 5 is stage-only. Step 7 is prod-only. Step 8's DNS change is in singletons, which has no stage tier, so a person approves its plan before it is applied. Steps 1 to 7 gate 2026-12-18; step 8 gates 2027-01-02.

### Target Files to Create/Modify

#### Step 1: gpo/cedar migration checklist

1.  **`.github/pull_request_template.md`** in gpo/cedar (Create). A checklist item: "Migrations run safely against the previous release (expand now, contract in a later release)." Why: rollback promotes the previous image against the migrated schema.

#### Step 2: Terraform (stage PR, then prod PR)

2.  **`tf/modules/app/cedar/variables.tf`** (Modify). Add `environment` (string), `enable_ci` (bool, default `true`), and `backup_retention` (days to keep daily and monthly dumps).
3.  **`tf/modules/app/cedar/ci.tf`** (Modify). Every resource takes `count = var.enable_ci ? 1 : 0`, with a `moved` block from each old address to `[0]`. Why: prod must have no `cedar-ci` account, and stage's must not be recreated.
4.  **`tf/modules/app/cedar/outputs.tf`** (Modify). `ci_service_account_email` reads `one(google_service_account.ci[*].email)`. Add `backup_bucket` and `backup_service_account_email`.
5.  **`tf/modules/app/cedar/backup.tf`** (Create). Bucket `gpo-cedar-backups-<env>` in `northamerica-northeast1` with `prevent_destroy`, one delete rule for `daily/`, and one for `monthly/`; service account `cedar-backup`; an access list for the bucket that gives `cedar-backup` `roles/storage.objectCreator` and `roles/storage.legacyBucketReader`, gives the project's Owners full access, and leaves out its Viewers and Editors; a Workload Identity binding from Kubernetes service account `cedar/cedar-backup`.
6.  **`tf/app/stage/main.tf`** (Modify). Pass `environment = local.environment` and `backup_retention`.
7.  **`tf/app/stage/outputs.tf`** (Modify). Add the `serviceaccount` and `backup` keys from the genk8s output table.
8.  **`tf/infra/prod/main.tf`** and **`tf/infra/prod/outputs.tf`** (Modify). Add `module "github_oidc"` and output `github_workload_identity_pool_name`, matching `tf/infra/stage`.
9.  **`tf/app/prod/main.tf`** (Modify). Add `module "cedar"` with `environment = local.environment`, `enable_ci = false`, `cloudflare_zone = data.terraform_remote_state.infra.outputs.cloudflare_zone_gpo_tools`, `ingress_ip_address = data.terraform_remote_state.infra.outputs.gke_ingress_ip`, `github_workload_identity_pool_name = data.terraform_remote_state.infra.outputs.github_workload_identity_pool_name`, and `providers = { google = google.gpo_eng }`.
10. **`tf/app/prod/promote.tf`** (Create). Service account `cedar-promote`, with:
    *   `roles/iam.workloadIdentityUser` for `principalSet://iam.googleapis.com/<pool>/attribute.repository/gpo/gpo-platform-configs`;
    *   `roles/artifactregistry.writer` on the prod `gpo` repository;
    *   `roles/artifactregistry.reader` on the stage `gpo` repository, through the `google.gpo_eng_stage` provider.
11. **`tf/app/prod/tofu.tf`** (Modify). Add the `google.gpo_eng_stage` provider alias for project `gpo-eng-stage`.
12. **`tf/app/prod/outputs.tf`** (Modify). Add the `cedar` output with the keys in the genk8s output table.

#### Step 3: Manifests and genk8s (stage PR, then prod PR)

13. **`scripts/genk8s.sh`** (Modify).
    *   When `<env>/images.env` exists, append its lines to `all_env_vars` before the hash is computed.
    *   For apps with an `images.env`, list each template's variables with `envsubst --variables` and exit non-zero naming any that no input sets. Why: envsubst renders an unset variable as an empty string, which would deploy an image with no tag. Apps without `images.env` are unchanged.
14. **`kubernetes/cedar/stage/images.env`** (Create). `CEDAR_IMAGE_TAG=staging`.
15. **`kubernetes/cedar/templates/statefulset.yaml.tmpl`** (Modify). Use `:${CEDAR_IMAGE_TAG}` in place of `:staging` on all three containers. Reference Secret `cedar-email` through `envFrom` with `optional: true`.
16. **`kubernetes/cedar/templates/serviceaccount.yaml.tmpl`** (Create). Kubernetes service account `cedar-backup`, annotated `iam.gke.io/gcp-service-account: ${backup_service_account_email}`.
17. **`kubernetes/cedar/templates/backup.yaml.tmpl`** and **`kubernetes/cedar/resources/backup-scripts.yaml`** (Create). The `cedar-backup` CronJob and the ConfigMap holding its two scripts. Why a ConfigMap: genk8s runs `envsubst` on templates, which would blank the scripts' own variables.
18. **`kubernetes/cedar/templates/job.yaml.tmpl`** and **`kubernetes/cedar/stage/job.yaml`** (Delete). Why: the `migrate` init container already runs migrations, and the Job's immutable spec fails the sync when the tag changes.
19. **`kubernetes/cedar/resources/ci-rbac.yaml`** to **`kubernetes/cedar/stage/ci-rbac.yaml`** (Move). Why: the role that lets stage CI delete pods must not reach prod.
20. **`kubernetes/cedar/prod/configmap.yaml`** (Create). Stage's configmap with `EMAIL_PROVIDER: 'dev'` and `EMAIL_LIVE_SENDING_ALLOWED: 'false'`.
21. **`kubernetes/cedar/stage/*.yaml`** (Re-render). Output of `scripts/genk8s.sh`. The prod render happens in step 7, after the first promotion writes `kubernetes/cedar/prod/images.env`.

#### Step 4: ArgoCD (stage PR, then prod PR)

22. **`kubernetes/argocd-apps/templates/application.yaml.tmpl`** (Modify). Remove the `canopy` Application.
23. **`kubernetes/argocd-apps/stage/canopy.yaml`** (Create). The canopy Application as a plain file, applied by hand with `kubectl apply` like the rendered file.
24. **`kubernetes/argocd-apps/stage/application.yaml`** and **`kubernetes/argocd-apps/prod/application.yaml`** (Re-render). Prod's file is re-rendered from the current template, which adds `cedar`; apply it by hand.

#### Step 5: Restore check (stage)

25. **`docs/cedar-backups.md`** (Create). The restore runbook from Database backups, with the exact commands, how to find the latest dump, and how to restore the stored files.

#### Step 6: Promote workflow (one PR; runs against prod)

26. **`.github/workflows/promote-cedar.yml`** (Create).
    *   **Trigger:** `workflow_dispatch` with a required `sha` input, validated as 40 hex characters.
    *   **Permissions:** `id-token: write`, `contents: write`, and `pull-requests: write`.
    *   **Steps:**
        1.  `google-github-actions/auth` with the prod pool's provider and `cedar-promote`.
        2.  Install `crane`; confirm `cedar-api`, `cedar-api-tools`, and `cedar-web` exist at `:<sha>` in the stage registry.
        3.  For each image, compare digests; if the prod tag is absent, `crane copy` stage to prod; if present with the same digest, skip; if different, fail.
        4.  Write `images.env`, commit to `promote/cedar-<sha>` (force-updating the branch on a re-run), and open the PR unless one is already open for that branch. The PR body lists the cedar commit link, each digest, and the render instructions.
27. **`docs/promoting-images.md`** (Create). How to promote, render, merge, and roll back, and why `GITHUB_TOKEN` PRs start without checks.
28. **`CLAUDE.md`** (Modify). Add `docs/promoting-images.md` and `docs/cedar-backups.md` to the documentation index.

#### Step 7: First prod deploy

29. **`kubernetes/cedar/prod/images.env`** (Create, by the first promote run) and **`kubernetes/cedar/prod/*.yaml`** (Create, by genk8s in that PR).
30. **`kubernetes/cedar/oneoff/first-admin-job.yaml`** and **`kubernetes/cedar/oneoff/first-admin.sh`** (Create). A Job running the `cedar-api-tools` image that creates one user with the `sysadmin` role through Cedar's own password hashing and change log, and refuses if an active one exists. The script asks for the email, name, and password, passes them in the Secret `cedar-first-admin`, and deletes the Secret when it ends. A person runs it in their own terminal.

After the admin exists, the team imports ridings and enters periods, limits, and users in the admin screens. A staff member then issues a test receipt and voids it.

#### Step 8: Email (by 2027-01-02)

31. **`tf/infra/singletons/cloudflare_resend.tf`** (Create). The records Resend's dashboard shows for `gpo.ca`.
32. **`tf/app/prod/cedar_email.tf`** (Create). The `cedar-email` secret in Google Secret Manager, without a value, and External Secrets' access to it.
33. **`kubernetes/cedar/prod/email.yaml`** (Create). The ExternalSecret that builds the `cedar-email` Secret, with `EMAIL_PROVIDER: resend` and `EMAIL_LIVE_SENDING_ALLOWED: 'true'`.
34. **`kubernetes/cedar/oneoff/email-secret.sh`** (Create). Asks for the key, the webhook secret, and the sender, and saves them in Google Secret Manager. An admin then turns live sending on in Cedar.

### Verification Plan

| Step | Check |
|---|---|
| 1 | The template appears on a new gpo/cedar PR. |
| 2 | The stage `tofu plan` shows only `moved` addresses for `cedar-ci` and new backup resources. The prod plan shows no `cedar-ci` resources. |
| 3 | `scripts/genk8s.sh` changes stage's rendered files only where intended; with `CEDAR_IMAGE_TAG` removed from `images.env`, it exits non-zero. A manual run of the stage CronJob puts a dump in `gpo-cedar-backups-stage`. |
| 4 | `argocd app list` shows `cedar` in prod and `canopy` only in stage. |
| 5 | The runbook's restore on stage reports matching row counts. |
| 6 | A run copies three tags to the prod registry and opens a PR; a second run with the same SHA changes nothing and opens no second PR. |
| 7 | The Stable goal's checks pass, including a rollback; the first nightly dump appears in `gpo-cedar-backups-prod`. |
| 8 | Resend shows the domain verified; a test email to a staff address arrives. |

*Drafted with EGM*
