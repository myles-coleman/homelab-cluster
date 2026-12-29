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
| node1 | 4 GiB | 2625 MiB |
| node2 | 4 GiB | 2631 MiB |
| node3 | 4 GiB | 2625 MiB |
| node4 | 8 GiB | 7132 MiB |
| sandbox-node | 5 GiB | 4019 MiB |

`kubeReserved=300Mi` + `systemReserved=300Mi` + `eviction-hard=memory.available<300Mi`
are the `k3s-agent` defaults in the [nixos](https://github.com/myles-coleman/nixos)
repo. On 2026-12-28 the three 4 GiB Longhorn workers (node1–node3) override
`systemReserved` to 800Mi to withhold another 500 MiB for Longhorn's
instance-manager, which has no memory request (440–656 MiB observed per worker).
node4 keeps the default because it has 8 GiB and physical headroom. On a 4 GiB
worker this leaves ~65% of physical RAM schedulable (2625 MiB).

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

### 2026-12-26 accounting cleanup and node3 rebalance plan

The 2026-12-10 pass covered the five largest zero-request workloads. On
2026-12-26 node3 was again at 96% memory use and 99% of allocatable requests
(3104 of 3125 MiB) and had evicted five pods. The remaining unaccounted
workloads now declare requests measured against steady state that day:

| Workload | Request (per pod unless noted) |
| --- | --- |
| argocd controller / repo-server / server / applicationSet / notifications / dex / redis | 512 / 128 / 64 / 64 / 64 / 64 / 32 MiB |
| longhorn-manager (DaemonSet) | 256 MiB |
| longhorn-driver-deployer, longhorn-ui | 32 MiB |
| Longhorn CSI sidecars + plugin (per component, via `systemManagedCSIComponentsResourceLimits`) | 32 MiB (16 MiB for registrar + liveness probe) |
| clickhouse-operator (operator / metrics-exporter) | 32 / 16 MiB |
| signoz-clickhouse-operator (operator / metrics-exporter) | 32 / 16 MiB |
| bitwarden-cli | 128 MiB |
| cloudflared | 64 MiB |
| agent-sandbox-controller | 64 MiB |
| cert-manager-csi-driver (driver / sidecars) | 96 / 32 MiB |

All are requests only, except cloudflared's existing 128 MiB limit, which is
kept in the kustomize patch because the vendored chart ignores `resources` in
its values. The cloudflared chart 0.1.2, cert-manager-csi-driver sidecars,
Longhorn driver-deployer/UI and the clickhouse subchart operator have no usable
resources value, so those are patched in each service's `kustomization.yaml`.

Still unaccounted after this pass:

- **Game workloads (spec 14).** The tainted `games-node` amd64 guest (`10.0.0.152`,
tailnet `100.120.188.70`) runs only the `games` namespace StatefulSets (`palworld`,
`minecraft` — Cobblemon Fabric 1.21.1) with nodeSelector `games.node/role=game` and toleration
`games=game:NoSchedule`. Both default to `replicas: 0` in Git; the `games-panel`
controls runtime replicas and stores desired state in the non-Git
`games/games-runtime` ConfigMap. Game PVCs use `local-path-retain` on the guest
volume; player traffic uses NodePorts `30211/udp` and `30469/tcp` forwarded by
the EC2 reverse proxy, while REST/RCON/Query are internal ClusterIP Services
reachable only from `games-panel`.

`kube-system/kube-vip` and `kube-system/local-path-provisioner` are k3s-managed
  in the [nixos](https://github.com/myles-coleman/nixos) repo, not here.
- Longhorn instance-manager and engine-image pods have no per-pod request key in
  longhorn 1.11.2. They follow volume engines/replicas rather than scheduler
  placement — node3's instance-manager was 737 MiB and node4's 1012 MiB on
  2026-12-26 — so account for them when estimating free memory even though the
  scheduler cannot.

Applying the new requests filled the scheduler: node1–node3 sat at 95–99% of
memory requests and node4 hit 99% of its 3700m CPU requests, so the rolling
argocd-application-controller and authentik-worker could not schedule. That
also exposed old requests that overstated usage by 2–10×: several node4 media
services requested 512 MiB/250m for 3–226 MiB and <10m actual, and Longhorn
instance-manager pods request 444–480m CPU each against 30–127m actual.
Longhorn only applies a `guaranteedInstanceManagerCPU` change after the
instance managers restart with all volumes detached, so that setting was left
alone.

The 2026-12-26 right-sizing pass lowers requests only (limits unchanged) to
about 1.4–2× observed steady state:

| Workload | Request before → after (memory / cpu) |
| --- | --- |
| youtubedl-material / ytdl-mongo-db | 1024/500 → 512Mi/100m · 512/250 → 256Mi/50m |
| openbooks | 512/250 → 128Mi/25m |
| youtube-proxy (materialious) | 512/250 → 256Mi/100m |
| sonarr, sportarr, radarr, jellyseerr | 512/250 → 320Mi/50m |
| prowlarr main container | 512/250 → 256Mi/100m (tailscale sidecar unchanged) |
| calibre-web | 512/250 → 256Mi/50m |
| qbittorrent main container | 512/250 → 256Mi/100m (tailscale sidecar unchanged) |
| lidarr, searxng | 256/250 → 160Mi/50m |
| copyparty | 256/100 → 128Mi/25m |
| open-webui | 1024/250 → 768Mi/100m |

`open-webui` moves to node4 via a preferred `nodeAffinity` (weight 100,
fallback allowed if node4 is down). After the trims and the pending controller
and worker pods schedule, node4 has ~1.3 GiB / ~1.2 CPU of request headroom and
node3 ~1.2 GiB, enough for rolling updates again.

2026-12-27 follow-up: the ClickHouse sizing block in `signoz/values.yaml`
(`nodeSelector` node4, requests, 6Gi limit, 80Gi claim) had been dropped by the
#79 refactor when `config.d` files replaced the top of the `clickhouse:` map, so
the chart defaults (200Mi request, no nodeSelector, 20Gi claim) were live. During
the rollout ClickHouse rescheduled to node2 and its 1.7-1.9GiB RSS pushed that
4GiB worker into kubelet starvation (load 154, 79Mi available, NodeStatusUnknown,
`auth.cowlab.org` 503). Restored the block with measured requests 1536Mi / 800m,
the 6Gi memory ceiling, the 80Gi claim and `nodeSelector` node4. (The 6Gi ceiling
was still unsafe and was replaced by the 2026-12-28 cap below.)

2026-12-28 node4 memory stall: with the 6Gi ceiling, ClickHouse grew to ~3.45GiB
RSS while node4's other pods already used ~3GiB anon, plus page cache. At 18:58
the node stopped answering, kubelet execs and Longhorn iSCSI timed out, and the
`bcm2835_wdt` hardware watchdog reset it at 19:03:48 (booting generation 5,
kernel 6.18.65). On boot ClickHouse warmed back to 2-3.4GiB during the Longhorn
replica-rebuild storm and node4 stalled a second time; that marked the single
`restored-ch` replica `ERR`, but Longhorn auto-salvaged the replica once node3's
disk became schedulable and the 80Gi volume returned healthy. Fix: request 2Gi,
container limit 3Gi (cgroup backstop) and `config.d/memory.xml` setting
`max_server_memory_usage` to 2.5GiB. An initial 1.5GiB server cap rejected normal
inserts/merges because ClickHouse's steady RSS is already 1.5-1.9GiB; 2.5GiB
leaves room while staying below the 3.45GiB that stalled the node. Never size
ClickHouse against all 8GiB of node4: only 7132Mi is allocatable and the
co-located pods need ~3GiB.

### 2026-12-28 node3 outage and headroom rebalance

node3 went NotReady at 22:02 after kubelet had been starved of memory and CPU:
requests were back at 99% (3124 of 3125 MiB allocatable) and two workloads were
far over their requests — qBittorrent (256 MiB request, ~560 MiB–1 GiB actual;
its pod cgroup OOM-killed `qbittorrent-nox` every ~3.5 h) and Longhorn
instance-manager (0 request, 427–656 MiB actual on each worker). Longhorn
replica rebuilds after the earlier node4 stall added load; kubelet again
starved before MemoryPressure eviction could run (`PLEG was last seen active
5m58s ago`), the node was marked NotReady/NodeStatusUnknown, 19 pods were
evicted, and Longhorn marked node3's volumes/replicas unknown until detach.
It recovered at 22:07:35 with the same Boot ID (no reboot/watchdog).

The follow-up changes are split across two repositories:

- **nixos**: node1–node3 `k3sAgent.systemReserved` → `memory=800Mi` (+500 MiB;
  allocatable 3125 → 2625 MiB) so the scheduler accounts for the unrequested
  instance-manager. node4 stays at the default because it has physical room.
- **homelab-cluster**:
  - qBittorrent's settings were applied directly to its config PVC (not an
    initContainer or ConfigMap; `qBittorrent.conf` mixes in WebUI credentials
    and session state): `MaxConnections=300`, `MaxConnectionsPerTorrent=40`,
    `MaxUploads=20`, `MaxUploadsPerTorrent=4`, `DiskQueueSize=32 MiB`, and
    under `[WebUI]` `SessionTimeout=60`, `SessionsCountLimit=3`. The WebUI
    keys must be unprefixed in that section; the first attempt used
    `WebUI\SessionTimeout`/`WebUI\SessionsCountLimit`, was ignored, and the
    process OOM-killed again at 22:36. Unlimited connections and WebUI
    sessions were driving the leak-shaped RSS growth (70 torrents / 1.1 TiB on
    slow NFS; upstream qBittorrent issues #24618 and #24695). Also freed the
    50 MiB config volume from 100% full by deleting 410 rotated log files
    (29 MiB) and setting `FileLogger\Enabled=false`; the stale `lockfile` and
    `ipc-socket` from the OOM kill were removed so the service could start.
    An 8-session cap still let anon reach ~450 MiB; the 512 MiB container limit
    (first merged pass) then OOM-killed the container on node4 at 23:08 and
    kept the cgroup at its max (`memory.events max` climbing in thousands) on
    NFS page cache. Lowering `SessionsCountLimit` to 3 dropped anon RSS to
    ~130–140 MiB; the container limit was 768 MiB, request stays 256 MiB
    because the old request understated non-reclaimable memory. qBittorrent
    was rescheduled to node4 during the ArgoCD rollout.
  - radarr and youtubedl-material get a preferred `nodeAffinity` for node4
    (soft pin, same pattern as open-webui) to move them off the 4 GiB workers.
  - measured request trims: radarr 320→256, youtubedl-material 512→256,
    ytdl-mongo-db 256→128, sonarr/sportarr/jellyseerr 320→256,
    youtube-proxy 256→128, authentik-outpost 128→96, mexico-postgres 128→96,
    games-panel 64→32, agent-publisher 128→64. After the moves and trims the
    request totals are about node1 2484, node2 2504, node3 2080, node4 6772 MiB
    against allocatable 2625/2631/2625/7132 MiB (~141/121/545/360 MiB headroom).
  - SigNoz rules `node_not_ready` and `node_memory_pressure` already exist in
    `homelab-terraform/modules/signoz-alerts`; the relay received webhook
    deliveries during the outage window, so no new rule was added.
- Longhorn: `pvc-bd650a22` (signoz zookeeper) rebuilt healthy; the stale
  detached `pvc-9d566664` (8.6 GiB) disappeared from Longhorn's volume list
  during recovery; `pvc-9520eb39` (mexico-data, detached) remains
  detached/unknown, and stale stopped replica records on node3 are left for
  Longhorn's controller to reap.

2026-12-29 qBittorrent OOM recurrence: the 768 MiB limit from #365 still
OOM-killed the container every 4–6 min during active downloads (exit 137;
`anon` rose from ~200 MiB to >650 MiB while `memory.current` sat at the
ceiling). Adding `Session\GlobalDLSpeedLimit=32768` (32 MiB/s) on the config
PVC did not prevent it: a 1 GiB container on node4 still reached 858 MiB anon
after ~6 min. The leak was libtorrent's default mmap disk IO on the NFS mount;
setting `Session\DiskIOType=SimplePreadPwrite` (upstream qBittorrent #24618
workaround) stabilized anon at ~190–210 MiB and `memory.current` at
~400–550 MiB for 8+ min. Both settings live on the config PVC (manual, mixed
with credentials/session state). The container limit is 1 GiB and qBittorrent
has a preferred `nodeAffinity` for node4, the 8 GiB worker (same soft-pin
pattern as radarr/open-webui/youtubedl-material); the pod had been evicted
from node3 under node memory pressure (`available < 300 MiB`). The 256 MiB
request is unchanged so node4 request headroom still fits it.

Remaining notes:

- `authentik-outpost` stays at one 96Mi replica because the standalone proxy
  outpost stores sessions per pod (`/dev/shm`); a second replica breaks OAuth
  callbacks. `authentik-server` and `authentik-worker` also remain
  single-replica because their extra requests (768Mi + 512Mi) do not fit until
  memory is freed; see `docs/reference/production-tier.md`.
- Do not switch `replicaAutoBalance` to `best-effort` to move Longhorn replicas
  off node3: node3 has 65 GiB of disk headroom, but a rebuild storm can OOM the
  tight memory budget. Rebuild a specific replica only after memory headroom
  exists.
- node3's image filesystem hit 85% on 2026-12-26 and kubelet freed 9.3 GiB of
  unused images. Watch for recurrence separately from Longhorn disk usage;
  kubelet image GC is the mitigation unless active images/logs are the cause.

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
