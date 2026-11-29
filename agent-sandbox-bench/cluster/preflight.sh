#!/usr/bin/env bash
# Update gcloud and check that everything the bench needs exists before any resource is created.
# Writes results/preflight.txt. Read-only against the project (no resource is created).
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_GKE_VERSION

OUT="$(results_dir)/preflight.txt"
MIN_GCLOUD=594

if ! gcloud components update --quiet; then
  if [[ "$(command -v gcloud)" == */homebrew/* || "$(command -v gcloud)" == */Caskroom/* ]]; then
    echo "gcloud is managed by Homebrew; run: brew upgrade --cask google-cloud-sdk" >&2
  else
    echo "gcloud components update failed" >&2
  fi
  exit 1
fi

{
  echo "# preflight"
  echo "# date (UTC): $(date -u +%FT%TZ)"
  echo "# region: $GKE_LOCATION"
  ver=$(gcloud version --format 'value("Google Cloud SDK")')
  echo "gcloud: $ver"
} >"$OUT"

ver=$(gcloud version --format 'value("Google Cloud SDK")')
if ((${ver%%.*} < MIN_GCLOUD)); then
  echo "gcloud $ver is older than $MIN_GCLOUD" | tee -a "$OUT" >&2
  exit 1
fi

check_flag() { # check_flag <help-text-file> <command label> <flag>
  if grep -q -- "$3" "$1"; then echo "flag $2 $3: present"; else echo "flag $2 $3: absent"; fi
}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
gcloud container clusters create-auto --help >"$tmp/create" 2>&1 || true
gcloud container clusters update --help >"$tmp/update" 2>&1 || true
gcloud beta container clusters create-auto --help >"$tmp/bcreate" 2>&1 || true
gcloud beta container clusters update --help >"$tmp/bupdate" 2>&1 || true
{
  for f in --enable-pod-snapshots --enable-fqdn-network-policy --enable-dataplane-v2-flow-observability \
    --enable-agent-sandbox --cluster-scale-to-zero-delay; do
    check_flag "$tmp/create" create-auto "$f"
    check_flag "$tmp/update" update "$f"
    check_flag "$tmp/bcreate" "beta create-auto" "$f"
    check_flag "$tmp/bupdate" "beta update" "$f"
  done
} >>"$OUT"

gcloud container get-server-config --location "$GKE_LOCATION" --project "$GCP_PROJECT_ID" \
  --format json >"$tmp/server" 2>/dev/null
valid=$(jq -r --arg v "$BENCH_GKE_VERSION" \
  '[.validMasterVersions[]?, (.channels[]? | select(.channel=="RAPID") | .validVersions[]?)] | index($v) != null' \
  "$tmp/server")
echo "rapid default: $(jq -r '.channels[] | select(.channel=="RAPID") | .defaultVersion' "$tmp/server")" >>"$OUT"
echo "BENCH_GKE_VERSION $BENCH_GKE_VERSION valid: $valid" >>"$OUT"

for api in container.googleapis.com storage.googleapis.com; do
  if gcloud services list --enabled --project "$GCP_PROJECT_ID" --filter "config.name=$api" \
    --format 'value(config.name)' | grep -qx "$api"; then
    echo "api $api: enabled" >>"$OUT"
  else
    echo "api $api: disabled" >>"$OUT"
  fi
done

cat "$OUT"
if [[ "$valid" != true ]]; then
  echo "BENCH_GKE_VERSION $BENCH_GKE_VERSION is not a valid version in $GKE_LOCATION" >&2
  exit 1
fi
