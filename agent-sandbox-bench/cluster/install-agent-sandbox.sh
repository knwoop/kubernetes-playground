#!/usr/bin/env bash
# Install Agent Sandbox (core + extensions), the recommended ValidatingAdmissionPolicy,
# the sandbox router and the bench-c3 ComputeClass. Idempotent (kubectl apply).
# Writes results/runtimeclass.txt and results/agent-sandbox.txt.
set -euo pipefail
# shellcheck source=SCRIPTDIR/../bin/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bin/lib.sh"
require_env GCP_PROJECT_ID GKE_LOCATION BENCH_CLUSTER AGENT_SANDBOX_VERSION

RES="$(results_dir)"
V="$AGENT_SANDBOX_VERSION"
RAW="https://raw.githubusercontent.com/kubernetes-sigs/agent-sandbox/$V"
get_credentials

kubectl apply --server-side -f \
  "https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$V/sandbox-with-extensions.yaml"
kubectl apply -f "$RAW/examples/policy/vap/secure-sandbox-policy.yaml"
kubectl apply -f "$RAW/examples/policy/vap/secure-sandbox-binding.yaml"

# Router: upstream manifests with the image pinned to the release, one replica, no PDB
# (a PDB on a single replica would block node scale-down during the startup measurement).
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/base" "$tmp/overlay"
for f in serviceaccount.yaml rbac.yaml deployment.yaml service.yaml networkpolicy.yaml; do
  curl -fsSL "$RAW/sandbox-router/deploy/$f" -o "$tmp/base/$f"
done
cat >"$tmp/base/kustomization.yaml" <<YAML
resources: [serviceaccount.yaml, rbac.yaml, deployment.yaml, service.yaml, networkpolicy.yaml]
YAML
cat >"$tmp/overlay/kustomization.yaml" <<YAML
resources: [../base]
images:
- name: registry.k8s.io/agent-sandbox/sandbox-router-go
  newTag: $V
replicas:
- name: sandbox-router
  count: 1
YAML
kubectl apply -k "$tmp/overlay"

kubectl apply -f "$BENCH_DIR/k8s/computeclass-bench-c3.yaml"

kubectl wait crd/sandboxes.agents.x-k8s.io crd/sandboxtemplates.extensions.agents.x-k8s.io \
  crd/sandboxclaims.extensions.agents.x-k8s.io crd/sandboxwarmpools.extensions.agents.x-k8s.io \
  --for condition=Established --timeout 120s
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller --timeout 900s
kubectl -n agent-sandbox-system rollout status deploy/sandbox-router --timeout 900s

{
  env_header runtimeclass
  kubectl get runtimeclass gvisor -o yaml
} >"$RES/runtimeclass.txt"
{
  env_header agent-sandbox-install
  kubectl get crd | grep agents.x-k8s.io
  kubectl -n agent-sandbox-system get deploy -o wide
  kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding | grep secure-sandbox
  kubectl get computeclass bench-c3
} | tee "$RES/agent-sandbox.txt"
