#!/usr/bin/env bash
# Grant the two bucket roles Pod snapshots need with tokenSource federatedP4SA.
# Run only after the owner approves: CONFIRM_IAM=yes bash m3-snapshot/setup-iam.sh
#   service-<number>@gcp-sa-gkenode.iam.gserviceaccount.com          roles/storage.admin
#   service-<number>@container-engine-robot.iam.gserviceaccount.com  roles/storage.objectUser
# (without the second one, deleted PodSnapshots stay Terminating)
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID BENCH_BUCKET
[[ "${CONFIRM_IAM:-}" == yes ]] || { echo "set CONFIRM_IAM=yes after the owner approves" >&2; exit 1; }

num=$(gcloud projects describe "$GCP_PROJECT_ID" --format 'value(projectNumber)')
gcloud storage buckets add-iam-policy-binding "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" \
  --member "serviceAccount:service-$num@gcp-sa-gkenode.iam.gserviceaccount.com" \
  --role roles/storage.admin >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" \
  --member "serviceAccount:service-$num@container-engine-robot.iam.gserviceaccount.com" \
  --role roles/storage.objectUser >/dev/null
echo "granted roles/storage.admin (gkenode service agent) and roles/storage.objectUser (container-engine-robot) on the bench bucket"
