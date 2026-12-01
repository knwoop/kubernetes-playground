#!/usr/bin/env bash
# Delete everything the bench created and prove it with gcloud (results/cleanup.txt).
#   bucket (its IAM bindings, including the measurement 1 principal binding, go with it)
#   cluster sandbox-bench (only with CONFIRM_DELETE_CLUSTER=yes, after the owner approves)
# Other clusters and their disks are listed, never modified.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER BENCH_BUCKET

RES="$(results_dir)"
OUT="$RES/cleanup.txt"
P=(--project "$GCP_PROJECT_ID")

# Final cost before the cluster disappears.
final_cost=$(bash "$BENCH_DIR/bin/cost-estimate.sh" 2>&1 || true)

if gcloud storage buckets describe "gs://$BENCH_BUCKET" "${P[@]}" >/dev/null 2>&1; then
  gcloud storage buckets get-iam-policy "gs://$BENCH_BUCKET" "${P[@]}" --format json |
    jq -r '.bindings[] | "\(.role) members=\(.members | length)"' >"$RES/cleanup-bucket-iam-before.txt"
  gcloud storage rm -r "gs://$BENCH_BUCKET" "${P[@]}" --quiet
fi

if gcloud container clusters describe "$BENCH_CLUSTER" --location "$GKE_LOCATION" "${P[@]}" >/dev/null 2>&1; then
  [[ "${CONFIRM_DELETE_CLUSTER:-}" == yes ]] || {
    echo "cluster $BENCH_CLUSTER still exists; rerun with CONFIRM_DELETE_CLUSTER=yes after approval" >&2
    exit 1
  }
  gcloud container clusters delete "$BENCH_CLUSTER" --location "$GKE_LOCATION" "${P[@]}" --quiet
fi

run() { # run <description> <cmd...>: record the command (project redacted) and its output
  local d="$1"
  shift
  echo
  echo "## $d"
  echo "\$ ${*//$GCP_PROJECT_ID/<project>}"
  "$@" 2>&1 | sed "s/$GCP_PROJECT_ID/<project>/g"
}
{
  echo "# cleanup"
  echo "# date (UTC): $(date -u +%FT%TZ)"
  echo "# region: $GKE_LOCATION"
  run "clusters (sandbox-bench must be absent; other clusters unchanged)" \
    gcloud container clusters list "${P[@]}" --format 'table(name,location,status,currentNodeCount)'
  run "disks from sandbox-bench" gcloud compute disks list "${P[@]}" --filter "name~gke-sandbox-bench" --format 'table(name,zone,sizeGb)'
  run "PVC disks of other clusters (listed only)" gcloud compute disks list "${P[@]}" --filter "name~^pvc-" --format 'table(name,zone,sizeGb,users.basename())'
  run "forwarding rules" gcloud compute forwarding-rules list "${P[@]}" --format 'table(name,region,IPAddress)'
  run "addresses" gcloud compute addresses list "${P[@]}" --format 'table(name,region,address,status)'
  run "firewall rules from sandbox-bench" gcloud compute firewall-rules list "${P[@]}" --filter "name~gke-sandbox-bench" --format 'table(name,network)'
  run "bench bucket" gcloud storage buckets list "${P[@]}" --filter "name=$BENCH_BUCKET" --format 'value(name)'
  run "Artifact Registry repositories in $GKE_LOCATION (none were created by the bench)" \
    gcloud artifacts repositories list "${P[@]}" --location "$GKE_LOCATION" --format 'table(name.basename(),format)'
  echo
  echo "## bench bucket IAM before deletion (roles, member counts)"
  cat "$RES/cleanup-bucket-iam-before.txt" 2>/dev/null || echo "(bucket already absent)"
  echo
  echo "## final cost estimate"
  echo "$final_cost"
} | tee "$OUT"

count() { "$@" 2>/dev/null | grep -c . || true; }
n_cluster=$(count gcloud container clusters list "${P[@]}" --filter "name=$BENCH_CLUSTER" --format 'value(name)')
n_disk=$(count gcloud compute disks list "${P[@]}" --filter "name~gke-sandbox-bench" --format 'value(name)')
n_fw=$(count gcloud compute firewall-rules list "${P[@]}" --filter "name~gke-sandbox-bench" --format 'value(name)')
n_fr=$(count gcloud compute forwarding-rules list "${P[@]}" --filter "description~sandbox-bench" --format 'value(name)')
n_bucket=$(count gcloud storage buckets list "${P[@]}" --filter "name=$BENCH_BUCKET" --format 'value(name)')
total=$((n_cluster + n_disk + n_fw + n_fr + n_bucket))
{
  echo
  echo "## residual sandbox-bench resources"
  echo "cluster=$n_cluster disks=$n_disk firewall_rules=$n_fw forwarding_rules=$n_fr bucket=$n_bucket"
  echo "sandbox-bench resources left: $total"
} | tee -a "$OUT"
((total == 0))
