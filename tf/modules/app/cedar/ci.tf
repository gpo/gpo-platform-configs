data "google_client_config" "current" {}

# gpo/gpo-monolith CI pushes Cedar images and restarts the pod as this
# account. Inside the cluster it may only do what the RoleBinding in
# kubernetes/cedar/resources allows.
resource "google_service_account" "ci" {
  account_id   = "cedar-ci"
  display_name = "Cedar CI in gpo/gpo-monolith"
}

resource "google_service_account_iam_member" "ci_github" {
  service_account_id = google_service_account.ci.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${var.github_workload_identity_pool_name}/attribute.repository/gpo/gpo-monolith"
}

resource "google_project_iam_member" "ci_registry_writer" {
  project = data.google_client_config.current.project
  role    = "roles/artifactregistry.writer"
  member  = google_service_account.ci.member
}

# Enough to fetch cluster credentials.
resource "google_project_iam_member" "ci_cluster_viewer" {
  project = data.google_client_config.current.project
  role    = "roles/container.clusterViewer"
  member  = google_service_account.ci.member
}
