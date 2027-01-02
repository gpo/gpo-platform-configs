# The "Promote Cedar to prod" workflow runs as this account. It copies images
# from the stage registry to the prod one, and can do nothing else.
resource "google_service_account" "cedar_promote" {
  provider     = google.gpo_eng
  account_id   = "cedar-promote"
  display_name = "Cedar promotion workflow in gpo/gpo-platform-configs"
}

resource "google_service_account_iam_member" "cedar_promote_github" {
  provider           = google.gpo_eng
  service_account_id = google_service_account.cedar_promote.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${data.terraform_remote_state.infra.outputs.github_workload_identity_pool_name}/attribute.repository/gpo/gpo-platform-configs"
}

resource "google_artifact_registry_repository_iam_member" "cedar_promote_prod_writer" {
  provider   = google.gpo_eng
  location   = "northamerica-northeast2"
  repository = "gpo"
  role       = "roles/artifactregistry.writer"
  member     = google_service_account.cedar_promote.member
}

resource "google_artifact_registry_repository_iam_member" "cedar_promote_stage_reader" {
  provider   = google.gpo_eng_stage
  location   = "northamerica-northeast2"
  repository = "gpo"
  role       = "roles/artifactregistry.reader"
  member     = google_service_account.cedar_promote.member
}
