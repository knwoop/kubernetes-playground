# agent-sandbox-bench

Measure GKE Autopilot with [Agent Sandbox](https://github.com/kubernetes-sigs/agent-sandbox) on a real cluster,
and answer with numbers and observed behavior instead of documentation:

1. What a sandbox can see from inside (service account token, metadata server, environment).
2. How long a sandbox takes to start: cold with no node, cold with a node, and from a warm pool.
3. Pod snapshot: how long save and restore take, and whether process memory comes back.
4. Cloning a large repository and installing its dependencies on gVisor vs runc on the same machine family.
5. How far egress can be narrowed: default deny with an `ipBlock` allowlist, then `FQDNNetworkPolicy`.

Measurements run in this order: 1, 5 (ipBlock), 2, 4, 3, 5 (FQDN), then cleanup.
FQDN policy is enabled right after the cluster is created, because nodes enforce it only after they restart.

## Architecture

```mermaid
flowchart LR
  local["Local terminal<br/>scripts in this directory"] -->|"kubectl / gcloud"| cluster
  subgraph cluster["GKE Autopilot cluster sandbox-bench (rapid)"]
    ctrl["agent-sandbox-controller<br/>+ sandbox-router"]
    subgraph gv["gVisor nodes"]
      sb["Sandbox Pods<br/>(SandboxTemplate / SandboxClaim / SandboxWarmPool)"]
    end
    subgraph c3["ComputeClass bench-c3 (c3 only)"]
      big["measurement 3 and 4 Pods"]
    end
  end
  big -->|"Pod snapshots"| gcs[("GCS bucket<br/>HNS, UBLA, no soft delete")]
  local -->|"raw output"| results[("results/<br/>git-ignored")]
```

## How it works

| Piece | What it does |
| --- | --- |
| `.envrc` (direnv) | Holds every project value. Copy `.envrc.example`; `.envrc` is git-ignored. |
| `bin/lib.sh` | `require_env`, `now_ms`, `env_header`, `wait_for`, `median`. Scripts use a bench-only kubeconfig in `results/`, so they cannot reach another cluster. |
| `bin/cost-estimate.sh` | Estimates spend so far from cluster age, node-billed nodes and Pod requests, and says whether it is over 15 USD (the budget cap is 20 USD; Cloud Billing cannot enforce it). Run it after every measurement. |
| `results/` | Raw output of every measurement. Every file starts with `env_header`. Token and secret values are never written; only names, HTTP status, lengths and allow/deny. |
| `PROBE_SCRIPT` | The visibility probe is not part of this repo. It is read from a local path and streamed in with `kubectl exec ... sh -s < "$PROBE_SCRIPT"`. |

## Layout

| Path | Purpose |
| --- | --- |
| `bin/` | Shared helpers and the cost estimate. |
| `cluster/` | Preflight, cluster creation, Agent Sandbox install, cleanup. |
| `k8s/` | Cluster-wide manifests (ComputeClass). |
| `m1-visibility/` | Measurement 1. |
| `m2-startup/` | Measurement 2. |
| `m3-snapshot/` | Measurement 3. |
| `m4-large-repo/` | Measurement 4. |
| `m5-egress/` | Measurement 5 (`run.sh ipblock`, `run.sh fqdn`). |

## Quick start

```bash
cp .envrc.example .envrc && $EDITOR .envrc && direnv allow
bash bin/cost-estimate.sh   # "cluster not found, 0 USD" before anything exists
```
