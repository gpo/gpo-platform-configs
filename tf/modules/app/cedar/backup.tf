# In Montreal, so a Toronto outage does not take the backups with it. daily/ and
# monthly/ hold database dumps. files/ holds one copy of every receipt and
# uploaded document.
resource "google_storage_bucket" "backups" {
  name     = "gpo-cedar-backups-${var.environment}"
  location = "northamerica-northeast1"

  public_access_prevention    = "enforced"
  uniform_bucket_level_access = true

  # No rule covers files/: the database refers to every file it has ever stored.
  # A rule without a prefix would delete them.
  lifecycle_rule {
    condition {
      age            = var.backup_retention.daily_days
      matches_prefix = ["daily/"]
    }
    action {
      type = "Delete"
    }
  }

  lifecycle_rule {
    condition {
      age            = var.backup_retention.monthly_days
      matches_prefix = ["monthly/"]
    }
    action {
      type = "Delete"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_service_account" "backup" {
  account_id   = "cedar-backup"
  display_name = "Cedar nightly backup"
}

# The bucket's whole access list. By default, Google also lets everyone with the
# project's Viewer role read the dumps, and everyone with Editor delete them.
#
# The backup account can only create and list. It cannot overwrite, delete, or
# read a backup, so nothing that runs in the cluster can damage one.
data "google_iam_policy" "backups" {
  binding {
    role    = "roles/storage.legacyBucketOwner"
    members = ["projectOwner:${data.google_client_config.current.project}"]
  }

  binding {
    role    = "roles/storage.legacyObjectOwner"
    members = ["projectOwner:${data.google_client_config.current.project}"]
  }

  binding {
    role    = "roles/storage.objectCreator"
    members = [google_service_account.backup.member]
  }

  binding {
    role    = "roles/storage.legacyBucketReader"
    members = [google_service_account.backup.member]
  }
}

resource "google_storage_bucket_iam_policy" "backups" {
  bucket      = google_storage_bucket.backups.name
  policy_data = data.google_iam_policy.backups.policy_data

  # Destroying this empties the list, which would lock out the Owners too.
  lifecycle {
    prevent_destroy = true
  }
}

resource "google_service_account_iam_member" "backup_wi_user" {
  service_account_id = google_service_account.backup.id
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${data.google_client_config.current.project}.svc.id.goog[cedar/cedar-backup]"
}
