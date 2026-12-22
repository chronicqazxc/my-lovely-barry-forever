#!/usr/bin/env bash
# TEST copy of the site on Cloud Run, with a bucket mounted as the data folder. It does not touch the VM,
# the static IP, DNS or the backup bucket (the backup is only read).
#
#   PROJECT=<id> ./deploy/cloudrun-test.sh up       # create/refresh: copy the latest backup, build, deploy
#   PROJECT=<id> ./deploy/cloudrun-test.sh deploy   # build + deploy code only (keeps the test data and password)
#   PROJECT=<id> ./deploy/cloudrun-test.sh password # show the test admin password
#   PROJECT=<id> ./deploy/cloudrun-test.sh down     # remove everything this script created
set -euo pipefail

PROJECT="${PROJECT:?set PROJECT=<gcp project id>}"
REGION="${REGION:-asia-east1}"
SERVICE=barry-test
REPO=barry-test
BUCKET="${PROJECT}-barry-test-data"
SA_NAME=barry-test-run
SA="$SA_NAME@$PROJECT.iam.gserviceaccount.com"
BACKUPS="gs://${PROJECT}-barry-backups/barry"
IMAGE="$REGION-docker.pkg.dev/$PROJECT/$REPO/barry:test"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

g() { gcloud --project="$PROJECT" "$@"; }

build() {
  g auth configure-docker "$REGION-docker.pkg.dev" --quiet
  docker buildx build --pull --platform linux/amd64 --provenance=false -t "$IMAGE" --push "$ROOT"
}

# Extra arguments (the env file on first deploy) are passed to `gcloud run deploy`.
deploy() {
  g run deploy "$SERVICE" --region="$REGION" --image="$IMAGE" --service-account="$SA" \
    --allow-unauthenticated --port=3000 --execution-environment=gen2 \
    --min-instances=0 --max-instances=1 --max=1 --cpu-throttling --cpu-boost --cpu=1 --memory=512Mi \
    --clear-volumes --clear-volume-mounts \
    --add-volume="name=data,type=cloud-storage,bucket=$BUCKET,mount-options=uid=1000;gid=1000;implicit-dirs" \
    --add-volume-mount=volume=data,mount-path=/app/data "$@"
}

case "${1:-}" in
  up)
    g services enable run.googleapis.com artifactregistry.googleapis.com iam.googleapis.com
    g artifacts repositories describe "$REPO" --location="$REGION" >/dev/null 2>&1 ||
      g artifacts repositories create "$REPO" --location="$REGION" --repository-format=docker
    g storage buckets describe "gs://$BUCKET" >/dev/null 2>&1 ||
      g storage buckets create "gs://$BUCKET" --location="$REGION" --uniform-bucket-level-access --public-access-prevention --soft-delete-duration=0
    g iam service-accounts describe "$SA" >/dev/null 2>&1 || { g iam service-accounts create "$SA_NAME"; sleep 20; }
    g storage buckets add-iam-policy-binding "gs://$BUCKET" --member="serviceAccount:$SA" --role=roles/storage.objectAdmin >/dev/null

    # Copy of the newest backup -> test bucket. The production admin password hash is removed from the copy.
    WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
    mkdir "$WORK/data"
    LATEST="$(g storage ls "$BACKUPS/*.tar.gz" | sort | tail -1)"
    echo "==> Using $LATEST"
    g storage cp "$LATEST" "$WORK/backup.tar.gz"
    tar xzf "$WORK/backup.tar.gz" -C "$WORK/data"
    node -e 'const fs=require("fs"),f=process.argv[1];const d=JSON.parse(fs.readFileSync(f));delete d.settings.admin;fs.writeFileSync(f,JSON.stringify(d,null,2))' "$WORK/data/db.json"
    rm -f "$WORK/data/db.json.tmp"
    g storage rsync --recursive --delete-unmatched-destination-objects "$WORK/data" "gs://$BUCKET"

    build
    ENVFILE="$WORK/env.yaml"
    (umask 077; printf 'ADMIN_PASSWORD: "%s"\nSESSION_SECRET: "%s"\nNOINDEX: "1"\n' "$(openssl rand -hex 12)" "$(openssl rand -hex 32)" > "$ENVFILE")
    deploy --env-vars-file="$ENVFILE"
    ;;
  deploy)
    build
    deploy
    ;;
  password)
    g run services describe "$SERVICE" --region="$REGION" --format=json |
      node -e 'const s=JSON.parse(require("fs").readFileSync(0));console.log(s.spec.template.spec.containers[0].env.find(e=>e.name==="ADMIN_PASSWORD").value)'
    ;;
  down)
    g run services delete "$SERVICE" --region="$REGION" --quiet || true
    g storage rm --recursive "gs://$BUCKET" || true
    g artifacts repositories delete "$REPO" --location="$REGION" --quiet || true
    g iam service-accounts delete "$SA" --quiet || true
    echo "==> Test copy removed. The enabled APIs stay on (they cost nothing)."
    ;;
  *)
    echo "Usage: PROJECT=<id> $0 up|deploy|password|down" >&2
    exit 1
    ;;
esac
