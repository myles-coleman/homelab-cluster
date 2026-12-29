# Production Tier

The production tier is the set of cluster workloads that must stay available
during a single-node failure or a routine drain. The intended set is the remote
homepage and its apps, plus the pieces those apps depend on to be reachable:
Authentik and the off-cluster proxy.

Workloads that meet the standard carry the label:

```yaml
cowlab.org/tier: production
```

The label goes on both the Deployment metadata and its pod template.
`scripts/verify/verify-production-tier.py` enforces the standard on every
workload carrying the label and asserts the labelled set matches the list
below.

## Standard

Every `cowlab.org/tier: production` workload must have:

1. **At least two replicas.** A single replica on one node is a single-node
   failure domain, even when the scheduler is healthy.
2. **Hard hostname spread.** A `topologySpreadConstraints` entry with
   `maxSkew: 1`, `topologyKey: kubernetes.io/hostname`,
   `whenUnsatisfiable: DoNotSchedule`, and a selector matching the pod labels.
   The replicas must not be schedulable onto the same node.
3. **A PodDisruptionBudget** in the same namespace, selecting the pod labels,
   with `minAvailable: 1` (or more). A drain or rolling upgrade must not be able
   to evict the last serving replica.
4. **Down/degraded alerting.** The SigNoz rule
   `production_app_availability` in
   `homelab-terraform/modules/signoz-alerts/alerts.tf` alerts when any
   production-target Deployment is below its desired available replicas for the
   full 5-minute evaluation window. Include the Deployment name in that rule
   when promoting it.
5. **A probe or health check that fails when the process cannot serve.** The
   readiness probe is what removes a broken pod from the Service.

`task check` runs the renderer, `verify-dist.py`, and
`verify-production-tier.py`; all three are blocking.

## Currently labelled

| Workload | Namespace | Why it is production |
| --- | --- | --- |
| `home-remote` | `home-remote` | The gated remote launcher at `home.cowlab.org` |
| `external-proxy` | `external-proxy` | The cluster-side proxy for off-cluster Jellyfin and the printer |
| `mexico` | `mexico` | The `mexico.cowlab.org` remote-homepage tile |

The Authentik outpost, server, worker, and PostgreSQL are not labelled yet; see
the blocked list below.

## Production-intended but blocked

These apps are intended to be production, but labelling them before the
invariants are true would make the label dishonest. They are still covered by
the SigNoz availability alert while they remain on the remote homepage, so a
full outage is visible even though they are not yet labelled.

| App / workload | Blocker | Follow-up required |
| --- | --- | --- |
| `seerr` (`jellyseerr` namespace) | SQLite database and `settings.json` live on a Longhorn RWO volume. Multiple replicas on separate nodes would either fail to attach the volume or run two writers against one SQLite file. | Move Seerr to PostgreSQL with a shared RWX config directory (settings, cache), migrate the existing SQLite database in a one-time job, and add a Vaultwarden Postgres credential item for ESO. Then scale to two replicas with hard spread, a PDB, and update the production label/verify/alert set. Tracked in [#360](https://github.com/myles-coleman/homelab-cluster/issues/360). |
| `open-webui` | SQLite, Chroma `vector_db`, uploads, and cache live on a Longhorn RWO data volume. Multiple writers to SQLite/Chroma are unsafe, and the app needs Redis-backed sessions/WebSockets for multi-replica service. | Move Open WebUI to PostgreSQL (with pgvector for the vector store), deploy Redis, move shared data (uploads/config/cache) to RWX storage, migrate the existing database and files in a one-time job, and add Vaultwarden Postgres credentials. Then scale to two replicas with hard spread, a PDB, and update the label/verify/alert set. Tracked in [#359](https://github.com/myles-coleman/homelab-cluster/issues/359). |
| `copyparty` | Its upload index/history is SQLite on Longhorn RWO volumes, and upstream explicitly warns against sharing that database between instances. `copyparty-data` and `copyparty-hists` are RWO; only the media PVC is NFS RWX. | Needs an application-level HA design (or a replacement file server). Do not simply add replicas or mount the SQLite database on RWX storage. Tracked in [#361](https://github.com/myles-coleman/homelab-cluster/issues/361). |
| `authentik-outpost` | The standalone proxy outpost always stores sessions in a per-pod filesystem store (`/dev/shm`); only the embedded outpost uses PostgreSQL sessions. Two replicas split the OAuth state across pods, so the login callback returns HTTP 400 `invalid state`. | Keep one replica until upstream supports a shared session backend for standalone outposts (or run the embedded outpost inside a highly available Authentik server). Do not scale to two replicas or label it production before then; keep it in the availability alert. |
| `authentik-server`, `authentik-worker` | The second replica needs 768Mi (server) and 512Mi (worker) of memory requests. The three 4 GiB workers plan to expose 2625/2631/2625Mi allocatable after the NixOS `systemReserved` change, and node4 has only ~360Mi request headroom; no node can schedule the extra server. | Free or redistribute roughly 1.4GiB of requests across the workers (without lying about requests), then raise `server.replicas` and `worker.replicas` with hard spread, PDBs, and labels. The bundled PostgreSQL StatefulSet is also still a single point of failure. Tracked in [#362](https://github.com/myles-coleman/homelab-cluster/issues/362). |
| `authentik-postgresql`, `mexico-postgres` | Both databases are single-replica Deployments/StatefulSets on Longhorn RWO volumes. | Needs an HA PostgreSQL design (replicated primary/standby or an external managed Postgres) and a migration runbook. App-tier replicas do not make the database highly available. Tracked in [#363](https://github.com/myles-coleman/homelab-cluster/issues/363). |
| Jellyfin | Not a cluster workload: it runs as an OCI container on the homelab host (`10.0.0.150:8096`) behind `external-proxy`. The cluster cannot add replicas or a Kubernetes PDB to it. | Cluster-side availability is covered by `external-proxy`; Jellyfin itself is probed directly at `http://10.0.0.150:8096/health` by Gatus (config in `manifests/cluster/gatus/config/config.yaml`) so a backend outage alerts even though the Authentik-gated public host would only redirect to login. Host-level HA for the container is a NixOS-side follow-up: [myles-coleman/nixos#216](https://github.com/myles-coleman/nixos/issues/216). |

## Adding a production workload

1. Meet the five standard requirements above.
2. Add `cowlab.org/tier: production` to the Deployment metadata and pod template.
3. Add the workload to `EXPECTED_PRODUCTION` in
   `scripts/verify/verify-production-tier.py`.
4. Add its namespace/deployment to the SigNoz `production_app_availability`
   rule in `homelab-terraform/modules/signoz-alerts/alerts.tf` and to the rule
   table in `homelab-terraform/modules/signoz-alerts/README.md`.
5. Update this page and `docs/reference/service-catalog.md`.
6. Run `task check` and `tofu fmt -check -recursive` / `tofu validate` in the
   Terraform module for the alert change.

## Removing a production workload

Remove the label, remove it from `EXPECTED_PRODUCTION`, remove its namespace and
Deployment from the SigNoz alert query, and update the docs in the same change.
The verifier fails if the labelled set and `EXPECTED_PRODUCTION` drift apart.
