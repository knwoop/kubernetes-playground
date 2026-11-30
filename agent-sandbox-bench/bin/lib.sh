#!/usr/bin/env bash
# Shared helpers for the agent-sandbox-bench scripts. Source it; do not run it.
#
# Values come from the environment (direnv). If direnv did not load
# agent-sandbox-bench/.envrc (for example the script runs from the repo root),
# the file is sourced here so every script sees the same values.

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export BENCH_DIR

if [[ -z "${GCP_PROJECT_ID:-}" && -f "$BENCH_DIR/.envrc" ]]; then
  # shellcheck disable=SC1091
  source "$BENCH_DIR/.envrc"
fi

# require_env VAR... : exit 1 and name every variable that is unset or empty.
require_env() {
  local missing=() v
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || missing+=("$v")
  done
  if ((${#missing[@]})); then
    echo "missing environment variables: ${missing[*]}" >&2
    echo "copy $BENCH_DIR/.envrc.example to .envrc and run 'direnv allow'" >&2
    exit 1
  fi
}

# Resolve RESULTS_DIR relative to the bench directory and create it.
results_dir() {
  local d="${RESULTS_DIR:-./results}"
  [[ "$d" = /* ]] || d="$BENCH_DIR/${d#./}"
  mkdir -p "$d"
  echo "$d"
}

# Point kubectl at a bench-only kubeconfig so no command can reach another cluster.
use_bench_kubeconfig() {
  KUBECONFIG="$(results_dir)/kubeconfig"
  export KUBECONFIG
}

# get_credentials: write the bench cluster's credentials into the bench kubeconfig.
get_credentials() {
  use_bench_kubeconfig
  gcloud container clusters get-credentials "$BENCH_CLUSTER" \
    --location "$GKE_LOCATION" --project "$GCP_PROJECT_ID" >/dev/null
}

# now_ms: wall clock in milliseconds (macOS date has no %N).
now_ms() {
  python3 -c 'import time;print(int(time.time()*1000))'
}

# wait_for "<cmd>" <timeout-seconds> [interval-seconds]
# Re-run cmd until it succeeds. Returns 1 on timeout.
wait_for() {
  local cmd="$1" timeout="$2" interval="${3:-2}" start
  start=$(date +%s)
  until eval "$cmd" >/dev/null 2>&1; do
    if (($(date +%s) - start >= timeout)); then
      echo "timeout after ${timeout}s: $cmd" >&2
      return 1
    fi
    sleep "$interval"
  done
}

# median: read numbers (one per line) on stdin, print the median.
median() {
  sort -n | awk '{a[NR]=$1} END {
    if (NR == 0) { print "n/a"; exit }
    if (NR % 2) print a[(NR + 1) / 2]; else print (a[NR / 2] + a[NR / 2 + 1]) / 2 }'
}

# env_header <measurement>: the environment block every result file starts with.
env_header() {
  local m="$1"
  echo "# measurement: $m"
  echo "# date (UTC): $(date -u +%FT%TZ)"
  echo "# region: $GKE_LOCATION"
  echo "# cluster: $BENCH_CLUSTER"
  echo "# control plane: $(gcloud container clusters describe "$BENCH_CLUSTER" \
    --location "$GKE_LOCATION" --project "$GCP_PROJECT_ID" \
    --format 'value(currentMasterVersion)' 2>/dev/null || echo unknown)"
  echo "# agent-sandbox controller image: $(kubectl -n agent-sandbox-system get deploy agent-sandbox-controller \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo not-installed)"
  echo "# nodes:"
  kubectl get nodes -o wide \
    -L node.kubernetes.io/instance-type,cloud.google.com/compute-class,sandbox.gke.io/runtime 2>/dev/null \
    | awk '{print "#   " $0}'
}

# log <file> <text...>: print and append to a result file.
log() {
  local f="$1"
  shift
  echo "$*" | tee -a "$f"
}

# claim_sandbox <ns> <claim>: name of the Sandbox bound to a SandboxClaim (empty if none yet).
claim_sandbox() {
  kubectl -n "$1" get sandboxclaim "$2" -o jsonpath='{.status.sandbox.name}' 2>/dev/null
}

# sandbox_pod <ns> <sandbox>: name of the Pod owned by a Sandbox (empty if none yet).
sandbox_pod() {
  kubectl -n "$1" get pods -o json 2>/dev/null | jq -r --arg s "$2" \
    '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == "Sandbox" and .name == $s))][0].metadata.name // empty'
}

# wait_claim_pod <ns> <claim> <timeout>: wait until the claim's Pod answers exec; print its name.
wait_claim_pod() {
  local ns="$1" claim="$2" timeout="$3" start sb pod
  start=$(date +%s)
  while (($(date +%s) - start < timeout)); do
    sb=$(claim_sandbox "$ns" "$claim")
    if [[ -n "$sb" ]]; then
      pod=$(sandbox_pod "$ns" "$sb")
      if [[ -n "$pod" ]] && kubectl -n "$ns" exec "$pod" -- sh -c 'echo start' >/dev/null 2>&1; then
        echo "$pod"
        return 0
      fi
    fi
    sleep 1
  done
  echo "timeout waiting for claim $ns/$claim" >&2
  return 1
}

# envsubst_apply <file> '${A} ${B}': apply a manifest after substituting only the listed
# variables, so shell snippets inside the manifest keep their own $vars.
envsubst_apply() {
  envsubst "$2" <"$1" | kubectl apply -f -
}
