#!/usr/bin/env bash
# Measurement 5: egress deny.
#   run.sh ipblock : baseline (Managed policy) vs default deny + ipBlock allowlist,
#                    and default deny without a DNS rule. Writes results/m5-ipblock.txt.
#   run.sh fqdn    : default deny + DNS + FQDNNetworkPolicy, with cluster DNS and with public DNS.
#                    Runs only when every node is newer than results/fqdn-enabled-at.txt
#                    (exit 3 otherwise). Writes results/m5-fqdn.txt.
# Denials are confirmed with network policy logging (jsonPayload.disposition="deny").
# curl exit codes: 6 = could not resolve, 7 = refused, 28 = timeout.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER

HERE="$BENCH_DIR/m5-egress"
RES="$(results_dir)"
NS=bench-m5
MODE="${1:-}"
get_credentials

ALLOWED=(https://github.com https://codeload.github.com https://pypi.org/simple/ https://files.pythonhosted.org)
DENIED=(https://example.com https://www.google.com http://169.254.169.254)

# A name on Fastly's shared 151.101.0.0/16 that is not PyPI (resolved now, recorded with its IP).
fastly_other() {
  local h ip
  for h in www.python.org www.fastly.com www.reddit.com www.theguardian.com; do
    ip=$(python3 -c 'import socket,sys;print(socket.gethostbyname(sys.argv[1]))' "$h" 2>/dev/null || true)
    if [[ "$ip" == 151.101.* ]]; then
      echo "$h $ip"
      return
    fi
  done
  echo "none -"
}

claim() { # claim <name> <pool>
  # shellcheck disable=SC2016 # envsubst takes the literal variable list
  CLAIM="$1" POOL="$2" envsubst_apply "$HERE/claim.yaml" '${CLAIM} ${POOL}' >/dev/null
  wait_claim_pod "$NS" "$1" 900
}

reach() { # reach <pod> <url>...
  local pod="$1"
  shift
  kubectl -n "$NS" exec -i "$pod" -- sh -s -- "$@" <"$HERE/reach.sh"
}

# resolv.conf on one line, with the project ID masked out of the search domains.
resolv_conf() { kubectl -n "$NS" exec "$1" -- cat /etc/resolv.conf | grep -v '^#' | tr '\n' ' ' | sed "s/$GCP_PROJECT_ID/<project>/g"; }

deny_log_counts() { # deny_log_counts <since RFC3339>
  gcloud logging read --project "$GCP_PROJECT_ID" --freshness 1h --format json \
    "logName=\"projects/$GCP_PROJECT_ID/logs/policy-action\" AND jsonPayload.disposition=\"deny\" AND jsonPayload.src.pod_namespace=\"$NS\" AND timestamp>=\"$1\"" |
    jq -r 'map(.jsonPayload.connection) | group_by("\(.dest_ip):\(.dest_port)/\(.protocol)")
      | map("  \(.[0].dest_ip):\(.[0].dest_port) \(.[0].protocol) deny_entries=\(length)") | .[]'
}

setup() {
  kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f "$HERE/networklogging.yaml"
  kubectl apply -f "$HERE/template.yaml"
}

run_ipblock() {
  local out="$RES/m5-ipblock.txt" pod fo since
  read -r fo_name fo_ip < <(fastly_other)
  fo="https://$fo_name"
  setup
  {
    env_header "m5 egress: ipBlock"
    echo "# how: curl -sS -o /dev/null -w '%{http_code} %{remote_ip} %{time_total}' --max-time 10 from inside the sandbox"
    echo "# fastly other name: $fo_name (resolved locally to $fo_ip)"
  } >"$out"

  # rows 1 and 2: baseline
  pod=$(claim m5-baseline baseline)
  {
    echo
    echo "## rows 1-2: baseline (Managed default policy)"
    echo "resolv.conf: $(resolv_conf "$pod")"
    reach "$pod" "${ALLOWED[@]}" "${DENIED[@]}" "$fo"
  } >>"$out"
  kubectl -n "$NS" delete sandboxclaim m5-baseline --wait=false >/dev/null

  # row 6: default deny, no DNS rule
  kubectl apply -f "$HERE/np-default-deny.yaml"
  kubectl -n "$NS" delete networkpolicy allow-dns allow-ipblock --ignore-not-found
  pod=$(claim m5-egress egress)
  sleep 10
  since=$(date -u +%FT%TZ)
  {
    echo
    echo "## row 6: default deny, no DNS rule (Unmanaged template, dnsPolicy ClusterFirst)"
    echo "resolv.conf: $(resolv_conf "$pod")"
    echo "nslookup github.com:"
    kubectl -n "$NS" exec "$pod" -- sh -c 'nslookup github.com 2>&1 | head -6; echo "exit=$?"' | sed 's/^/  /' || true
    reach "$pod" https://github.com https://pypi.org/simple/
  } >>"$out"

  # rows 3-5: default deny + DNS + ipBlock allowlist (applied to the same running Pod)
  bash "$HERE/gen-allow-ipblock.sh" >"$RES/m5-allow-ipblock.yaml"
  kubectl apply -f "$HERE/np-allow-dns.yaml" -f "$RES/m5-allow-ipblock.yaml"
  sleep 15
  {
    echo
    echo "## rows 3-5: default deny + DNS + ipBlock (GitHub web/git IPv4 from api.github.com/meta, 151.101.0.0/16), TCP 443"
    echo "ipBlock entries: $(grep -c 'cidr:' "$RES/m5-allow-ipblock.yaml")"
    reach "$pod" "${ALLOWED[@]}" "${DENIED[@]}" "$fo"
  } >>"$out"
  kubectl -n "$NS" delete sandboxclaim m5-egress --wait=false >/dev/null

  echo "waiting 120 s for policy-action logs" >&2
  sleep 120
  {
    echo
    echo "## deny log (policy-action, disposition=deny, src namespace $NS, since $since)"
    deny_log_counts "$since" || echo "  log query failed"
  } >>"$out"
  cat "$out"
}

run_fqdn() {
  local out="$RES/m5-fqdn.txt" enabled old pod since
  enabled=$(cat "$RES/fqdn-enabled-at.txt" 2>/dev/null) || { echo "results/fqdn-enabled-at.txt missing" >&2; exit 1; }
  old=$(kubectl get nodes -o json | jq -r --arg t "$enabled" \
    '.items[] | select(.metadata.creationTimestamp <= $t) | .metadata.name')
  if [[ -n "$old" ]]; then
    echo "nodes older than FQDN enablement ($enabled) remain; run again later:" >&2
    echo "$old" >&2
    exit 3
  fi
  read -r fo_name fo_ip < <(fastly_other)
  fo="https://$fo_name"
  setup
  {
    env_header "m5 egress: FQDN"
    echo "# how: same curl as ipblock; default deny + DNS rule + FQDNNetworkPolicy (no ipBlock allowlist)"
    echo "# fastly other name: $fo_name (resolved locally to $fo_ip)"
    echo
    echo "## row 4: --enable-fqdn-network-policy at $enabled; checked at $(date -u +%FT%TZ)"
    echo "every node newer than enablement: yes"
    kubectl get nodes -o json | jq -r '.items[] | "  node \(.metadata.name) created \(.metadata.creationTimestamp)"'
    echo "oldest node created $(( ($(kubectl get nodes -o json | jq '[.items[].metadata.creationTimestamp | fromdate] | min') - $(jq -rn --arg t "$enabled" '$t | fromdate')) / 60 )) min after enablement"
  } >"$out"

  kubectl -n "$NS" delete networkpolicy allow-ipblock --ignore-not-found
  kubectl apply -f "$HERE/np-default-deny.yaml" -f "$HERE/np-allow-dns.yaml" \
    -f "$HERE/np-allow-public-dns.yaml" -f "$HERE/fqdn-allow.yaml"
  sleep 15
  since=$(date -u +%FT%TZ)

  # rows 1-2: cluster DNS
  pod=$(claim m5-fqdn egress)
  {
    echo
    echo "## rows 1-2: default deny + FQDN, dnsPolicy ClusterFirst"
    echo "resolv.conf: $(kubectl -n "$NS" exec "$pod" -- cat /etc/resolv.conf | grep -v '^#' | tr '\n' ' ')"
    reach "$pod" "${ALLOWED[@]}" "${DENIED[@]}" "$fo"
  } >>"$out"
  kubectl -n "$NS" delete sandboxclaim m5-fqdn --wait=false >/dev/null

  # row 3: public DNS
  pod=$(claim m5-fqdn-public-dns egress-public-dns)
  {
    echo
    echo "## row 3: default deny + FQDN, DNS 8.8.8.8 / 1.1.1.1 (outside the cluster)"
    echo "resolv.conf: $(kubectl -n "$NS" exec "$pod" -- cat /etc/resolv.conf | grep -v '^#' | tr '\n' ' ')"
    reach "$pod" "${ALLOWED[@]}"
  } >>"$out"
  kubectl -n "$NS" delete sandboxclaim m5-fqdn-public-dns --wait=false >/dev/null

  echo "waiting 120 s for policy-action logs" >&2
  sleep 120
  {
    echo
    echo "## deny log (policy-action, disposition=deny, src namespace $NS, since $since)"
    deny_log_counts "$since" || echo "  log query failed"
  } >>"$out"
  cat "$out"
}

case "$MODE" in
  ipblock) run_ipblock ;;
  fqdn) run_fqdn ;;
  *)
    echo "usage: $0 ipblock|fqdn" >&2
    exit 2
    ;;
esac
