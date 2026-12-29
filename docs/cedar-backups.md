# Cedar backups

The `cedar-backup` CronJob runs at 03:00 Toronto time. It dumps the database, then copies the receipts and uploaded documents that the bucket does not have yet. The bucket is `gpo-cedar-backups-<env>`, in Montreal (`northamerica-northeast1`).

| Folder | Holds | Kept |
|---|---|---|
| `daily/` | One database dump a night | `daily_days` |
| `monthly/` | The first good dump of each month | `monthly_days` |
| `files/` | One copy of every stored file | No expiry: the database refers to every file it has ever stored |

`backup_retention` in `tf/app/<env>/main.tf` sets both periods.

**What a loss costs:** up to a day. Losing the database loses the entries made since the last backup. Losing Cedar's disk loses the documents uploaded since then, which cannot be regenerated. Receipts issued and contributor IDs assigned since the backup are gone from Cedar while people still hold them, so [restoring the database](#restore-the-database) includes moving both counters past them.

| Who | Can |
|---|---|
| Owners of the project `gpo-eng-<env>` | Read, replace, and delete backups, and change this list |
| The backup account | Add and list, not read, replace, or delete |
| Anyone with a storage role on the whole project, such as Storage Admin | What that role allows: the bucket's own list cannot take it away |

Viewers and Editors of the project cannot read, replace, or delete them.

A dump and a load of the Ontario addresses never overlap: both take the same database lock. A dump waits up to 10 minutes for a load, and a load refuses to start during a dump.

The commands below need the `gcloud` login of a project Owner. Run them from the root of this repository, in a plain shell, because aliases for `rm`, `ls`, or `diff` change what they do:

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
kubectl --context="${CONTEXT:?}" --namespace=cedar logs --selector=app=cedar-backup --all-containers --prefix --tail=-1 | grep -v 'Copying file'
```

`DeadlineExceeded` in the first means the backup could not start or took longer than 2 hours; it leaves no log, and the logs shown are from other nights. The job needs Cedar running, and room beside it on the same node. The database is saved first, and the next run carries on with the files that are left.

`not uploaded, contents do not match the name` means a stored file is damaged, or was being written at that moment. Everything else was still uploaded. If the same file is named two nights in a row, it is damaged on the disk.

## Send a test alert

Do this after the alert is first applied, and whenever the address changes. Google has no test button, so this adds a second alert that is always on and emails the same address:

```bash
CHANNEL=$(gcloud monitoring policies list --project="gpo-eng-${ENVIRONMENT:?}" --format=json |
  jq --raw-output '.[] | select(.displayName | startswith("Cedar: no backup last night")) | .notificationChannels[0] // empty')
cat > "${RESTORE_DIR:?}/test-alert.json" <<'JSON'
{
  "displayName": "Cedar: TEST of the backup alert, nothing is wrong",
  "documentation": {
    "subject": "TEST of the Cedar backup alert, nothing is wrong",
    "content": "This is a test. Nothing is wrong."
  },
  "combiner": "OR",
  "conditions": [{
    "displayName": "Always on",
    "conditionPrometheusQueryLanguage": {
      "query": "vector(1)",
      "duration": "0s",
      "evaluationInterval": "30s",
      "disableMetricValidation": true
    }
  }]
}
JSON
gcloud monitoring policies create --project="gpo-eng-${ENVIRONMENT:?}" \
  --policy-from-file="${RESTORE_DIR:?}/test-alert.json" --notification-channels="${CHANNEL:?}"
```

An email with `TEST` in its subject should arrive within about 10 minutes. If the address is a group, check that every member got it. If nobody did, look in the group's pending messages and in spam: the group must accept mail from outside the organization.

Then remove the test alert, whether or not the email came. This finds it by name, so it also works in a new terminal, after the settings above:

```bash
gcloud monitoring policies list --project="gpo-eng-${ENVIRONMENT:?}" --format=json |
  jq --raw-output '.[] | select(.displayName | startswith("Cedar: TEST")) | .name' |
  xargs -n 1 gcloud monitoring policies delete --quiet
```

This tests the address. It does not test whether the real alert notices a missed night.

## Run a backup now

```bash
kubernetes/cedar/oneoff/backup-now.sh "${CONTEXT:?}"
```

It worked if the last line is `the backup finished`. If the last line is `THE BACKUP FAILED`, the reason is above it.

Run one by hand:

- **Right after CiviCRM's history is imported.** After a restore from an older dump, the import has to be run again.
- **Twice for each batch of receipts:** when the batch has been issued, before anyone sends it, and again once it has been sent. Ask whoever issues receipts to tell you both times.

Before each of those two, check that the batch has got that far:

```bash
pg psql --dbname=cedar <<'SQL'
SELECT counter AS last_receipt,
  (SELECT count(*) FROM email_message WHERE status IN ('QUEUED', 'SENDING')) AS emails_waiting
