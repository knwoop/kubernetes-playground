#!/usr/bin/env bash
# Measurement 2: sandbox startup time.
#   T0 = now_ms right before `kubectl apply` of the SandboxClaim
#   T1 = first successful `kubectl exec <pod> -- sh -c 'echo start'` (polled every 0.2 s)
# Conditions, RUNS each (default 5), median per condition:
#   cold-no-node : warm pool replicas 0, no gVisor node left (waits up to 30 min, wait recorded)
#   cold-node    : replicas 0, created right after the previous sandbox is deleted
#   warm         : replicas 1, claim after the pool is Ready; waits for the refill each time
# The probe runs once right after T1 (results/m2-probe.txt).
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER PROBE_SCRIPT

HERE="$BENCH_DIR/m2-startup"
RES="$(results_dir)"
OUT="$RES/m2-startup.txt"
NS=bench-m2
RUNS="${RUNS:-5}"
CONDITIONS="${CONDITIONS:-cold-no-node cold-node warm}"
get_credentials

pool() { # pool <replicas>
  # shellcheck disable=SC2016 # envsubst takes the literal variable list
  REPLICAS="$1" envsubst_apply "$HERE/warmpool.yaml" '${REPLICAS}' >/dev/null
}

gvisor_nodes() { kubectl get nodes -l sandbox.gke.io/runtime=gvisor -o name | wc -l | tr -d ' '; }

pool_ready() { # pool_ready <n>
  [[ "$(kubectl -n "$NS" get sandboxwarmpool startup -o jsonpath='{.status.readyReplicas}')" == "$1" ]]
}

# One claim: prints "<ms> <node> <new|existing>" and appends the probe.
measure() { # measure <claim>
  local c="$1" t0 t1 sb pod="" node ncreated
  t0=$(now_ms)
  # shellcheck disable=SC2016 # envsubst takes the literal variable list
  CLAIM="$c" envsubst_apply "$HERE/claim.yaml" '${CLAIM}' >/dev/null
  while :; do
    if [[ -z "$pod" ]]; then
      sb=$(claim_sandbox "$NS" "$c")
      [[ -n "$sb" ]] && pod=$(sandbox_pod "$NS" "$sb")
    fi
    if [[ -n "$pod" ]] && kubectl -n "$NS" exec "$pod" -- sh -c 'echo start' >/dev/null 2>&1; then
      t1=$(now_ms)
      break
    fi
    (($(now_ms) - t0 > 1800000)) && { echo "timeout $c" >&2; return 1; }
    sleep 0.2
  done
  node=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')
  ncreated=$(kubectl get node "$node" -o jsonpath='{.metadata.creationTimestamp}')
  {
    echo "=== $c ($pod on $node)"
    kubectl -n "$NS" exec -i "$pod" -- sh -s <"$PROBE_SCRIPT" 2>&1 || true
  } >>"$RES/m2-probe.txt"
  local new=existing
  (($(python3 -c 'import sys;from datetime import datetime as d;print(int(d.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()*1000))' "$ncreated") > t0)) && new=new
  echo "$((t1 - t0)) $node $new"
}

delete_claim() { # delete_claim <claim> : wait until only warm pool Pods are left
  local want
  kubectl -n "$NS" delete sandboxclaim "$1" --wait=true --timeout 300s >/dev/null 2>&1 || true
  want=$(kubectl -n "$NS" get sandboxwarmpool startup -o jsonpath='{.spec.replicas}')
  wait_for "[[ \$(kubectl -n $NS get pods --no-headers 2>/dev/null | wc -l) -le $want ]]" 300 || true
}

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$HERE/template.yaml"
pool 0
# Nothing else may keep a gVisor node alive.
kubectl delete sandboxclaim --all -n bench-m1 --ignore-not-found >/dev/null 2>&1 || true
kubectl delete sandboxclaim --all -n bench-m5 --ignore-not-found >/dev/null 2>&1 || true
kubectl -n bench-m1 delete pod probe-token --ignore-not-found >/dev/null 2>&1 || true

{
  env_header "m2 startup"
  echo "# how: T0 = before kubectl apply of the SandboxClaim; T1 = first successful kubectl exec 'echo start' (0.2 s poll)"
  echo "# runs per condition: $RUNS"
} >"$OUT"
: >"$RES/m2-probe.txt"

for cond in $CONDITIONS; do
  echo >>"$OUT"
  echo "## $cond" >>"$OUT"
  vals=()
  for i in $(seq 1 "$RUNS"); do
    c="m2-$cond-$i"
    case "$cond" in
      cold-no-node)
        pool 0
        w0=$(date +%s)
        wait_for "[[ \$(kubectl get nodes -l sandbox.gke.io/runtime=gvisor -o name | wc -l) -eq 0 ]]" 1800 10 ||
          echo "run $i: gVisor nodes still present after 30 min ($(gvisor_nodes))" >>"$OUT"
        echo "run $i: waited $(($(date +%s) - w0)) s for 0 gVisor nodes" >>"$OUT"
        ;;
      cold-node)
        pool 0
        if ((i == 1)); then # make sure a gVisor node exists
          measure "m2-warmup" >/dev/null
          delete_claim m2-warmup
        fi
        ;;
      warm)
        pool 1
        wait_for "pool_ready 1" 1800 2
        ;;
    esac
    read -r ms node new < <(measure "$c")
    echo "run $i: ${ms} ms node=$node node_was=$new gvisor_nodes_now=$(gvisor_nodes)" >>"$OUT"
    vals+=("$ms")
    delete_claim "$c"
  done
  echo "median $cond: $(printf '%s\n' "${vals[@]}" | median) ms" >>"$OUT"
done
pool 0

# Controller-side metric (if the metrics endpoint is reachable through the API server proxy).
ctrl=$(kubectl -n agent-sandbox-system get pods -l control-plane=controller-manager -o name 2>/dev/null | head -1)
[[ -n "$ctrl" ]] || ctrl=$(kubectl -n agent-sandbox-system get pods -o name | grep agent-sandbox-controller | head -1)
{
  echo
  echo "## controller metric agent_sandbox_claim_controller_startup_latency_ms"
  kubectl get --raw "/api/v1/namespaces/agent-sandbox-system/pods/${ctrl#pod/}:8080/proxy/metrics" 2>&1 |
    grep -E '^agent_sandbox_claim_controller_startup_latency_ms_(sum|count)|^# HELP agent_sandbox_claim_controller' || echo "  not available"
} >>"$OUT"
cat "$OUT"
