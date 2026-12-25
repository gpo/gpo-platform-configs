# Cedar backups

The `cedar-backup` CronJob runs at 03:00 Toronto time. It dumps the database, then copies the receipts and uploaded documents that the bucket does not have yet. The bucket is `gpo-cedar-backups-<env>`, in Montreal (`northamerica-northeast1`).

| Folder | Holds | Kept |
|---|---|---|
| `daily/` | One database dump a night | `daily_days` |
| `monthly/` | The first good dump of each month | `monthly_days` |
| `files/` | One copy of every stored file | No expiry: the database refers to every file it has ever stored |

`backup_retention` in `tf/app/<env>/main.tf` sets both periods.

**What a loss costs:** up to a day. Losing the database loses the entries made since the last backup. Losing Cedar's disk loses the documents uploaded since then, which cannot be regenerated. Receipts issued and contributor IDs assigned since the backup are gone from Cedar while people still hold them, so [restoring the database](#restore-the-database) includes moving both counters past them.

The backup account can add and list objects. It cannot replace, delete, or read them.

A dump and a load of the Ontario addresses never overlap: both take the same database lock. A dump waits up to 10 minutes for a load, and a load refuses to start during a dump.

The commands below need your own `gcloud` login. Run them from the root of this repository, in a plain shell, because aliases for `rm`, `ls`, or `diff` change what they do:

```bash
zsh -f
```

Then set these, with `prod` in place of `stage` for production:

```bash
ENVIRONMENT=stage
CONTEXT=gke_gpo-eng-${ENVIRONMENT}_northamerica-northeast2-a_gpo-${ENVIRONMENT}
BUCKET=gs://gpo-cedar-backups-${ENVIRONMENT}
RESTORE_DIR=~/cedar-restore-${ENVIRONMENT}
mkdir -p -m 700 "${RESTORE_DIR}"
pg() { kubectl --context="${CONTEXT:?}" --namespace=cedar exec --stdin cedar-1 --container=postgres -- "$@"; }
```

Each new terminal needs both steps again. If you skip the settings, a command that needs one stops with `parameter not set` or `command not found`.

Downloads go to `RESTORE_DIR`, outside this public repository. They hold every contributor's personal information, so when you finish:

```bash
/bin/rm -r "${RESTORE_DIR:?}"
```

## Check that backups are running

Google emails the address in `cedar_backup_alert_email` 25 hours after the last backup, which is around 4:00 am after a missed night, and again when a backup arrives. Until that second email, assume that no backup is being made: a daily reminder is set up, but it may not arrive. On the night the clocks go back, the alarm can be false, but only if the second email follows within half an hour.

The email does not replace this check:

- A backup run by hand counts too, so it hides a missed night for 25 hours.
- It misses a night when the database was saved but a stored file was not. Only the job shows that.

`LAST SUCCESS` should be less than a day old:

```bash
kubectl --context="${CONTEXT:?}" --namespace=cedar get cronjob cedar-backup \
  --output=custom-columns='SUSPENDED:.spec.suspend,LAST SUCCESS:.status.lastSuccessfulTime'
```

If it is not, read why:

```bash
kubectl --context="${CONTEXT:?}" --namespace=cedar describe jobs --selector=app=cedar-backup
kubectl --context="${CONTEXT:?}" --namespace=cedar logs --selector=app=cedar-backup --all-containers --prefix --tail=50
```

`DeadlineExceeded` in the first means the backup could not start or took longer than 30 minutes; it leaves no log, and the logs shown are from other nights. The job needs Cedar running, and room beside it on the same node.

`not uploaded, contents do not match the name` means a stored file is damaged, or was being written at that moment. Everything else was still uploaded. If the same file is named two nights in a row, it is damaged on the disk.

## Run a backup now

```bash
kubectl --context="${CONTEXT:?}" --namespace=cedar create job --from=cronjob/cedar-backup cedar-backup-manual &&
  kubectl --context="${CONTEXT:?}" --namespace=cedar wait --for=condition=complete job/cedar-backup-manual --timeout=30m
kubectl --context="${CONTEXT:?}" --namespace=cedar logs job/cedar-backup-manual --all-containers
kubectl --context="${CONTEXT:?}" --namespace=cedar delete job cedar-backup-manual
```