FROM receipt_sequence WHERE prefix = 'GPO-';
SQL
```

- **Issued:** `last_receipt` is the same twice, a minute apart. A large batch can show an error while Cedar is still issuing it. **Refresh preview**, on the batch's first step, lists what is left to issue, but if a work item opened during the batch it lists only work items: clear them, then refresh.
- **Sent:** nothing is left under **Sending** in the batch's **Deliver** step, `emails_waiting` is 0, and every print batch is marked mailed.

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

4. Find what Cedar did after the dump:

   ```bash
   kubernetes/cedar/oneoff/compare-restored.sh "${CONTEXT:?}" "${RESTORE_DIR:?}"
   ```

   It prints the last receipt number and contributor ID in each database, and writes these to `RESTORE_DIR`:

   | File | Lists |
   |---|---|
   | `differences.txt` | Every receipt that differs. `<` lines are the restored database, `>` lines the damaged one. Contributions are shown by date and amount in cents |
   | `unknown-numbers.txt` | Receipt numbers that were given out, but that no receipt has, even in the damaged database. Someone may hold one |
   | `cancel-again.txt` | Receipts cancelled or replaced since the dump, which the restore makes valid again |
   | `changes.txt` | Everything else in Cedar's change log since the dump |
   | `held.txt` | The contributor IDs for step 11: everyone who may hold a receipt that the restored database lacks, and everyone on a receipt in `cancel-again.txt` |
   | `held-sent.txt` | The same, without those whose lost receipts Cedar had not sent |

   CiviCRM's receipts are left out unless Cedar changed them, and so is the import: step 9 brings them back.

   **If it says `THE COMPARISON DID NOT FINISH`,** read the reason and run it again. Only if the damaged database is gone or cannot be read, make the lists by hand, which misses more. Ask everyone who uses Cedar, and check the email provider's log and the printed receipts. Changes that contributors made themselves, through an emailed link, cannot be listed, so tell the CFO they are lost. Write:

   - a list for the CFO of every receipt issued, sent, cancelled, replaced, or bounced since the dump, and what else was changed;
   - `held.txt`: the contributor ID of each receipt issued, cancelled, or replaced since the dump, from its top right corner, one a line;
   - `cancel-again.txt`: the number of each receipt from before the dump that was cancelled or replaced after it, one a line, written like `GPO-00402528`. If there are none, make it empty.

5. Move both counters to the last numbers given out, or Cedar gives them to other people. Use the two numbers that step 4 printed for the damaged database. For example, `402528` when the last receipt was `GPO-00402528`:

   ```bash
   LAST_RECEIPT=<receipt>
   LAST_CONTRIBUTOR=<contributor>
   pg psql --dbname=cedar --set=ON_ERROR_STOP=1 <<SQL
   INSERT INTO receipt_sequence (prefix, counter, "updatedAt") VALUES ('GPO-', ${LAST_RECEIPT:?}, now())
   ON CONFLICT (prefix) DO UPDATE SET counter = greatest(receipt_sequence.counter, EXCLUDED.counter), "updatedAt" = now();
   SELECT counter AS last_receipt,
     setval('contact_contributor_id_seq', greatest(${LAST_CONTRIBUTOR:?}, (SELECT last_value FROM contact_contributor_id_seq))) AS last_contributor
   FROM receipt_sequence WHERE prefix = 'GPO-';
   SQL
   ```

   Stop unless it prints `INSERT 0 1` and then exactly your two numbers. A higher one means that the restored database was already past yours. Cedar's change log does not record this, so write down who did it, when, why, and both numbers.

   If you made the lists by hand, start from the highest numbers you have: any that step 4 printed, for either database, and any on your lists (`GPO-` receipt numbers only). Add 100 to the receipt number and 1,000 to the contributor ID, in case you missed some.

6. Turn on Cedar's kill switch, so that it starts without issuing, emailing, or printing receipts. The switch does not hold other emails, so this also stops every email that was waiting in the dump. Most of them have already been sent:

   ```bash
   pg psql --dbname=cedar --set=ON_ERROR_STOP=1 <<'SQL'
   INSERT INTO issuance_kill_switch (id, engaged, "engagedAt", reason, "updatedAt")
   VALUES ('singleton', true, now(), 'Restored from a backup: receipts are not accounted for', now())
   ON CONFLICT (id) DO UPDATE SET engaged = true, "engagedAt" = now(), reason = EXCLUDED.reason, "updatedAt" = now();
   UPDATE email_message SET status = 'FAILED', "statusDetail" = 'stopped: restored from a backup', "claimedAt" = NULL
   WHERE status IN ('QUEUED', 'SENDING');
   SQL
   ```

   Stop unless it prints `INSERT 0 1` and `UPDATE` with the number of emails stopped. They are listed in Cedar as failed, under **Admin > Emails**.

7. Start Cedar, which applies any newer migrations first:

   ```bash
   kubectl --context="${CONTEXT:?}" --namespace=cedar scale statefulset/cedar-app --replicas=1
   kubectl --context="${CONTEXT:?}" --namespace=cedar rollout status statefulset/cedar-app --timeout=5m
   ```

   A card payment that was still pending in the dump is confirmed with Stripe again, and its contributor gets a second payment confirmation.

8. [List the missing files](#list-missing-files), and restore them if there are any.

9. If the dump is older than the import of CiviCRM's history, run that import again (`docs/cedar/civicrm-import.md` in `gpo/cedar`). It can raise the receipt counter: `receipt sequence` in its output shows the new number. If you made the lists by hand, and it did, do step 5 again with that number plus 100. Then [run a backup](#run-a-backup-now).

10. Give the lists to the party CFO, who settles every line with Cedar's developers. Cedar's user guide (`docs/cedar/user-guide` in `gpo/cedar`) covers each action. Start with these two:

    - **Cancel every receipt in `cancel-again.txt` again.** Never reissue one instead: its contributor may already hold a replacement that Cedar has lost. Then refund again whatever was refunded since the dump, which `changes.txt` shows as `REFUNDED`.
    - **Import from Qomon** (**Admin > Sweep**), if Cedar did so before. It brings back the contributions that came from there. Enter by hand only what is still missing after it.

    Cedar refuses some of the rest while the kill switch is on:

    | Now | After step 12 |
    |---|---|
    | Cancel a receipt, and send its cancellation notice if the contributor has none | Reissue or replace a receipt |
    | Enter contributors, payments, and contributions again | Issue a receipt, or record one issued outside Cedar |
    | Correct a contribution that has no valid receipt. If it has one, cancel that first | Email or print receipts |

    Add these contributor IDs to `held.txt`, one a line:

    - whoever holds a number in `unknown-numbers.txt`, once you have found out;
    - the new ID of each contributor who was added after the dump and has to be entered again.

    Payments can be marked reviewed only one at a time. If a whole batch was lost before it was sent, and the CFO confirms that nobody was given those receipts, add those IDs to `held-sent.txt` and use it in step 11 instead. Cedar then issues the unsent receipts again, under new numbers.

11. Hold the contributions whose receipts were lost, or Cedar issues a second receipt for them. Do this right before step 12, after everything in the **Now** column:

    ```bash
    kubernetes/cedar/oneoff/hold-payments.sh "${CONTEXT:?}" "${RESTORE_DIR:?}/held.txt"
    ```

    It marks their payments as not reviewed, as **Remove review** does in Cedar. Until someone marks a payment reviewed again, Cedar refuses every receipt for it, and every batch that would include it. Importing a payment file whose rows say `reviewed` also marks them, so do not import one until step 12 is done.

    If it stops with an error, it has changed nothing. Cancel the receipts it names, or correct their numbers in `cancel-again.txt`, and run it again.

    It also lists each `contributor_not_in_cedar`. Expect only the old IDs of contributors who were added after the dump. For any of them not entered again yet, do not mark their payments reviewed until their receipts are settled.

12. When the CFO agrees, turn the kill switch off in Cedar, under **Admin > Kill switch**, and do what had to wait. Three things still need care:

    - **Held payments.** The contributor may already have a receipt that Cedar does not know about. Settle one contributor at a time: mark the payments reviewed, then immediately do what the CFO decided:
      - issue a new receipt, and tell the contributor that it cancels and replaces the one they have; or
      - record the receipt they have as one issued outside Cedar. This works only if that receipt covers one contribution, and Cedar has no screen for it: a developer sends `receiptNumber`, `issueDate` (the date on the receipt), and `reason` to `POST /contributions/<id>/receipts/foreign`. Cedar refuses the number as printed, but accepts its digits without `GPO-`.
    - **Receipts already emailed or mailed.** Cedar shows the ones sent since the dump as not sent, and the next **Send emails** or print batch sends them again, with the same numbers. In `differences.txt`, they are `f` under `delivered` on the `<` line, and `t` on the `>` line.
    - **Other emails sent since the dump.** Cedar does not know about those pre-checks, update links, and cancellation notices either, so doing one of those steps again sends them again.

13. `cedar_damaged` holds the only copy of everything entered or changed after the dump, including changes to ridings and holidays, which Cedar does not log. Once all of it is back in Cedar or settled, and Cedar has been checked:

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
