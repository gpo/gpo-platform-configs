# Nightly pg_dump target, in Montreal so a Toronto outage does not take the
# backups with it.
resource "google_storage_bucket" "backups" {
  name     = "gpo-cedar-backups-${var.environment}"
  location = "northamerica-northeast1"

  public_access_prevention    = "enforced"
  uniform_bucket_level_access = true

  lifecycle_rule {
    condition {
      age = 30
    }
    action {
      type = "Delete"
    }
  }
}

resource "google_service_account" "backup" {
  account_id   = "cedar-backup"
  display_name = "Cedar nightly database backup"
}

resource "google_storage_bucket_iam_member" "backup_writer" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.backup.member
}

resource "google_service_account_iam_member" "backup_wi_user" {
  service_account_id = google_service_account.backup.id
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${data.google_client_config.current.project}.svc.id.goog[cedar/cedar-backup]"
}
