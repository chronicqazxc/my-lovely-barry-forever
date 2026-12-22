# Running and deploying Barry's site (Google Cloud Run)

Live at https://barry.waynehsiao.app since 2026-12-22. Read this file before you change anything in the cloud.
Commands below run from the repository root.

```bash
export PROJECT=my-lovely-barry-2026     # region: asia-east1
```

## Architecture

```
visitor -> barry.waynehsiao.app
             (DNS CNAME ghs.googlehosted.com, in project mahjong-game-506308)
        -> Cloud Run domain mapping (Google-managed HTTPS certificate)
        -> Cloud Run service "barry" (this Express app, 0 or 1 instance)
        -> bucket <PROJECT>-barry-data, mounted at /app/data (db.json + uploads/)

Cloud Scheduler "barry-backup-nightly" (03:00 UTC)
        -> Cloud Run job "barry-backup" -> gs://<PROJECT>-barry-backups/barry/*.tar.gz
```

| Resource (project `my-lovely-barry-2026`) | Name |
| --- | --- |
| Cloud Run service / job | `barry` / `barry-backup` |
| Scheduler job | `barry-backup-nightly` |
| Data bucket | `my-lovely-barry-2026-barry-data` (7-day soft delete) |
| Backup bucket | `my-lovely-barry-2026-barry-backups` (deleted after 30 days, then 7-day soft delete) |
| Image repository | Artifact Registry `barry` (keeps the 3 newest images) |
| Service accounts | `barry-run`, `barry-backup` |
| Test copy (optional) | service, repository `barry-test`; bucket `...-barry-test-data`; account `barry-test-run` |

The service has these env vars: `ADMIN_PASSWORD`, `SESSION_SECRET`, `HSTS=1` (and `RESTART`, only used to force a new revision).
The local copy of the secrets is `.env.production` in the main checkout (git-ignored). Never commit it.

## DNS: do not delete project `mahjong-game-506308`

**Warning:** the DNS zone `waynehsiao-app` and the domain registrations of `waynehsiao.app` and `waynehsiao.dev` are in the
old project `mahjong-game-506308` (display name `wayne-dns`). If you delete it, the site and the domains stop working.
The record for this site is `barry.waynehsiao.app. CNAME ghs.googlehosted.com.` (TTL 300).

## Deploy

**Caution:** deploy when nobody is writing. The old and the new revision overlap for a moment, so one comment can be lost.

```bash
./deploy/cloudrun.sh deploy        # builds linux/amd64 on your computer (needs Docker), pushes, deploys
./deploy/cloudrun.sh backup-setup  # only if the backup job must use the new image or its settings changed
./deploy/cloudrun.sh logs
```

`deploy` keeps the env vars and the data. After a deploy, open the site, one photo and one video.

## Backups

The job runs each night at 03:00 UTC and writes `barry/barry-data-<date>_<time>.tar.gz` (`db.json` + `uploads/`).

**Warning:** backups are deleted after 30 days. If the job fails for 30 days, no backup is left. Nothing sends an alert.
Check once a month, and keep a copy on your computer from time to time.

```bash
gcloud storage ls -l "gs://$PROJECT-barry-backups/barry/" | tail -5
./deploy/cloudrun.sh backup-now
gcloud storage cp "gs://$PROJECT-barry-backups/barry/<file>.tar.gz" ~/barry-backup.tar.gz
```

## Restore

**Warning:** a restore replaces all current data. Changes made after the backup are lost.
The app holds `db.json` in memory, so block visitors first and start a new revision afterwards.
These steps have not been rehearsed on Cloud Run.

```bash
./deploy/cloudrun.sh backup-now                       # keep the current state
gcloud --project=$PROJECT run services update barry --region=asia-east1 --ingress=internal   # site goes offline
dir=$(mktemp -d)
gcloud storage cp "gs://$PROJECT-barry-backups/barry/<file>.tar.gz" "$dir/b.tar.gz"
mkdir "$dir/data" && tar xzf "$dir/b.tar.gz" -C "$dir/data"
gcloud storage rsync -r --delete-unmatched-destination-objects "$dir/data" "gs://$PROJECT-barry-data"
gcloud --project=$PROJECT run services update barry --region=asia-east1 --update-env-vars=RESTART=$(date +%s)
gcloud --project=$PROJECT run services update barry --region=asia-east1 --ingress=all
```

## Admin password

Change it in the admin (header **Password** button). It is stored hashed in `db.json`.
Until then, the env var `ADMIN_PASSWORD` is the password.

