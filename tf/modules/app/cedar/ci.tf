data "google_client_config" "current" {}

# Stage only. gpo/cedar CI pushes Cedar images and restarts the pod as this
# account. Inside the cluster it may only do what the RoleBinding in
# kubernetes/cedar/stage/ci-rbac.yaml allows.
resource "google_service_account" "ci" {
  count        = var.enable_ci ? 1 : 0
  account_id   = "cedar-ci"
  display_name = "Cedar CI in gpo/cedar"
}

resource "google_service_account_iam_member" "ci_github" {
  count              = var.enable_ci ? 1 : 0
  service_account_id = google_service_account.ci[0].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${var.github_workload_identity_pool_name}/attribute.repository/gpo/cedar"
}

resource "google_project_iam_member" "ci_registry_writer" {
  count   = var.enable_ci ? 1 : 0
  project = data.google_client_config.current.project
  role    = "roles/artifactregistry.writer"
  member  = google_service_account.ci[0].member
}

# Enough to fetch cluster credentials.
resource "google_project_iam_member" "ci_cluster_viewer" {
  count   = var.enable_ci ? 1 : 0
  project = data.google_client_config.current.project
  role    = "roles/container.clusterViewer"
  member  = google_service_account.ci[0].member
}

moved {
  from = google_service_account.ci
  to   = google_service_account.ci[0]
}

moved {
  from = google_service_account_iam_member.ci_github
  to   = google_service_account_iam_member.ci_github[0]
}

moved {
  from = google_project_iam_member.ci_registry_writer
  to   = google_project_iam_member.ci_registry_writer[0]
}

moved {
  from = google_project_iam_member.ci_cluster_viewer
  to   = google_project_iam_member.ci_cluster_viewer[0]
}
