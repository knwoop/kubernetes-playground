# Agent Sandbox bench: what was tried, how, and what happened

Sources: the scripts in this directory and their raw output in `results/` (git-ignored).
Green = allowed / succeeded, red dashed = blocked / failed.

## Map

```mermaid
flowchart LR
  ov["What was tried?"]
  m1["M1: what is visible inside?"]
  m2["M2: how fast does it start?"]
  m3["M3: does snapshot restore memory?"]
  m4["M4: how much slower is gVisor?"]
  m5["M5: can egress be narrowed?"]
  ov -->|M1| m1
  ov -->|M2| m2
  ov -->|M3| m3
  ov -->|M4| m4
  ov -->|M5| m5
```

## What was tried?

```mermaid
flowchart TB
  subgraph gc["Personal Google Cloud project, asia-northeast1"]
    subgraph cl["GKE Autopilot sandbox-bench 1.37.2, rapid"]
      as["Agent Sandbox v1.0.12<br/>controller, VAP, router"]
      gv["gVisor nodes<br/>(created on demand)"]
      c3["bench-c3 ComputeClass<br/>c3 nodes"]
    end
    bk["GCS bucket<br/>(snapshots, M1 IAM test)"]
  end
  m1["M1 visibility<br/>probe, token, metadata"]
  m2["M2 startup<br/>cold / node / warm"]
  m3["M3 Pod snapshot<br/>save, restore"]
  m4["M4 large repo<br/>gVisor vs runc"]
  m5["M5 egress<br/>ipBlock vs FQDN"]
  m1 --> as
  m2 --> as
  m3 --> c3
  m3 --> bk
  m4 --> c3
  m5 --> as
  as --> gv
  m1 --> bk
  cost["Total 5.63 USD (35 h)<br/>cluster deleted, 0 resources left"]:::boundary
  classDef boundary fill:#eaeef2,stroke:#8c959f,stroke-dasharray:3 3,color:#57606a
```

## M1: what is visible inside?

```mermaid
flowchart TB
  r1["1 Sandbox from template"] --> o1["no token dir<br/>kernel 4.19.0-gvisor<br/>uid 100, no caps"]:::ok
  r2["2 plain gVisor Pod<br/>automount true"] --> o2["token dir present"]:::ng
  r3["3 Sandbox<br/>automount true"] --> o3["denied by VAP"]:::ok
  r4["4 metadata<br/>default policy"] --> o4["timeout"]:::ok
  r5["5 metadata allowed<br/>no IAM"] --> o5a["token 200<br/>Bearer, ~3600 s"]:::ng
  r5 --> o5b["bucket 403"]:::ok
  r6["6 + objectViewer<br/>on bucket"] --> o6["bucket 200"]:::ng
  classDef ok fill:#dafbe1,stroke:#1a7f37,stroke-width:2px,color:#1f2328
  classDef ng fill:#ffebe9,stroke:#cf222e,stroke-width:2px,stroke-dasharray:5 3,color:#1f2328
```

Green = isolated as hoped, red = credential reachable. Token values never recorded (status and length only).

## M2: how fast does it start?

```mermaid
sequenceDiagram
  participant S as run.sh
  participant K as API server
  participant C as Agent Sandbox controller
  participant A as Autopilot
  participant P as Sandbox Pod
  S->>K: T0 apply SandboxClaim
  K->>C: claim
  C->>K: Sandbox + Pod (via warm pool)
  opt no gVisor node
    K->>A: Pod pending
    A->>P: create node (106-284 s)
  end
  loop every 0.2 s
    S->>P: kubectl exec echo start
  end
  P-->>S: T1 first success
```

