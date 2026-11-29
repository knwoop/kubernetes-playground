#!/usr/bin/env bash
# Idempotently create the bench Autopilot cluster, then enable FQDN network policy right away
# (Autopilot can enable it only on an existing cluster, and nodes enforce it only after they restart).
# Writes results/fqdn-enabled-at.txt and results/cluster.txt.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER BENCH_GKE_VERSION

RES="$(results_dir)"
gc=(--location "$GKE_LOCATION" --project "$GCP_PROJECT_ID")

if ! gcloud container clusters describe "$BENCH_CLUSTER" "${gc[@]}" >/dev/null 2>&1; then
  gcloud container clusters create-auto "$BENCH_CLUSTER" "${gc[@]}" \
    --release-channel rapid --cluster-version "$BENCH_GKE_VERSION" \
    --enable-pod-snapshots --enable-dataplane-v2-flow-observability
fi

fqdn=$(gcloud container clusters describe "$BENCH_CLUSTER" "${gc[@]}" \
  --format 'value(networkConfig.enableFqdnNetworkPolicy)')
if [[ "$fqdn" != True ]]; then
  gcloud container clusters update "$BENCH_CLUSTER" "${gc[@]}" --enable-fqdn-network-policy
  date -u +%FT%TZ >"$RES/fqdn-enabled-at.txt" # node restart is checked against this later
fi

get_credentials
kubectl get nodes

{
  env_header cluster
  gcloud container clusters describe "$BENCH_CLUSTER" "${gc[@]}" --format json | jq '{
    createTime,
    currentMasterVersion,
    releaseChannel: .releaseChannel.channel,
    autopilot: .autopilot.enabled,
    privateNodes: (.networkConfig.defaultEnablePrivateNodes // .privateClusterConfig.enablePrivateNodes // false),
    datapathProvider: .networkConfig.datapathProvider,
    fqdnNetworkPolicy: .networkConfig.enableFqdnNetworkPolicy,
    flowObservability: .monitoringConfig.advancedDatapathObservabilityConfig,
    podSnapshot: (.podSnapshotConfig // .addonsConfig.podSnapshotConfig // null),
    workloadPool: (.workloadIdentityConfig.workloadPool | if . then "set" else null end),
    dnsConfig: .networkConfig.dnsConfig
  }'
  echo "fqdn enabled at: $(cat "$RES/fqdn-enabled-at.txt" 2>/dev/null || echo unknown)"
} | tee "$RES/cluster.txt"
