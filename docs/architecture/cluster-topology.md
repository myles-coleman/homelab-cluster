# Cluster Topology

## Hardware

The cluster runs on 4x Raspberry Pi 5 single-board computers, each equipped with an NVMe SSD for storage. All nodes run the `aarch64` (ARM64) architecture.

| Node | Role | IP Address | Hardware |
|------|------|-----------|----------|
| node0 | k3s server (control plane) | 10.0.0.140 | Raspberry Pi 5, aarch64, NVMe SSD |
| node1 | k3s agent (worker) | 10.0.0.141 | Raspberry Pi 5, aarch64, NVMe SSD |
| node2 | k3s agent (worker) | 10.0.0.142 | Raspberry Pi 5, aarch64, NVMe SSD |
| node3 | k3s agent (worker) | 10.0.0.143 | Raspberry Pi 5, aarch64, NVMe SSD |

### Node memory and pod accounting

The workers are not identical. Only one has room:

| Node | Physical RAM | Allocatable (after kube/system reserved + eviction threshold) |
|------|--------------|----------------------------------------------------------------|
| node0 | 4 GiB (4030 MiB) | 4025 MiB — no reservations are set on the control plane |
| node1 | 4 GiB | 3125 MiB |
| node2 | 4 GiB | 3131 MiB |
| node3 | 4 GiB | 3125 MiB |
| node4 | 8 GiB | 7132 MiB |
| sandbox-node | 5 GiB | 4019 MiB |

`kubeReserved=300Mi` + `systemReserved=300Mi` + `eviction-hard=memory.available<300Mi`
are set by the `k3s-agent` aspect in the [nixos](https://github.com/myles-coleman/nixos)
repo. On a 4 GiB Pi that leaves ~76% of physical RAM schedulable.

**Every pod must declare a memory request.** A pod without one is invisible to
the scheduler: it can be placed on a 3125 MiB node that already carries 2.9 GiB
of requests, and it then consumes whatever it grows to. On 2026-12-10 that exact
gap (argocd, cert-manager, external-secrets, dex and the authentik database all
shipped with no requests) let node3 report 99% of allocatable from the workloads
that *did* declare one while five more pods were accounted at zero. Node2 went
further: 29 pods, 2936 MiB of requests, 6528 MiB of limits (208%), 95 MiB
available, load average 56 on four cores. The kubelet was too starved to run its
own eviction loop (`eviction-hard` never fired), its PLEG went stale, the node
reported NotReady, Longhorn stopped every replica on it, and pods attached to
those volumes were left with `critical medium error` / `EXT4-fs error` I/O
failures until the taint manager deleted them five minutes later.

The rule that follows: **requests are the scheduler's only view of the truth, so
a request that understates real usage is a scheduling bug, not a conservative
choice.** Prefer a measured request with no limit over no request at all.

### Longhorn replica budget

The default class sets `numberOfReplicas: 2`. A third replica is not affordable
as of 2026-12-10: 25 volumes request 246 GiB (120 GiB actually used) against four
233 GiB disks, and Longhorn schedules against the requested size:

| Node | Scheduled | Free of 233 GiB |
|------|-----------|-----------------|
| node1 | 85 GiB | 151 GiB |
| node2 | 146 GiB | 152 GiB |
| node3 | 102 GiB | 65 GiB |
| node4 | 79 GiB | 171 GiB |

A third replica adds ~246 GiB of scheduling demand (~62 GiB per node) and pushes
node3 under Longhorn's 25% `storageMinimalAvailablePercentage`, so new volumes
would stop scheduling. Raising replica count requires shrinking the PVC requests
first, which means migrating data — not a value-file change.

`defaultSettings.replicaAutoBalance: least-effort` biases new replicas onto the
least-loaded disk without moving existing ones, so it never starts a rebuild
storm. `best-effort` would actively rebalance but needs supervising on a cluster
this tight.

## Operating System

All nodes run **NixOS** (unstable channel), managed in the [nixos](https://github.com/myles-coleman/nixos) monorepo. Key OS-level configuration:

- **k3s v1.33** — lightweight Kubernetes distribution
- **open-iscsi** — required by Longhorn for distributed block storage
- **Disabled k3s defaults** — `servicelb` and `traefik` are disabled in favor of MetalLB and a custom Traefik deployment

## Network Layout

```mermaid
graph TB
    subgraph Internet
        CF[Cloudflare DNS<br/>*.cowlab.org]
        CFT[Cloudflare Tunnel]
    end

    subgraph "Home Network (10.0.0.0/24)"
        subgraph "k3s Cluster"
            VIP["kube-vip VIP<br/>10.0.0.200<br/>(k3s API server)"]
            
            N0["node0 (server)<br/>10.0.0.140"]
            N1["node1 (agent)<br/>10.0.0.141"]
            N2["node2 (agent)<br/>10.0.0.142"]
            N3["node3 (agent)<br/>10.0.0.143"]
            
            subgraph "Kubernetes Services"
                MLB["MetalLB<br/>(IP allocation)"]
                TFK["Traefik LB<br/>10.0.0.99"]
                SVC["Application Services<br/>(sonarr, radarr, prowlarr, etc.)"]
            end
        end
    end

    CF -->|"Wildcard A record<br/>*.cowlab.org → 10.0.0.99"| TFK
    CFT -.->|"Tunnel (no routes)"| TFK
    VIP --> N0
    N0 --- N1
    N0 --- N2
    N0 --- N3
    MLB --> TFK
    TFK -->|"HTTPRoute rules"| SVC
```

### Key Network Components

- **kube-vip (10.0.0.200)** — Virtual IP for the k3s API server, providing a stable endpoint for `kubectl` and agent registration
- **MetalLB** — Bare-metal load balancer that assigns external IPs to `LoadBalancer`-type services
- **Traefik (10.0.0.99)** — Ingress controller and reverse proxy. All HTTP(S) traffic enters the cluster through this IP
- **Cloudflare DNS** — Wildcard `*.cowlab.org` resolves to 10.0.0.99. Additional A/CNAME records exist for services outside the cluster (pihole, pikvm, vaultwarden, etc.)
- **Cloudflare Zero Trust Tunnel** — Provides public internet access to select services without exposing any ports on the home network. Remote hosts are explicit proxied CNAMEs to the tunnel; traffic follows the tunnel's wildcard ingress rule into Traefik, including off-cluster hosts such as `jellyfin.cowlab.org` fronted by `external-proxy`.

### Traffic Flow

1. External request for `<service>.cowlab.org` resolves via Cloudflare DNS to `10.0.0.99`
2. Traefik receives the request on the `websecure` (443) entrypoint
3. Traefik matches the `HTTPRoute` hostname attached to `Gateway/traefik-gateway`
4. Traefik forwards the request to the Kubernetes Service
5. The Service routes to the appropriate pod(s)

For public-facing services via Cloudflare Tunnel:

1. Request hits Cloudflare's edge network
2. Cloudflare Tunnel routes it to `traefik.traefik.svc.cluster.local:80` inside the cluster
3. Traefik processes the request as normal
