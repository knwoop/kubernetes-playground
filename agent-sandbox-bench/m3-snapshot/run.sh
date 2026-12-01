#!/usr/bin/env bash
# Measurement 3: Pod snapshot save and restore (whole-pod, manual trigger, federatedP4SA, bench-c3).
#   save    : PodSnapshotManualTrigger creation -> Triggered=Complete lastTransitionTime (s, API time)
#             and -> PodSnapshot Ready observed (ms, local clock)
#   restore : patch Sandbox operatingMode Running -> Sandbox Ready observed (ms)
#             and -> the same nonce in the log (ms). The counter resumes from the snapshot
#             point, so it is lower than the value seen at suspend time.
# RUNS (default 5), medians. If the storage config, policy or trigger is rejected, the error is
# recorded and the remaining runs are skipped. Run setup-iam.sh first.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER BENCH_BUCKET

HERE="$BENCH_DIR/m3-snapshot"
RES="$(results_dir)"
OUT="$RES/m3-snapshot.txt"
NS=bench-m3
RUNS="${RUNS:-5}"
get_credentials

iso_ms() { python3 -c 'import sys;from datetime import datetime as d;print(int(d.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()*1000))' "$1"; }
cond() { # cond <kind/name> <type> <field>
  kubectl -n "$NS" get "$1" -o jsonpath="{.status.conditions[?(@.type==\"$2\")].$3}" 2>/dev/null
}
stop_here() {
  echo "STOPPED: $*" >>"$OUT"
  cat "$OUT"
  exit 1
}

{
  env_header "m3 snapshot"
  echo "# how: whole-pod scope, manual trigger, postCheckpoint resume, tokenSource federatedP4SA, ComputeClass bench-c3"
  echo "# runs: $RUNS"
} >"$OUT"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
# shellcheck disable=SC2016 # envsubst takes the literal variable list
if ! out=$(envsubst_apply "$HERE/storageconfig.yaml" '${BENCH_BUCKET}' 2>&1); then stop_here "storage config rejected: $out"; fi
if ! out=$(kubectl apply -f "$HERE/policy.yaml" 2>&1); then stop_here "policy rejected: $out"; fi
kubectl apply -f "$HERE/template.yaml" >/dev/null

