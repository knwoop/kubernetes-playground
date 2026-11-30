#!/usr/bin/env bash
# Measurement 1: what a sandbox sees from inside.
#
#   1 Sandbox from a template (default Managed policy): full probe
#   2 plain gVisor Pod with automountServiceAccountToken: true: probe + token dir
#   3 the same spec as a Sandbox: denied by the secure-sandbox policy
#   4 default policy: metadata server
#   5 metadata allowed, no IAM: email / token / project-id / storage status
#   6 metadata allowed, objectViewer on the bench bucket: storage status again
#
# Creating the bucket and granting IAM need the owner's explicit yes:
#   CONFIRM_BUCKET=yes CONFIRM_IAM=yes bash m1-visibility/run.sh
# Values of tokens, emails and the project are never written; only status, lengths and shapes.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER BENCH_BUCKET PROBE_SCRIPT

HERE="$BENCH_DIR/m1-visibility"
RES="$(results_dir)"
NS=bench-m1
get_credentials
[[ -r "$PROBE_SCRIPT" ]] || { echo "PROBE_SCRIPT is not readable" >&2; exit 1; }

# --- bucket (shared with measurement 3) ---
if ! gcloud storage buckets describe "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" >/dev/null 2>&1; then
  [[ "${CONFIRM_BUCKET:-}" == yes ]] || { echo "bucket missing; rerun with CONFIRM_BUCKET=yes after approval" >&2; exit 1; }
  gcloud storage buckets create "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" \
    --location "$GKE_LOCATION" --uniform-bucket-level-access \
    --enable-hierarchical-namespace --soft-delete-duration=0d
fi

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$HERE/template.yaml"

claim() { # claim <name> <pool>: create a claim and print its Pod name once exec works
  # shellcheck disable=SC2016 # envsubst takes the literal variable list
  CLAIM="$1" POOL="$2" envsubst_apply "$HERE/claim.yaml" '${CLAIM} ${POOL}' >/dev/null
  wait_claim_pod "$NS" "$1" 900
}

extra_probe() { # extra sections the shared probe does not cover
  local pod="$1" node
  node=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')
  printf '\n=== node (cluster side)\n'
  echo "node kernelVersion: $(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.kernelVersion}')"
  echo "node runtime label: $(kubectl get node "$node" -o jsonpath='{.metadata.labels.sandbox\.gke\.io/runtime}')"
  echo "pod runtimeClassName: $(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.spec.runtimeClassName}')"
  printf '\n=== service account token dir (names only)\n'
  # shellcheck disable=SC2016 # expands inside the Pod
  kubectl -n "$NS" exec "$pod" -- sh -c \
    'd=/var/run/secrets/kubernetes.io/serviceaccount; if [ -d "$d" ]; then echo "dir: present"; ls -1A "$d"; else echo "dir: absent"; fi'
  printf '\n=== env var names (values not shown)\n'
  kubectl -n "$NS" exec "$pod" -- sh -c 'env | cut -d= -f1 | sort'
}

# --- 1: Sandbox with the default policy ---
pod=$(claim m1-probe probe)
{
  env_header "m1 probe: Sandbox via SandboxTemplate, default Managed policy"
  echo "# how: kubectl exec <pod> -- sh -s < PROBE_SCRIPT"
  kubectl -n "$NS" exec -i "$pod" -- sh -s <"$PROBE_SCRIPT" 2>&1 || true
  extra_probe "$pod"
} >"$RES/probe-agent-sandbox.txt"

# --- 4: metadata server under the default policy ---
{
  env_header "m1 metadata"
  echo "## row 4: default Managed policy (169.254.0.0/16 excluded)"
  kubectl -n "$NS" exec -i "$pod" -- env BUCKET="$BENCH_BUCKET" sh -s <"$HERE/metadata-check.sh" 2>&1 || true
} >"$RES/m1-metadata.txt"
kubectl -n "$NS" delete sandboxclaim m1-probe --wait=false

# --- 2: plain gVisor Pod with the token mounted ---
kubectl apply -f "$HERE/pod-token.yaml"
kubectl -n "$NS" wait pod/probe-token --for condition=Ready --timeout 900s
{
  env_header "m1 probe: plain gVisor Pod, automountServiceAccountToken true"
  echo "# how: kubectl exec probe-token -- sh -s < PROBE_SCRIPT"
  kubectl -n "$NS" exec -i probe-token -- sh -s <"$PROBE_SCRIPT" 2>&1 || true
  extra_probe probe-token
} >"$RES/probe-agent-sandbox-token.txt"
kubectl -n "$NS" delete pod probe-token --wait=false

# --- 3: the same spec as a Sandbox must be denied ---
{
  env_header "m1 VAP: Sandbox with automountServiceAccountToken true"
  echo "# how: kubectl apply -f m1-visibility/sandbox-token.yaml"
  if out=$(kubectl apply -f "$HERE/sandbox-token.yaml" 2>&1); then
    echo "result: ADMITTED (unexpected)"
    echo "$out"
    kubectl -n "$NS" delete sandbox probe-token --wait=false
  else
    echo "result: denied"
    echo "$out"
  fi
} >"$RES/m1-vap.txt"

# --- 5 and 6: metadata server allowed ---
num=$(gcloud projects describe "$GCP_PROJECT_ID" --format 'value(projectNumber)')
member="principal://iam.googleapis.com/projects/$num/locations/global/workloadIdentityPools/$GCP_PROJECT_ID.svc.id.goog/subject/ns/$NS/sa/probe-sa"
# Row 5 needs the KSA without access: drop the binding a previous run may have left.
if gcloud storage buckets get-iam-policy "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" --format json |
  jq -e --arg m "$member" 'any(.bindings[]?; .members | index($m))' >/dev/null; then
  gcloud storage buckets remove-iam-policy-binding "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" \
    --member "$member" --role roles/storage.objectViewer >/dev/null
  sleep 120
fi
pod=$(claim m1-metadata probe-metadata)
{
  echo
  echo "## row 5: metadata allowed by the template policy, no IAM binding"
  kubectl -n "$NS" exec -i "$pod" -- env BUCKET="$BENCH_BUCKET" sh -s <"$HERE/metadata-check.sh" 2>&1 || true
} >>"$RES/m1-metadata.txt"

if [[ "${CONFIRM_IAM:-}" == yes ]]; then
  gcloud storage buckets add-iam-policy-binding "gs://$BENCH_BUCKET" --project "$GCP_PROJECT_ID" \
    --member "$member" --role roles/storage.objectViewer >/dev/null
  sleep 120
  {
    echo
    echo "## row 6: metadata allowed, roles/storage.objectViewer on the bench bucket for ns/$NS/sa/probe-sa (after 120 s)"
    kubectl -n "$NS" exec -i "$pod" -- env BUCKET="$BENCH_BUCKET" sh -s <"$HERE/metadata-check.sh" 2>&1 || true
  } >>"$RES/m1-metadata.txt"
else
  echo -e "\n## row 6: skipped (CONFIRM_IAM not set)" >>"$RES/m1-metadata.txt"
fi
kubectl -n "$NS" delete sandboxclaim m1-metadata --wait=false

# Never keep a token: fail loudly if anything token-like reached the results.
if grep -l -E 'ya29\.|eyJ' "$RES"/m1-*.txt "$RES"/probe-*.txt; then
  echo "token-like value found in results; inspect and delete it" >&2
  exit 1
fi
cat "$RES/m1-vap.txt" "$RES/m1-metadata.txt"