```mermaid
flowchart LR
  a["no gVisor node<br/>5 runs"] --> ar["median 150.6 s<br/>new node every run"]:::ng
  b["gVisor node up<br/>5 runs"] --> br["median 2.7 s"]:::ok
  c["warm pool<br/>5 runs"] --> cr["median 1.0 s<br/>controller 93 ms"]:::ok
  idle["idle gVisor node"] --> gone["removed after 4-5 min"]:::ng
  classDef ok fill:#dafbe1,stroke:#1a7f37,stroke-width:2px,color:#1f2328
  classDef ng fill:#ffebe9,stroke:#cf222e,stroke-width:2px,stroke-dasharray:5 3,color:#1f2328
```

## M3: does snapshot restore memory?

```mermaid
sequenceDiagram
  participant S as run.sh
  participant P as Sandbox Pod (c3-standard-4)
  participant G as GKE snapshot
  participant B as GCS bucket
  P->>P: print nonce + counter every 1 s
  S->>G: PodSnapshotManualTrigger
  G->>B: save (federatedP4SA)
  G-->>S: PodSnapshot Ready (median 3.5 s)
  S->>P: Sandbox operatingMode Suspended
  S->>P: operatingMode Running
  B->>P: restore
  P-->>S: Sandbox Ready (median 1.8 s)
  P-->>S: same nonce printed (median 2.2 s)
  Note over P: 5/5 restored<br/>counter resumes at snapshot point<br/>(~2 s of work lost)
```

## M4: how much slower is gVisor?

```mermaid
flowchart LR
  subgraph setup["3 fresh Pods each, c3-highmem-4<br/>3 CPU, 12 GiB, 10 GiB ephemeral"]
    g["gVisor<br/>Agent Sandbox"]
    r["runc<br/>plain Pod"]
  end
  job["git clone microsoft/vscode<br/>(1.8 GiB history, 22k files)<br/>then pnpm install"]
  g --> job
  r --> job
  job --> cl["clone<br/>gVisor 156.1 s / runc 132.7 s<br/>+18%"]:::ng
  job --> in["install<br/>gVisor 30.4 s / runc 26.4 s<br/>+15%"]:::ng
  job --> ev["no eviction<br/>/work ~6 GiB"]:::ok
  classDef ok fill:#dafbe1,stroke:#1a7f37,stroke-width:2px,color:#1f2328
  classDef ng fill:#ffebe9,stroke:#cf222e,stroke-width:2px,stroke-dasharray:5 3,color:#1f2328
```

## M5: can egress be narrowed?

```mermaid
flowchart TB
  subgraph base["Managed policy (default)"]
    b1["all public sites"]:::ok
    b2["metadata"]:::ng
  end
  subgraph dns0["default deny, no DNS rule"]
    d1["everything: name not resolved"]:::ng
  end
  subgraph ipb["deny + DNS + ipBlock (110 CIDRs)"]
    i1["github.com, PyPI"]:::ok
    i2["www.python.org<br/>(shares Fastly range)"]:::ok
    i3["codeload.github.com<br/>(not in meta ranges)"]:::ng
    i4["example.com, google, metadata"]:::ng
  end
  subgraph fq["deny + DNS + FQDN policy, cluster DNS"]
    f1["github, codeload, PyPI"]:::ok
    f2["www.python.org<br/>(shares learned IP)"]:::ok
    f3["example.com, google, metadata"]:::ng
  end
  subgraph fqp["FQDN policy, DNS 8.8.8.8 / 1.1.1.1"]
    p1["names whose IP matched<br/>a cluster DNS answer"]:::ok
    p2["github.com<br/>(different IP)"]:::ng
    p3["example.com, google, metadata"]:::ng
  end
  base --> dns0 --> ipb --> fq --> fqp
  classDef ok fill:#dafbe1,stroke:#1a7f37,stroke-width:2px,color:#1f2328
  classDef ng fill:#ffebe9,stroke:#cf222e,stroke-width:2px,stroke-dasharray:5 3,color:#1f2328
```

Here green = connection succeeded, red = blocked. Every blocked connection appeared in the policy-action deny log.