Forgot it? Block visitors with the `--ingress=internal` command above. Then:

```bash
dir=$(mktemp -d)
gcloud storage cp "gs://$PROJECT-barry-data/db.json" "$dir/db.json"
DATA_DIR="$dir" node server/reset-admin-password.js
gcloud storage cp "$dir/db.json" "gs://$PROJECT-barry-data/db.json"
```

Then run the `RESTART` and `--ingress=all` commands above.

## Limits

- **One instance only** (`--max-instances=1`). The app keeps `db.json` in memory and the bucket mount has no file locks.
  A second instance overwrites data. Do not raise this value.
- A deploy can lose one comment that arrives during the switch (see Deploy).
- **Cold start:** after an idle period, the first request takes about 1.7 s (measured on the test copy).
- Rate limits are in memory. They reset each time the instance stops.
- Do not edit files in the data bucket while the service runs: the next write replaces `db.json`.

## Cost

Estimate, not yet checked against a bill: **less than US$1 per month** (about 150 JPY or less).
Cloud Run, the job, the scheduler and the images fit in the free allowances at this traffic.
The main charges are network traffic to visitors and less than 1 GB of storage.
The DNS zones in `wayne-dns` cost about 60 JPY per month more. Domain renewal is separate.
The budget alert is 2,500 JPY per month. The old VM cost about US$10 per month.

## Test copy

A copy on its own URL with a copy of the newest backup, hidden from search engines. It does not change production.

```bash
./deploy/cloudrun-test.sh up        # create or refresh
./deploy/cloudrun-test.sh password  # show the test admin password
./deploy/cloudrun-test.sh down      # remove everything the script created
```

## Why Cloud Run (decided 2026-12-22)

- The site has little traffic. A VM and its static IP cost money all month, about US$10.
- Cloud Run stops when idle, so the compute cost is near zero.
- A mounted bucket keeps the JSON-file store. The app needs no database and no rewrite.
- The service stays in `asia-east1`, near most visitors. A US VM trial (2026-10-11) loaded photos 3-4x slower from Taiwan.
- Accepted costs: cold start, one instance, and the small risk during a deploy.

## New setup from zero

1. Create the backup bucket with a 30-day delete rule (`gcp-setup.sh` shows the commands; do not run the whole script).
2. `./deploy/cloudrun.sh setup .env.production`
3. Copy data into the data bucket (see Restore), then `./deploy/cloudrun.sh backup-setup`.
4. Map the domain: `gcloud beta run domain-mappings create --service=barry --domain=barry.waynehsiao.app --region=asia-east1 --project=$PROJECT`
   (the Google account must have verified the domain).
5. Set the DNS record in `mahjong-game-506308` to the CNAME above.

## Retired: the VM setup

**Retired on 2026-12-22.** The VM `barry-server`, its disk and the static IP `barry-ip` are deleted.
`gcp-setup.sh`, `deploy.sh`, `vm-startup.sh`, `backup.sh`, `docker-compose.yml` and `Caddyfile` stay only to rebuild a VM.
`docker compose up --build` also still works as a local test.

### Rebuild the VM from a backup (only if Cloud Run is not usable)

**Warning:** these steps create billable resources (about US$10 per month). The new VM gets a new IP address.

1. `./deploy/gcp-setup.sh`, and note the IP address that it prints.
2. In `.env.production`, check `ADMIN_PASSWORD`, `SESSION_SECRET`, `DOMAIN`, `BUCKET`. Then `./deploy/deploy.sh env`.
3. Block visitors on Cloud Run (`--ingress=internal`), then `./deploy/cloudrun.sh backup-now`.
4. In `mahjong-game-506308`, replace the CNAME `barry` with an A record to the new IP.
5. `./deploy/deploy.sh`
6. Restore the newest backup on the VM:
   ```bash
   gcloud storage cp gs://<BUCKET>/barry/<file>.tar.gz /tmp/restore.tar.gz
   cd ~/barry && sudo docker compose stop barry
   sudo docker run --rm -v barry_barry_data:/data -v /tmp:/in alpine sh -c 'rm -rf /data/* && tar xzf /in/restore.tar.gz -C /data && chown -R 1000:1000 /data'
   sudo docker compose start barry
   ```
7. `./deploy/deploy.sh backup-install`
8. Pause `barry-backup-nightly`, so it does not archive the unused data bucket.

**Warning:** never run `docker compose down -v`, `docker volume rm` or `docker system prune --volumes` on such a VM.
They delete the data.
