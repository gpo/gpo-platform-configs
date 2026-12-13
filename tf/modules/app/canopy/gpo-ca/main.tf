resource "google_project_service" "drive" {
  service            = "drive.googleapis.com"
  disable_on_destroy = false
}

# No project roles: its only access is Content manager on the candidate
# applications shared drive, granted in Drive.
resource "google_service_account" "candidate_applications" {
  account_id   = "gpo-ca-candapp-${var.environment}"
  display_name = var.environment == "prod" ? "gpo.ca candidate applications" : "gpo.ca candidate applications ${var.environment}"
}
