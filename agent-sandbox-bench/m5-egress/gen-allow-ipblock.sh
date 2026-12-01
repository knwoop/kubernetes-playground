#!/usr/bin/env bash
# Print a NetworkPolicy that allows TCP 443 to GitHub's web and git IPv4 ranges
# (https://api.github.com/meta) and Fastly's 151.101.0.0/16 (pypi.org, files.pythonhosted.org).
# The output is generated at run time and written under results/, never committed.
set -euo pipefail
cidrs=$(curl -fsSL https://api.github.com/meta |
  jq -r '[.web[], .git[]] | map(select(test(":") | not)) | unique | .[]')
cat <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ipblock
  namespace: bench-m5
spec:
  podSelector:
    matchLabels: {bench/policy: custom}
  policyTypes: [Egress]
  egress:
  - ports: [{protocol: TCP, port: 443}]
    to:
YAML
for c in $cidrs 151.101.0.0/16; do
  echo "    - ipBlock: {cidr: $c}"
done
