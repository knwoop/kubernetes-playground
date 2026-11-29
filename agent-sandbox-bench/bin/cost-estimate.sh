#!/usr/bin/env bash
# Estimate what the bench cluster has cost so far (USD, asia-northeast1 list prices).
#
#   cluster fee   : hours since cluster creation x $0.10
#   node-billed   : nodes of a machine-family ComputeClass (bench-c3), hours x VM price
#                   + Performance premium + 100 GiB pd-balanced boot disk (upper bound)
#   pod-billed    : every other non-system Pod, hours x (requests x Autopilot Pod price)
#
# Nodes and Pods disappear, so every run records what it sees in a ledger
# (results/cost-ledger.json, keyed by UID with first and last time seen) and sums the ledger.
# Time between the last run and a deletion is not counted: run this often.
# Prints the total and whether it is over the 15 USD stop line (budget cap 20 USD).
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER

RES="$(results_dir)"
LEDGER="$RES/cost-ledger.json"
STOP_USD=15

created=$(gcloud container clusters describe "$BENCH_CLUSTER" --location "$GKE_LOCATION" \
  --project "$GCP_PROJECT_ID" --format 'value(createTime)' 2>/dev/null || true)

if [[ -z "$created" ]]; then
  if [[ -f "$LEDGER" ]]; then
    # The cluster is gone: report the final total from the ledger.
    python3 - "$LEDGER" "$STOP_USD" <<'PY'
import json, sys
led = json.load(open(sys.argv[1]))
t = sum(e["usd_per_h"] * (e["last"] - e["first"]) / 3600 for e in led["items"].values())
t += led.get("cluster_usd", 0)
print(f"cluster not found; ledger total {t:.2f} USD; over {sys.argv[2]} USD: {'yes' if t > float(sys.argv[2]) else 'no'}")
PY
  else
    echo "cluster not found, 0 USD"
  fi
  exit 0
fi

get_credentials
nodes=$(kubectl get nodes -o json)
pods=$(kubectl get pods -A -o json)

python3 - "$LEDGER" "$STOP_USD" "$created" <(echo "$nodes") <(echo "$pods") <<'PY'
import json, os, sys, time
from datetime import datetime

ledger_path, stop, created = sys.argv[1], float(sys.argv[2]), sys.argv[3]
nodes = json.load(open(sys.argv[4]))["items"]
pods = json.load(open(sys.argv[5]))["items"]
now = time.time()

def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()

# asia-northeast1 on-demand list prices (research section 7, 2026-11-29).
VM_PER_VCPU = {"c3": 0.258905 / 4, "n2": 0.249176 / 4}
PREMIUM_VCPU, PREMIUM_GIB = 0.0051368, 0.000642          # Performance premium (assumed to apply)
DISK_PER_H = 100 * 0.13 / 730                             # 100 GiB pd-balanced boot disk
POD_VCPU, POD_GIB, POD_EPH = 0.0571, 0.0063215, 0.0001784 # Autopilot Pod-billed prices
CLUSTER_FEE = 0.10
SYSTEM_NS = {"kube-system", "gke-managed-system", "gke-gmp-system", "gke-managed-cim",
             "gke-managed-filestorecsi", "gmp-public", "gke-managed-dpv2-observability"}

def qty(v):
    v = str(v)
    units = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40, "k": 1e3, "M": 1e6, "G": 1e9, "m": 1e-3}
    for u in sorted(units, key=len, reverse=True):
        if v.endswith(u):
            return float(v[: -len(u)]) * units[u]
    return float(v)

led = json.load(open(ledger_path)) if os.path.exists(ledger_path) else {"items": {}}
items = led["items"]

node_billed = set()
for n in nodes:
    lab = n["metadata"].get("labels", {})
    fam = lab.get("cloud.google.com/machine-family", "")
    if lab.get("cloud.google.com/compute-class", "") in ("", "autopilot", "autopilot-spot") or fam not in VM_PER_VCPU:
        continue  # Pod-billed node
    node_billed.add(n["metadata"]["name"])
    cpu = qty(n["status"]["capacity"]["cpu"])
    mem = qty(n["status"]["capacity"]["memory"]) / 2**30
    rate = cpu * VM_PER_VCPU[fam] + cpu * PREMIUM_VCPU + mem * PREMIUM_GIB + DISK_PER_H
    uid = n["metadata"]["uid"]
    e = items.setdefault(uid, {"kind": "node", "name": n["metadata"]["name"],
                               "type": lab.get("node.kubernetes.io/instance-type", fam),
                               "first": ts(n["metadata"]["creationTimestamp"]), "usd_per_h": rate})
    e["last"] = now

for p in pods:
    md, sp = p["metadata"], p["spec"]
    if md["namespace"] in SYSTEM_NS or sp.get("nodeName") in node_billed:
        continue
    if p["status"].get("phase") in ("Succeeded", "Failed") or not sp.get("nodeName"):
        continue
    cpu = mem = eph = 0.0
    for c in sp["containers"]:
        r = c.get("resources", {}).get("requests", {})
        cpu += qty(r.get("cpu", "0"))
        mem += qty(r.get("memory", "0")) / 2**30
        eph += qty(r.get("ephemeral-storage", "0")) / 2**30
    rate = cpu * POD_VCPU + mem * POD_GIB + eph * POD_EPH
    start = p["status"].get("startTime", md["creationTimestamp"])
    e = items.setdefault(md["uid"], {"kind": "pod", "name": md["namespace"] + "/" + md["name"],
                                     "first": ts(start), "usd_per_h": rate})
    e["last"] = now

led["cluster_usd"] = (now - ts(created)) / 3600 * CLUSTER_FEE
json.dump(led, open(ledger_path, "w"), indent=1)

by = {"node": 0.0, "pod": 0.0}
for e in items.values():
    by[e["kind"]] += e["usd_per_h"] * (e["last"] - e["first"]) / 3600
total = led["cluster_usd"] + by["node"] + by["pod"]
hours = (now - ts(created)) / 3600
print(f"cluster age {hours:.2f} h")
print(f"cluster fee {led['cluster_usd']:.2f} USD")
print(f"node-billed {by['node']:.2f} USD ({sum(1 for e in items.values() if e['kind'] == 'node')} nodes seen)")
print(f"pod-billed  {by['pod']:.2f} USD ({sum(1 for e in items.values() if e['kind'] == 'pod')} pods seen)")
print(f"total       {total:.2f} USD")
print(f"over {stop:.0f} USD: {'yes' if total > stop else 'no'}")
PY