It worked if you see `job.batch/cedar-backup-manual condition met`, and the log says `stored files:` with no `not uploaded` line.

**Do this twice for each batch of receipts:** when the batch has been issued, before anyone sends it, and again once it has been sent. Ask whoever issues receipts to tell you both times. A large batch can show an error while Cedar is still issuing it. It is finished when **Refresh preview**, on the batch's first step, lists nothing, or the same receipts twice, a minute apart.

## Download a dump

```bash
gcloud storage ls "${BUCKET:?}/daily/" "${BUCKET:?}/monthly/"
gcloud storage cp "${BUCKET:?}/daily/<file>" "${RESTORE_DIR:?}/cedar.dump"
```

## Check a dump without touching Cedar's data

[Download a dump](#download-a-dump) first. This restores it into a second database beside the live one, compares the number of rows in every table, and removes it.

```bash
cat > "${RESTORE_DIR:?}/counts.sql" <<'SQL'
SELECT table_schema, table_name,
  (xpath('//c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name), false, true, '')))[1] AS rows
FROM information_schema.tables
WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('pg_catalog', 'information_schema')
ORDER BY 1, 2;
SQL
pg dropdb --if-exists cedar_check &&
  pg createdb --owner=gpo cedar_check &&
  pg pg_restore --dbname=cedar_check --no-owner --role=gpo --exit-on-error --single-transaction < "${RESTORE_DIR:?}/cedar.dump" &&
  pg psql --dbname=cedar --set=ON_ERROR_STOP=1 < "${RESTORE_DIR:?}/counts.sql" > "${RESTORE_DIR:?}/live.txt" &&
  pg psql --dbname=cedar_check --set=ON_ERROR_STOP=1 < "${RESTORE_DIR:?}/counts.sql" > "${RESTORE_DIR:?}/dump.txt" &&
  command diff "${RESTORE_DIR:?}/live.txt" "${RESTORE_DIR:?}/dump.txt" && echo 'every table matches'

pg dropdb --if-exists cedar_check
```

`every table matches` is the only sign of success. Tables that changed since the dump show up as differences.

## Restore the database

[Download](#download-a-dump) the newest dump from before the damage, even if `cedar.dump` is already there: it may be an old one. Merge nothing to `main` until you finish: a sync starts Cedar again.

1. Stop Cedar:

   ```bash
   kubectl --context="${CONTEXT:?}" --namespace=cedar scale statefulset/cedar-app --replicas=0
   kubectl --context="${CONTEXT:?}" --namespace=cedar wait --for=delete pod/cedar-app-0 --timeout=2m
   ```

2. Check that the database server is running and its disk exists:

   ```bash
   kubectl --context="${CONTEXT:?}" --namespace=cedar get pod/cedar-1 pvc/cedar-1
   ```

   - **Pod `Running` and `1/1`:** go to step 3.
   - **Disk `Bound`, pod missing or not `1/1`:** the data is probably intact, up to the last minute, so do not delete anything yet. `describe pod cedar-1` and `describe cluster.postgresql.cnpg.io cedar` say what is wrong: usually no room on the node, or a full disk. For a full disk, raise `storage.size` in `kubernetes/cedar/resources/pg.yaml`, run `kubectl --context="${CONTEXT:?}" --namespace=cedar apply --filename=kubernetes/cedar/resources/pg.yaml`, and make the new size the next thing merged to `main`: a sync with the old size fails. Once it runs, check whether Cedar still needs a restore. If not, start Cedar (step 7) and stop there. If Postgres cannot start from this disk at all, take a snapshot of the disk in the Google Cloud console, then create an empty server with the commands below.
   - **Disk `NotFound` or `Lost`:** create an empty server. This deletes whatever is left of the old one:

     ```bash
     kubectl --context="${CONTEXT:?}" --namespace=cedar delete cluster.postgresql.cnpg.io cedar --ignore-not-found
     kubectl --context="${CONTEXT:?}" --namespace=cedar apply --filename=kubernetes/cedar/resources/pg.yaml
     kubectl --context="${CONTEXT:?}" --namespace=cedar wait --for=condition=Ready cluster.postgresql.cnpg.io/cedar --timeout=5m
     ```

3. Set the current database aside and restore into a new one:

   ```bash
   pg psql --set=ON_ERROR_STOP=1 --command='ALTER DATABASE cedar RENAME TO cedar_damaged' --command='CREATE DATABASE cedar OWNER gpo' &&
     pg pg_restore --dbname=cedar --no-owner --role=gpo --exit-on-error --single-transaction < "${RESTORE_DIR:?}/cedar.dump"
   ```

   `--role=gpo` makes Cedar's own user the owner. Without it, Cedar cannot read its tables. If `pg_restore` fails, `cedar` is still empty: fix the cause and run only that command again.

4. Find what Cedar gave out after the dump. This prints the last receipt number and contributor ID in the restored database, then in the damaged one, lists every receipt that differs, and saves what Cedar's change log recorded since the dump in `changes.txt`:

   ```bash
   cat > "${RESTORE_DIR:?}/receipts.sql" <<'SQL'
   SELECT r."receiptNumber", r.status, r."deliveredAt" IS NOT NULL AS delivered, r."contactNameSnapshot" AS contributor, c."contributorId",
     sum(a."amountCents") AS amount_cents, string_agg(a."contributionId", ' ' ORDER BY a."contributionId") AS contributions
   FROM receipt r JOIN contact c ON c.id = r."contactId" LEFT JOIN receipt_allocation a ON a."receiptId" = r.id
   GROUP BY r.id, c.id ORDER BY 1;
   SQL
   COUNTERS="SELECT counter AS last_receipt, (SELECT last_value FROM contact_contributor_id_seq) AS last_contributor FROM receipt_sequence WHERE prefix = 'GPO-'"
   SINCE=$(pg psql --dbname=cedar --tuples-only --no-align --command="SELECT max(at) - interval '1 day' FROM change_log_entry")
   CHANGES="SELECT at, \"subjectType\", \"subjectId\", reason, after FROM change_log_entry WHERE at > '${SINCE:?}' ORDER BY at, id"
   for database in cedar cedar_damaged; do
     pg psql --dbname="${database}" --command="${COUNTERS}"
     pg psql --dbname="${database}" --csv < "${RESTORE_DIR:?}/receipts.sql" > "${RESTORE_DIR:?}/${database}.csv"
     pg psql --dbname="${database}" --csv --command="${CHANGES}" > "${RESTORE_DIR:?}/${database}-changes.csv"
   done
   command diff "${RESTORE_DIR:?}/cedar-changes.csv" "${RESTORE_DIR:?}/cedar_damaged-changes.csv" > "${RESTORE_DIR:?}/changes.txt"
   command diff "${RESTORE_DIR:?}/cedar.csv" "${RESTORE_DIR:?}/cedar_damaged.csv" | tee "${RESTORE_DIR:?}/differences.txt"
   ```

   If the damaged database is gone or cannot be read, ignore both files. List instead every receipt issued, sent, cancelled, or bounced since the dump, and what else was changed: ask everyone who uses Cedar, and check the email provider's log and the printed receipts. Changes that contributors made themselves, through an emailed link, cannot be listed, so tell the CFO they are lost. For step 5, take the higher of the number printed above for `cedar` and the highest on your list (`GPO-` receipt numbers only; the contributor ID is at the top right of each receipt), then add 100 to the receipt number and 1,000 to the contributor ID, in case you missed some.

5. Move both counters to the last numbers given out, or Cedar gives them to other people. For example, `402528` when the last receipt was `GPO-00402528`:

   ```bash
   LAST_RECEIPT=<receipt>
   LAST_CONTRIBUTOR=<contributor>
   pg psql --dbname=cedar --set=ON_ERROR_STOP=1 \
     --command="UPDATE receipt_sequence SET counter = ${LAST_RECEIPT:?} WHERE prefix = 'GPO-'" \
     --command="SELECT setval('contact_contributor_id_seq', greatest(${LAST_CONTRIBUTOR:?}, (SELECT last_value FROM contact_contributor_id_seq)))"
   ```

   Expect `UPDATE 1` and the contributor number. Cedar's change log does not record this, so write down who did it, when, why, and both numbers.

6. Turn on Cedar's kill switch, so that it starts without issuing, emailing, or printing receipts:

   ```bash
   pg psql --dbname=cedar --set=ON_ERROR_STOP=1 <<'SQL'
   INSERT INTO issuance_kill_switch (id, engaged, "engagedAt", reason, "updatedAt")
   VALUES ('singleton', true, now(), 'Restored from a backup: receipts are not accounted for', now())
   ON CONFLICT (id) DO UPDATE SET engaged = true, "engagedAt" = now(), reason = EXCLUDED.reason, "updatedAt" = now();
   SQL
   ```

7. Start Cedar, which applies any newer migrations first:

   ```bash
   kubectl --context="${CONTEXT:?}" --namespace=cedar scale statefulset/cedar-app --replicas=1
   kubectl --context="${CONTEXT:?}" --namespace=cedar rollout status statefulset/cedar-app --timeout=5m
   ```

8. [List the missing files](#list-missing-files), and restore them if there are any.

9. If the dump is older than the import of CiviCRM's history, run that import again (`docs/cedar/civicrm-import.md` in `gpo/cedar`). Then give `differences.txt` and `changes.txt`, or your list, to the party CFO. In `differences.txt`, `<` lines are the restored database and `>` lines the damaged one.

   The CFO settles every line with Cedar's developers while the kill switch is still on. After a restore, a receipt cancelled since the dump is valid again, and Cedar can issue or send again what contributors already have. Cedar's user guide (`docs/cedar/user-guide` in `gpo/cedar`) covers corrections, replacements, and delivery.

10. When the CFO says that everything is settled, turn the kill switch off in Cedar, under **Admin**. Cedar then sends any receipt email that was still queued in the dump.

11. `cedar_damaged` holds the only copy of everything entered or changed after the dump, including changes to ridings and holidays, which Cedar does not log. Once all of it is back in Cedar or settled, and Cedar has been checked:

    ```bash
    pg dropdb cedar_damaged
    ```

## Restore the files

If Cedar cannot start because its disk is gone, give it an empty one first. This deletes whatever is left of the old disk. The third command removes finished backup pods, which would keep the old disk from being deleted:

```bash
kubectl --context="${CONTEXT:?}" --namespace=cedar scale statefulset/cedar-app --replicas=0
kubectl --context="${CONTEXT:?}" --namespace=cedar wait --for=delete pod/cedar-app-0 --timeout=2m
kubectl --context="${CONTEXT:?}" --namespace=cedar delete pod --selector=app=cedar-backup
kubectl --context="${CONTEXT:?}" --namespace=cedar delete pvc receipts-cedar-app-0 --timeout=2m
kubectl --context="${CONTEXT:?}" --namespace=cedar scale statefulset/cedar-app --replicas=1
kubectl --context="${CONTEXT:?}" --namespace=cedar rollout status statefulset/cedar-app --timeout=5m
```

Then copy the files back. Cedar must be running; it writes them as its own user. If a command is interrupted, run them all again: a file is named after its contents, so writing it twice changes nothing.

```bash
gcloud storage cp --recursive "${BUCKET:?}/files" "${RESTORE_DIR:?}/"
COPYFILE_DISABLE=1 tar --create --directory="${RESTORE_DIR:?}/files" --file=- $(command ls "${RESTORE_DIR:?}/files") \
  | kubectl --context="${CONTEXT:?}" --namespace=cedar exec --stdin cedar-app-0 --container=api -- \
    sh -c 'mkdir -p /data/artifacts && tar --extract --no-same-permissions --directory=/data/artifacts'
```

## List missing files

Lists every record whose file is not on Cedar's disk, or is there but cut off, with its receipt number or payment id. No rows means nothing is missing.

```bash
kubernetes/cedar/oneoff/missing-files.sh "${CONTEXT:?}"
```

After the files are restored, what is left was stored since the last backup. Receipts can be generated again. Uploaded documents have to be asked for again.

## Tests

`kubernetes/cedar/tests/backup.sh` runs the job's images and scripts, and the restore, on local Docker with made-up data.
