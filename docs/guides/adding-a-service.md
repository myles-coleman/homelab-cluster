# Adding a New Service

This guide walks through adding a new application to the cluster. By the end, your service will be deployed via ArgoCD with ingress, and optionally persistent storage.

## Prerequisites

- Access to the repository (push to `main` or create a PR)
- Container image that supports `aarch64`/`arm64` architecture
- Service name (lowercase, hyphenated, e.g., `my-app`)

## Quick Start

A skeleton template is available in `manifests/cluster/_template/`. You can copy it and replace the `CHANGEME` placeholders:

```bash
cp -r manifests/cluster/_template manifests/cluster/<service-name>
```

Then find and replace all `CHANGEME` values with your service details.

## Step-by-Step

### 1. Create the Service Directory

```bash
mkdir manifests/cluster/<service-name>
```

### 2. Create namespace.yaml

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: <service-name>
```

### 3. Create deployment.yaml

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: <service-name>
  namespace: <service-name>
spec:
  replicas: 1
  selector:
    matchLabels:
      app: <service-name>
  template:
    metadata:
      labels:
        app: <service-name>
    spec:
      containers:
      - name: <service-name>
        image: <container-image>
        env:
        - name: TZ
          value: "Etc/UTC"
        ports:
        - containerPort: <port>
        resources:
          limits:
            memory: "512Mi"
            cpu: "500m"
          requests:
            memory: "256Mi"
            cpu: "250m"
```

Adjust resource limits based on your service's needs. Existing services like sonarr use `1024Mi` memory limit.

### 4. Create service.yaml

```yaml
apiVersion: v1
kind: Service
metadata:
  name: <service-name>
  namespace: <service-name>
spec:
  selector:
    app: <service-name>
  ports:
    - name: http
      protocol: TCP
      port: <port>
      targetPort: <port>
```

### 5. Create httproute.yaml

Use a Gateway API `HTTPRoute` attached to the shared Gateway — **never** a Traefik
`IngressRoute` (retired) and **never** a standard Kubernetes `Ingress` (the provider is disabled):

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: <service-name>
  namespace: <service-name>
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: traefik-gateway
      namespace: traefik
      sectionName: websecure
  hostnames:
    - <service-name>.cowlab.org
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /
      backendRefs:
        - group: ""
          kind: Service
          name: <service-name>
          port: <port>
          weight: 1
```

Two things to know:

- **TLS is not yours to configure.** The `websecure` listener terminates TLS with the
  `cowlab-production-tls` wildcard certificate. Do not add `tls`, `certResolver`, or an
  `ingress.class` annotation.
- **State the defaults.** `parentRefs.group/kind`, `backendRefs.group/kind/weight` and the `matches`
  path are filled in by the API server when omitted, and ArgoCD's diff does not apply the same
  defaults — an omitted field leaves the route permanently `OutOfSync` while serving correctly.

The wildcard DNS `*.cowlab.org` already points to the Traefik load balancer (10.0.0.99), so your service will be accessible at `https://<service-name>.cowlab.org` automatically.

If the service is gated by Authentik and ships a PWA service worker that caches
the app shell for navigations, add the shared exact-path `/sw.js` and
`/service-worker.js` guard rule described in
[`docs/reference/manifest-patterns.md`](../reference/manifest-patterns.md#service-workers-behind-authentik-forward-auth).
Without it an expired session is hidden behind the cached shell until the
worker is manually unregistered.

The guard's `/sw.js` rule is the route's first match, and Homepage discovery
uses that match as the tile `href`; if the route carries `gethomepage.dev/*`
annotations, also set `gethomepage.dev/href: https://<service-name>.cowlab.org/`.

### 6. Create kustomization.yaml

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - namespace.yaml
  - deployment.yaml
  - service.yaml
  - httproute.yaml
```

Add any additional resource files (PVCs, ConfigMaps, ExternalSecrets) to this list.

### 7. Register the Service

Add your service to `manifests/cluster/kustomization.yaml`:

```yaml
resources:
  # ... existing services ...
  - <service-name>
```

### 8. Deploy

Push your changes to `main`. The following happens automatically:

1. `generate-apps.yml` runs `scripts/render/generate-apps.sh`, creating `manifests/bootstrap/<service-name>-app.yaml`
2. ArgoCD's bootstrap Application detects the new Application CRD
3. ArgoCD syncs `manifests/cluster/<service-name>/` to the cluster
4. Your service is live at `https://<service-name>.cowlab.org`

To preview the generated ArgoCD Application locally: `./scripts/render/generate-apps.sh`

## Optional: Persistent Storage

If your service needs persistent data, add a PVC using Longhorn (the default StorageClass):

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: <service-name>-data
  namespace: <service-name>
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: longhorn
  resources:
    requests:
      storage: 5Gi
```

Then add volume mounts to your deployment:

```yaml
# In the container spec:
volumeMounts:
- name: data-volume
  mountPath: /data

# In the pod spec:
volumes:
- name: data-volume
  persistentVolumeClaim:
    claimName: <service-name>-data
```

Don't forget to add the PVC file to `kustomization.yaml`.

## Optional: Secrets

If your service needs secrets from Vaultwarden, see [Managing Secrets](managing-secrets.md).

## Optional: Custom Namespace

If the Kubernetes namespace must differ from the directory name, add a mapping in `scripts/render/generate-apps.sh`:

```bash
namespace_map["<service-name>"]="<actual-namespace>"
```

Currently only `metallb` → `metallb-system` uses this.

## Optional: Custom Sync Wave

If your service is infrastructure that must deploy before wave 10, add to `scripts/render/generate-apps.sh`:

```bash
sync_wave_map["<service-name>"]="<wave-number>"
```

See [Sync Wave Reference](../reference/sync-wave-reference.md) for the current wave assignments.

## Optional: DNS Records

The wildcard `*.cowlab.org` handles most cases. If you need a specific DNS record (e.g., a non-cowlab.org domain), add it to `modules/cloudflare/records.tf` in [`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform) — DNS is managed as code, just not in this repository.
