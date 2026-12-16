# Promoting Cedar to prod

Prod runs only images that stage CI built. Promotion copies a stage image set into the prod registry under the same `:<sha>` tag and pins that tag in `kubernetes/cedar/prod/images.env`.

## Promote

1. Find the gpo/cedar commit to ship. It must have finished stage CI, which tags `cedar-api`, `cedar-api-tools`, and `cedar-web` with its full SHA.
2. Run **Promote Cedar to prod** (`.github/workflows/promote-cedar.yml`) with that full 40-character SHA.
3. The workflow copies the three images to `gpo-eng-prod/gpo` with `crane copy` and opens `promote/cedar-<sha>`. It refuses to overwrite a prod tag that points at a different digest, and a re-run with the same SHA while its PR is open copies nothing new and leaves the branch alone.
4. Check out the branch, run `scripts/genk8s.sh` in `kubernetes/cedar`, commit the rendered `prod/` files, and push. The PR's checks start on this push: GitHub runs no workflows on a PR opened with `GITHUB_TOKEN`.
5. Merge. ArgoCD syncs prod.

## Roll back

Run the workflow with the previous SHA (the one in `images.env` before the last promotion; `git log kubernetes/cedar/prod/images.env`). The images are still in the prod registry because it has no cleanup policy. Rolling back runs the previous image against the current schema, which works because migrations stay compatible with the previous release.

## Identity

The workflow authenticates as `cedar-promote@gpo-eng-prod` through the prod GitHub OIDC pool, which accepts only `main` of repositories in the `gpo` organization, and only this repository may use the account. It can read the stage registry and write the prod registry.