saves_done=()
saves_ready=()
restores_ready=()
restores_nonce=()
for i in $(seq 1 "$RUNS"); do
  c="m3-$i"
  # shellcheck disable=SC2016
  CLAIM="$c" envsubst_apply "$HERE/claim.yaml" '${CLAIM}' >/dev/null
  pod=$(wait_claim_pod "$NS" "$c" 1800)
  sb=$(claim_sandbox "$NS" "$c")
  node=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.spec.nodeName}')
  wait_for "[[ \$(kubectl -n $NS logs $pod 2>/dev/null | wc -l) -ge 5 ]]" 120
  read -r nonce last < <(kubectl -n "$NS" logs "$pod" --tail 1)
  {
    echo
    echo "## run $i: sandbox=$sb pod=$pod node=$node"
    echo "node labels: $(kubectl get node "$node" -o json | jq -r '.metadata.labels | to_entries
      | map(select(.key | test("machine-family|instance-type|cpu|platform"))) | map("\(.key)=\(.value)") | join(" ")')"
    echo "nonce before: $nonce counter=$last"
  } >>"$OUT"

  # save
  t="m3-trigger-$i"
  t0=$(now_ms)
  # shellcheck disable=SC2016
  if ! out=$(TRIGGER="$t" POD="$pod" envsubst_apply "$HERE/trigger.yaml" '${TRIGGER} ${POD}' 2>&1); then
    stop_here "trigger rejected: $out"
  fi
  created=$(kubectl -n "$NS" get podsnapshotmanualtrigger "$t" -o jsonpath='{.metadata.creationTimestamp}')
  if ! wait_for "[[ \"\$(kubectl -n $NS get podsnapshotmanualtrigger $t -o jsonpath='{.status.conditions[?(@.type==\"Triggered\")].reason}')\" =~ ^(Complete|Failed|Error) ]]" 900 1; then
    stop_here "trigger did not finish in 900 s: $(kubectl -n "$NS" get podsnapshotmanualtrigger "$t" -o jsonpath='{.status}')"
  fi
  reason=$(cond "podsnapshotmanualtrigger/$t" Triggered reason)
  if [[ "$reason" != Complete ]]; then
    stop_here "trigger $reason: $(cond "podsnapshotmanualtrigger/$t" Triggered message)"
  fi
  done_at=$(cond "podsnapshotmanualtrigger/$t" Triggered lastTransitionTime)
  ps=$(kubectl -n "$NS" get podsnapshotmanualtrigger "$t" -o jsonpath='{.status.snapshotCreated.name}')
  wait_for "[[ \"\$(kubectl -n $NS get podsnapshot $ps -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" == True ]]" 900 1 ||
    stop_here "PodSnapshot $ps not Ready: $(kubectl -n "$NS" get podsnapshot "$ps" -o jsonpath='{.status}')"
  t_ready=$(now_ms)
  sd=$(($(iso_ms "$done_at") - $(iso_ms "$created")))
  sr=$((t_ready - t0))
  saves_done+=("$sd")
  saves_ready+=("$sr")
  echo "save: trigger created $created, Triggered=Complete $done_at (${sd} ms, 1 s resolution); PodSnapshot $ps Ready observed after ${sr} ms" >>"$OUT"
  echo "events: $(kubectl -n "$NS" get events --field-selector "involvedObject.name=$pod" -o json | jq -r '[.items[] | select(.reason | test("Snapshot"; "i")) | .reason] | unique | join(",")')" >>"$OUT"

  # suspend
  read -r nonce last < <(kubectl -n "$NS" logs "$pod" --tail 1)
  kubectl -n "$NS" patch sandbox "$sb" --type merge -p '{"spec":{"operatingMode":"Suspended"}}' >/dev/null
  wait_for "! kubectl -n $NS get pod $pod" 600 1 || stop_here "Pod $pod still exists after Suspended"
  echo "suspended at counter=$last" >>"$OUT"

  # restore
  r0=$(now_ms)
  kubectl -n "$NS" patch sandbox "$sb" --type merge -p '{"spec":{"operatingMode":"Running"}}' >/dev/null
  wait_for "[[ \"\$(kubectl -n $NS get sandbox $sb -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" == True ]]" 1800 0.2 ||
    stop_here "Sandbox $sb not Ready after resume"
  r_ready=$(now_ms)
  newpod=$(sandbox_pod "$NS" "$sb")
  first=""
  r_nonce=""
  while (($(now_ms) - r0 < 300000)); do
    first=$(kubectl -n "$NS" logs "$newpod" 2>/dev/null | head -1 || true)
    if [[ -n "$first" ]]; then
      r_nonce=$(now_ms)
      break
    fi
    sleep 0.2
  done
  read -r nonce2 c2 <<<"$first"
  restored=$(kubectl -n "$NS" get pod "$newpod" -o jsonpath='{.status.conditions[?(@.type=="PodRestored")].status}' 2>/dev/null || true)
  newnode=$(kubectl -n "$NS" get pod "$newpod" -o jsonpath='{.spec.nodeName}')
  if [[ -n "$nonce2" && "$nonce2" == "$nonce" ]]; then
    restores_ready+=("$((r_ready - r0))")
    restores_nonce+=("$((r_nonce - r0))")
    echo "restore: restored (same nonce, counter resumed at $c2; $last at suspend); Sandbox Ready after $((r_ready - r0)) ms; nonce seen after $((r_nonce - r0)) ms; pod=$newpod node=$newnode PodRestored=${restored:-absent}" >>"$OUT"
  else
    {
      echo "restore: cold (nonce ${nonce2:-none} counter ${c2:-none}, expected $nonce); Sandbox Ready after $((r_ready - r0)) ms; pod=$newpod node=$newnode PodRestored=${restored:-absent}"
      echo "new node labels: $(kubectl get node "$newnode" -o json | jq -r '.metadata.labels | to_entries
        | map(select(.key | test("machine-family|instance-type|cpu|platform"))) | map("\(.key)=\(.value)") | join(" ")')"
    } >>"$OUT"
  fi
  kubectl -n "$NS" delete sandboxclaim "$c" --wait=true --timeout 300s >/dev/null || true
  kubectl -n "$NS" delete podsnapshotmanualtrigger "$t" --wait=false >/dev/null || true
  # Snapshots are grouped by the sandbox name hash; drop this run's so a rerun cannot restore it.
  kubectl -n "$NS" delete podsnapshots -l "gke-pod-snapshot-triggered-by=$t" --wait=true --timeout 300s >/dev/null || true
done

{
  echo
  echo "median save (trigger -> Complete): $(printf '%s\n' ${saves_done[@]+"${saves_done[@]}"} | median) ms"
  echo "median save (trigger -> PodSnapshot Ready): $(printf '%s\n' ${saves_ready[@]+"${saves_ready[@]}"} | median) ms"
  echo "median restore (Running -> Sandbox Ready): $(printf '%s\n' ${restores_ready[@]+"${restores_ready[@]}"} | median) ms (restored runs: ${#restores_ready[@]}/$RUNS)"
  echo "median restore (Running -> same nonce in log): $(printf '%s\n' ${restores_nonce[@]+"${restores_nonce[@]}"} | median) ms"
} >>"$OUT"
cat "$OUT"
