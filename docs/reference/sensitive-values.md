# Sensitive Values and Secret Handling

## ✅ Safe to Reference (Non-Secret)

These values appear in committed files and are safe to use:

- **Domain**: `cowlab.org`
- **Node IPs**: 10.0.0.140, 10.0.0.141, 10.0.0.142, 10.0.0.143, 10.0.0.144
- **kube-vip VIP**: 10.0.0.200
- **Traefik LB IP**: 10.0.0.99
- **Service names and namespaces**: All visible in `manifests/cluster/kustomization.yaml`
- **Port numbers**: All visible in service.yaml and ingress.yaml files
- **Container images**: All visible in deployment.yaml files
- **Helm chart versions**: All visible in helmfile.yaml and helm-chart.yaml files
- **ArgoCD host**: argocd.cowlab.org
- **GitHub repo URL**: https://github.com/myles-coleman/homelab-cluster

## 🔒 Secrets (Never Hardcode)

These values must NEVER appear in any committed file:

- **API tokens**: Authentik, Cloudflare, Tailscale
- **OAuth client secrets**: Dex OIDC, ArgoCD SSO
- **ArgoCD GitHub webhook HMAC secret**: `webhook.github.secret` in `argocd-secret` (Vaultwarden)
- **k3s join token**: Used for node registration
- **KUBECONFIG contents**: Cluster access credentials
- **Bitwarden/Vaultwarden credentials**: Master password, API keys
- **AWS credentials**: Access keys for S3 state bucket (managed via OIDC)
- **Any password or private key**

## How Secrets Are Managed

- **CI/CD secrets**: Stored in GitHub Actions secrets (`Settings → Secrets and variables → Actions`). Referenced in workflow files as `${{ secrets.NAME }}`.
- **Cluster workload secrets**: Flow through External Secrets Operator: Vaultwarden (source) → bitwarden-cli (webhook) → ESO → Kubernetes Secret.

## Agent broker key rotation

The agent broker's long-lived credentials — the `agent-mtls` CA key and the GitHub App private key — are rotated every 90 days, or immediately on suspected exposure. The procedure (CA rotation, leaf reissue order, trust redistribution, App key swap, and expiry monitoring) is in [`docs/operator-guide/runbooks/agent-mtls-rotation.md`](../operator-guide/runbooks/agent-mtls-rotation.md). The recorded reason the cadence matters — k3s secret encryption at rest is not enabled — is in [`docs/operator-guide/runbooks/agent-secret-encryption.md`](../operator-guide/runbooks/agent-secret-encryption.md).
