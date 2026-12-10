# homelab-cluster

A GitOps-managed Kubernetes homelab cluster running on 5x Raspberry Pi 5 nodes plus an amd64 microVM sandbox node, on NixOS and k3s v1.36, orchestrated by ArgoCD.

![Capability map: six nodes, the platform that runs on them (NixOS, k3s, ArgoCD, Traefik and MetalLB, Longhorn, External Secrets, cert-manager, Authentik and Dex, Cloudflare), and the five service groups they run](docs/architecture/capability-map.svg)

## Architecture

- **5x Raspberry Pi 5** nodes (aarch64, NVMe SSD) — 1 server + 4 agents, plus the `sandbox-node`
  amd64 microVM agent on `homelab`
- **NixOS** (unstable channel) for declarative OS configuration
- **k3s v1.36** lightweight Kubernetes distribution
- **ArgoCD** for GitOps continuous delivery (auto-sync, prune, self-heal)
- **Traefik** ingress controller with MetalLB load balancer (10.0.0.99)
- **Longhorn** distributed block storage with S3 backups
- **External Secrets Operator** syncing secrets from Vaultwarden
- **Cloudflare** DNS (wildcard `*.cowlab.org`) + Zero Trust Tunnel

## Repository Structure

```
manifests/cluster/    # Per-service Kubernetes manifests (Kustomize)
manifests/bootstrap/  # ArgoCD Application definitions (auto-generated)
manifests/dist/       # Rendered manifests ArgoCD applies (auto-generated)
docs/                 # Markdown documentation
```

Infrastructure as code does not live here. ArgoCD installation, Cloudflare DNS and
tunnel rules, Longhorn's S3 backup buckets, Authentik configuration, SigNoz alerts and
dashboards, and Tailscale ACLs are Terragrunt/OpenTofu units in a separate repository:
[`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform).

## Deployment

Push to `main` → GitHub Actions → ArgoCD syncs to cluster. Services deploy in [sync wave order](docs/reference/sync-wave-reference.md): external-secrets (0) → cert-manager (1) → traefik/metallb (2) → longhorn (3) → dex (4) → apps (10).

## Documentation

Documentation lives in [`docs/`](docs/) as plain Markdown and is browsable on
GitHub. There is no generated site: it was removed along with the MkDocs build
and the GitHub Pages workflow, so `docs.cowlab.org` is no longer updated.

- [Architecture](docs/architecture/) — Cluster topology, GitOps flow, infrastructure components
- [Guides](docs/guides/) — Adding services, secrets, DNS and ingress, remote Homepage, debugging
- [Operator Guide](docs/operator-guide/) — Terraform modules, backup/restore runbooks
- [Reference](docs/reference/) — Repository layout, admission and network policy, manifest
  patterns, sensitive values, service catalog, sync waves

## Local setup

`task bootstrap` installs the toolchain pinned in `scripts/tools.env`; `task check`
renders `manifests/dist/` and applies every invariant, exactly as CI does.

```bash
task bootstrap
task check
```

## AI-Assisted Development

This repository is set up for AI coding agents:

- **[`AGENTS.md`](AGENTS.md)** — orientation: architecture, manifest patterns, guardrails and onboarding. Read it first.
- **[`docs/architecture/`](docs/architecture/)** — cluster topology, GitOps flow and infrastructure components.
