#!/usr/bin/env bash
# PRODUCTION on Cloud Run: the app + a bucket mounted as the data folder, with a nightly backup job.
# Scales to zero; max ONE instance, because the app keeps db.json in memory and the mount has no file locking.
#
#   PROJECT=<id> ./deploy/cloudrun.sh setup <env-file>  # one time: APIs, image repo, bucket, service accounts.
#                                                       # <env-file> has ADMIN_PASSWORD and SESSION_SECRET (never commit it).
#   PROJECT=<id> ./deploy/cloudrun.sh deploy            # build + deploy the code (settings and data are kept)
#   PROJECT=<id> ./deploy/cloudrun.sh backup-setup      # create/refresh the nightly backup job (after a deploy)
#   PROJECT=<id> ./deploy/cloudrun.sh backup-now        # run one backup and wait for it
#   PROJECT=<id> ./deploy/cloudrun.sh logs
#
# Deploy when nobody is writing: the old and new revision can overlap for a moment.
# Restore: stop writes, unpack a backup and `gcloud storage rsync -r` it into gs://<id>-barry-data, then deploy.
set -euo pipefail

PROJECT="${PROJECT:?set PROJECT=<gcp project id>}"
REGION="${REGION:-asia-east1}"
SERVICE=barry
REPO=barry
DATA="${PROJECT}-barry-data"
BACKUPS="${PROJECT}-barry-backups" # already has a 30-day delete rule
SA="barry-run@$PROJECT.iam.gserviceaccount.com"
BACKUP_SA="barry-backup@$PROJECT.iam.gserviceaccount.com"
IMAGE="$REGION-docker.pkg.dev/$PROJECT/$REPO/barry:latest"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MOUNT_OPTS="uid=1000;gid=1000;implicit-dirs"

g() { gcloud --project="$PROJECT" "$@"; }

build() {
  g auth configure-docker "$REGION-docker.pkg.dev" --quiet
  docker buildx build --pull --platform linux/amd64 --provenance=false -t "$IMAGE" --push "$ROOT"
}

deploy() {
  g run deploy "$SERVICE" --region="$REGION" --image="$IMAGE" --service-account="$SA" \
    --allow-unauthenticated --port=3000 --execution-environment=gen2 \
    --min-instances=0 --max-instances=1 --max=1 --cpu-throttling --cpu-boost --cpu=1 --memory=1Gi \
    --clear-volumes --clear-volume-mounts \
    --add-volume="name=data,type=cloud-storage,bucket=$DATA,mount-options=$MOUNT_OPTS" \
    --add-volume-mount=volume=data,mount-path=/app/data "$@"
}

case "${1:-}" in
  setup)
    ENVSRC="${2:?usage: setup <env-file>}"
    g services enable run.googleapis.com artifactregistry.googleapis.com iam.googleapis.com cloudscheduler.googleapis.com
    g artifacts repositories describe "$REPO" --location="$REGION" >/dev/null 2>&1 ||
      g artifacts repositories create "$REPO" --location="$REGION" --repository-format=docker
    # Old images are removed automatically: only the 3 newest are kept.
    POLICY="$(mktemp)"
    echo '[{"name":"delete-all","action":{"type":"Delete"},"condition":{"tagState":"ANY"}},{"name":"keep-newest","action":{"type":"Keep"},"mostRecentVersions":{"keepCount":3}}]' > "$POLICY"
    g artifacts repositories set-cleanup-policies "$REPO" --location="$REGION" --policy="$POLICY" --no-dry-run
    rm -f "$POLICY"
    g storage buckets describe "gs://$DATA" >/dev/null 2>&1 ||
      g storage buckets create "gs://$DATA" --location="$REGION" --uniform-bucket-level-access --public-access-prevention --soft-delete-duration=7d
    for name in barry-run barry-backup; do
      g iam service-accounts describe "$name@$PROJECT.iam.gserviceaccount.com" >/dev/null 2>&1 || g iam service-accounts create "$name"
    done
    sleep 20 # new service accounts take a moment to be usable
    g storage buckets add-iam-policy-binding "gs://$DATA" --member="serviceAccount:$SA" --role=roles/storage.objectAdmin >/dev/null
    g storage buckets add-iam-policy-binding "gs://$DATA" --member="serviceAccount:$BACKUP_SA" --role=roles/storage.objectViewer >/dev/null
    g storage buckets add-iam-policy-binding "gs://$BACKUPS" --member="serviceAccount:$BACKUP_SA" --role=roles/storage.objectUser >/dev/null
    build
    WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
    (umask 077
      node -e 'const fs=require("fs");const env=Object.fromEntries(fs.readFileSync(process.argv[1],"utf8").split("\n").filter(l=>/^[A-Z_]+=/.test(l)).map(l=>[l.slice(0,l.indexOf("=")),l.slice(l.indexOf("=")+1)]));const out={HSTS:"1"};for(const k of ["ADMIN_PASSWORD","SESSION_SECRET"]){if(!env[k])throw new Error(k+" missing");out[k]=env[k]}fs.writeFileSync(process.argv[2],JSON.stringify(out))' "$ENVSRC" "$WORK/env.yaml")
    deploy --env-vars-file="$WORK/env.yaml"
    ;;
  deploy)
    build
    deploy
    ;;
  backup-setup)
    g run jobs deploy barry-backup --region="$REGION" --image="$IMAGE" --service-account="$BACKUP_SA" \
      --cpu=1 --memory=512Mi --max-retries=1 --task-timeout=600 \
      --clear-volumes --clear-volume-mounts \
      --add-volume="name=data,type=cloud-storage,bucket=$DATA,readonly=true,mount-options=$MOUNT_OPTS" \
      --add-volume-mount=volume=data,mount-path=/app/data \
      --add-volume="name=backup,type=cloud-storage,bucket=$BACKUPS,mount-options=$MOUNT_OPTS" \
      --add-volume-mount=volume=backup,mount-path=/backup \
      --command=sh --args='^#^-c#set -e; f=/backup/barry/barry-data-$(date -u +%F_%H%M).tar.gz; tar czf "$f" -C /app/data .; tar tzf "$f" >/dev/null; echo "backup ok: $f"'
    g run jobs add-iam-policy-binding barry-backup --region="$REGION" --member="serviceAccount:$BACKUP_SA" --role=roles/run.invoker >/dev/null
    VERB=create
    g scheduler jobs describe barry-backup-nightly --location="$REGION" >/dev/null 2>&1 && VERB=update
    g scheduler jobs "$VERB" http barry-backup-nightly --location="$REGION" --schedule="0 3 * * *" --time-zone=Etc/UTC \
      --http-method=POST --uri="https://run.googleapis.com/v2/projects/$PROJECT/locations/$REGION/jobs/barry-backup:run" \
      --oauth-service-account-email="$BACKUP_SA"
    ;;
  backup-now)
    g run jobs execute barry-backup --region="$REGION" --wait
    ;;
  logs)
    g run services logs read "$SERVICE" --region="$REGION" --limit=100
    ;;
  *)
    echo "Usage: PROJECT=<id> $0 setup <env-file>|deploy|backup-setup|backup-now|logs" >&2
    exit 1
    ;;
esac
