resource "google_project_service" "monitoring" {
  service            = "monitoring.googleapis.com"
  disable_on_destroy = false
}

resource "google_monitoring_notification_channel" "backup" {
  display_name = "Cedar backup alerts"
  type         = "email"
  labels       = { email_address = var.backup_alert_email }

  depends_on = [google_project_service.monitoring]
}

# Emails 25 hours after the last write to the backup bucket. Google allows 25
# hours in all for the look-back and the wait together, so the 25-hour night
# when the clocks go back can send a false alarm.
#
# "or vector(0)" counts missing data as no backup: if a label in the query is
# ever wrong, this alerts when it shouldn't rather than staying silent.
resource "google_monitoring_alert_policy" "backup_missing" {
  display_name          = "Cedar: no backup last night (${var.environment})"
  combiner              = "OR"
  notification_channels = [google_monitoring_notification_channel.backup.id]

  conditions {
    display_name = "Nothing written to ${google_storage_bucket.backups.name} for 25 hours"

    condition_prometheus_query_language {
      query               = "(sum(increase(storage_googleapis_com:api_request_count{bucket_name=\"${google_storage_bucket.backups.name}\", method=\"WriteObject\", response_code=\"OK\"}[24h])) or vector(0)) == 0"
      duration            = "3600s"
      evaluation_interval = "300s"
      # A project that has never used Cloud Storage may not have the metric yet.
      disable_metric_validation = true
    }
  }

  alert_strategy {
    notification_prompts = ["OPENED", "CLOSED"]

    # A daily reminder. It may not arrive: hashicorp/terraform-provider-google
    # issue 26442.
    notification_channel_strategy {
      notification_channel_names = [google_monitoring_notification_channel.backup.name]
      renotify_interval          = "86400s"
    }
  }

  documentation {
    content = "See \"Check that backups are running\" in docs/cedar-backups.md, in gpo/gpo-platform-configs."
  }
}
