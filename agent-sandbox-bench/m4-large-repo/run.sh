#!/usr/bin/env bash
# Measurement 4: git clone (full history) of microsoft/vscode and pnpm install, gVisor vs runc,
# same ComputeClass bench-c3 (c3 only), requests = limits (cpu 3, memory 12Gi, ephemeral 10Gi),
# workdir emptyDir /work. RUNS (default 3) per runtime, a fresh Pod each run, medians.
# Memory peak comes from `kubectl top pod` every 10 s; evictions are recorded.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER

HERE="$BENCH_DIR/m4-large-repo"
RES="$(results_dir)"
OUT="$RES/m4-large-repo.txt"
NS=bench-m4
RUNS="${RUNS:-3}"
RUNTIMES="${RUNTIMES:-gvisor runc}"
get_credentials

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$HERE/template.yaml"

start_pod() { # start_pod <runtime> <name> : print the Pod name once exec works
  if [[ "$1" == gvisor ]]; then
    # shellcheck disable=SC2016 # envsubst takes the literal variable list
    CLAIM="$2" envsubst_apply "$HERE/claim.yaml" '${CLAIM}' >/dev/null
    wait_claim_pod "$NS" "$2" 1800
  else
    # shellcheck disable=SC2016 # envsubst takes the literal variable list
    NAME="$2" envsubst_apply "$HERE/pod-runc.yaml" '${NAME}' >/dev/null
    kubectl -n "$NS" wait "pod/$2" --for condition=Ready --timeout 1800s >/dev/null
    echo "$2"
  fi
}

stop_pod() { # stop_pod <runtime> <name>
  if [[ "$1" == gvisor ]]; then
    kubectl -n "$NS" delete sandboxclaim "$2" --wait=true --timeout 300s >/dev/null || true
  else
    kubectl -n "$NS" delete pod "$2" --wait=true --timeout 300s >/dev/null || true
  fi
}

mem_mi() { # current memory of a Pod in Mi (kubectl top), empty if unknown
  # kubectl top is NotFound for the first minute of a new Pod; that must not end the script.
  { kubectl -n "$NS" top pod "$1" --no-headers 2>/dev/null || true; } | awk '{sub("Mi","",$3); print $3}'
}

{
  env_header "m4 large repo"
  echo "# how: git clone (full history) https://github.com/microsoft/vscode into emptyDir /work,"
  echo "#      then npx <packageManager> install --frozen-lockfile --ignore-scripts (native builds skipped: image lacks their libraries)"
  echo "# resources: requests = limits cpu 3, memory 12Gi, ephemeral-storage 10Gi; ComputeClass bench-c3"
  echo "# runs per runtime: $RUNS (fresh Pod each run)"
} >"$OUT"

for rt in $RUNTIMES; do
  echo >>"$OUT"
  echo "## $rt" >>"$OUT"
  clones=()
  installs=()
  for i in $(seq 1 "$RUNS"); do
    name="m4-$rt-$i"
    pod=$(start_pod "$rt" "$name")
    node=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')
    {
      echo "run $i: pod=$pod node=$node machine=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}')" \
        "family=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.cloud\.google\.com/machine-family}')" \
        "kernel_in_pod=$(kubectl -n "$NS" exec "$pod" -- uname -r)"
    } >>"$OUT"
    kubectl -n "$NS" exec -i "$pod" -- sh -c 'cat > /work/job.sh' <"$HERE/job.sh"
    kubectl -n "$NS" exec "$pod" -- sh -c 'nohup bash /work/job.sh > /work/job.log 2>&1 &'
    peak=0
    evicted=no
    while :; do
      if ! kubectl -n "$NS" exec "$pod" -- test -f /work/done >/dev/null 2>&1; then
        phase=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase} {.status.reason}' 2>/dev/null || echo gone)
        if [[ "$phase" != Running* ]]; then
          evicted="yes ($phase)"
          break
        fi
        m=$(mem_mi "$pod")
        [[ -n "$m" ]] && ((m > peak)) && peak=$m
        sleep 10
        continue
      fi
      break
    done
    if [[ "$evicted" == no ]]; then
      kubectl -n "$NS" exec "$pod" -- cat /work/job.log | sed 's/^/  /' >>"$OUT"
      log=$(kubectl -n "$NS" exec "$pod" -- cat /work/job.log)
      c=$(sed -n 's/.*clone_ms=\([0-9]*\).*/\1/p' <<<"$log")
      n=$(sed -n 's/.*install_ms=\([0-9]*\).*/\1/p' <<<"$log")
      [[ -n "$c" ]] && clones+=("$c")
      [[ -n "$n" ]] && installs+=("$n")
    else
      kubectl -n "$NS" get events --field-selector "involvedObject.name=$pod" 2>/dev/null | tail -5 | sed 's/^/  event: /' >>"$OUT"
    fi
    echo "  memory_peak_mi=$peak evicted=$evicted" >>"$OUT"
    stop_pod "$rt" "$name"
  done
  echo "median $rt clone: $(printf '%s\n' ${clones[@]+"${clones[@]}"} | median) ms" >>"$OUT"
  echo "median $rt install: $(printf '%s\n' ${installs[@]+"${installs[@]}"} | median) ms" >>"$OUT"
done
cat "$OUT"
