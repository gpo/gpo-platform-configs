# Cedar database backups

The `cedar-backup` CronJob (`kubernetes/cedar/templates/backup.yaml.tmpl`) runs `pg_dump --format=custom` at 02:00 Toronto time and uploads the dump to `gs://gpo-cedar-backups-<env>/cedar-<UTC timestamp>.dump`. The bucket is in `northamerica-northeast1` (Montreal) and deletes dumps after 30 days.

A lost day of writes is rebuilt from logs, sent emails, and Stripe. Receipt PDFs live on the `receipts` volume and are not backed up: every stored file is generated from the database and can be regenerated.

## Run a backup now

```bash
kubectl --namespace=cedar create job --from=cronjob/cedar-backup cedar-backup-manual
```

## Restore a dump into a scratch database

Uses your own GCP and cluster access. Run against stage to check a dump; against prod only during an incident.

1. Find and download the latest dump:

   ```bash
   gcloud storage ls gs://gpo-cedar-backups-stage/ | sort | tail -1
   gcloud storage cp gs://gpo-cedar-backups-stage/<file> ./cedar.dump
   ```

2. Copy it into the Postgres pod and create a scratch database as `postgres`:

   ```bash
   kubectl --namespace=cedar cp ./cedar.dump cedar-1:/var/lib/postgresql/data/cedar.dump --container=postgres
   kubectl --namespace=cedar exec cedar-1 --container=postgres -- createdb cedar_restore_check
   kubectl --namespace=cedar exec cedar-1 --container=postgres -- pg_restore --no-owner --dbname=cedar_restore_check /var/lib/postgresql/data/cedar.dump
   ```

3. Compare row counts with the live database:

   ```bash
   kubectl --namespace=cedar exec cedar-1 --container=postgres -- psql --dbname=cedar_restore_check --command="SELECT relname, n_live_tup FROM pg_stat_user_tables ORDER BY relname;"
   kubectl --namespace=cedar exec cedar-1 --container=postgres -- psql --dbname=cedar --command="SELECT relname, n_live_tup FROM pg_stat_user_tables ORDER BY relname;"
   ```

   `n_live_tup` is an estimate; run `ANALYZE` in both databases first, or `SELECT count(*)` on the tables that matter.

4. Clean up:

   ```bash
   kubectl --namespace=cedar exec cedar-1 --container=postgres -- dropdb cedar_restore_check
   kubectl --namespace=cedar exec cedar-1 --container=postgres -- rm /var/lib/postgresql/data/cedar.dump
   ```

To restore for real, restore into `cedar` after scaling `cedar-app` to zero, or bootstrap a new CNPG cluster and point the app at it.
