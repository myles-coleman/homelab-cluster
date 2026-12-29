# Longhorn Backup & Restore

## Vaultwarden backups (outside the cluster)

Vaultwarden runs as a Docker container on `homelab`, not in Kubernetes. Its
nightly backup is a host systemd timer (`vaultwarden-backup.timer`, 03:15
local, persisted across downtime) that runs
`~/nixos/scripts/vaultwarden-backup.sh` and uploads an age-encrypted archive to
`s3://myles-homelab-backups/vaultwarden/`. The script takes an online SQLite
snapshot, runs `PRAGMA integrity_check`, archives the vault data, encrypts to
the admin age recipient, uploads, and writes
`/var/lib/vaultwarden-backups/last-manifest.txt`.

Alerting is a Gatus external endpoint (`System / Vaultwarden backup`, key
`system_vaultwarden-backup`; see
[`alerting.md`](alerting.md#vaultwarden-backup-dead-man-switch)):

- A successful run pushes `success=true` and resolves the alert.
- `OnFailure=vaultwarden-backup-failure.service` pushes `success=false`
  immediately when the backup unit fails.
- `vaultwarden-backup-watchdog.timer` checks the manifest hourly and pushes a
  failure when no fresh manifest exists in 26 hours.
- Gatus's 26h heartbeat catches a host that is down or a timer that stopped
  without pushing anything.

Verify a real backup on the host:

```bash
ssh bee@homelab 'sudo systemctl list-timers vaultwarden-backup.timer --no-pager'
ssh bee@homelab 'sudo systemctl status vaultwarden-backup.service -n 30 --no-pager'
ssh bee@homelab 'sudo cat /var/lib/vaultwarden-backups/last-manifest.txt'
```

To prove a local artifact restores, use the admin age identity on the operator
machine (`--verify <artifact>` needs the identity that can decrypt it). The age
recipient is the admin key; the private key is not on `homelab`.

## Longhorn backup policy and exclusions

- `backup-job` (`manifests/cluster/longhorn/recurring-job.yaml`) backs up every
  volume in the default recurring-job group daily at 02:00 local time and keeps
  14 days. The mexico data volumes (`mexico-postgres-data` and legacy
  `mexico-data`) opt out via their PVC labels and use the dedicated
  90-day `mexico-backup-job` (see [`mexico-trip-backup-restore.md`](mexico-trip-backup-restore.md)).
- The Signoz ClickHouse volume (`restored-ch`, 80 GiB) is deliberately
  **excluded** from Longhorn backups. Its PVC manifest
  (`manifests/cluster/signoz/clickhouse-pvc.yaml`) sets
  `recurring-job.longhorn.io/source: "enabled"` and
  `recurring-job-group.longhorn.io/default: "disabled"`; the explicit disabled
  label is required, otherwise Longhorn falls back to the default group when a
  volume has no recurring-job labels. The volume is high-churn observability
  telemetry (~53 GiB live, ~136k incremental blocks / ~159 GiB in S3). On every
  backup prune, Longhorn's block cleanup lists each two-character block prefix
  individually, which was ~56k S3 LIST requests per day and most of the AWS
  request bill; backups also took hours. Dashboards, alerts and configuration
  live in Git/Terraform; the telemetry itself is not a source of truth. If a
  recovery copy is needed, add a dedicated low-frequency `RecurringJob` (for
  example weekly with `retain: 1`) and select it from the PVC labels instead of
  re-enabling the daily default group.
- Verify the volume label after syncing the `signoz` Application:

  ```bash
  kubectl -n longhorn-system get volumes.longhorn.io restored-ch \
    -o jsonpath='{.metadata.labels}' | tr ',' '\n' | grep recurring-job
  # expect recurring-job-group.longhorn.io/default: disabled (not enabled)
  ```

  If the label is missing, confirm the PVC has
  `recurring-job.longhorn.io/source: enabled` and force a sync of the `signoz`
  Application. Do not add an S3 lifecycle expiration rule to the Longhorn backup
  prefix: incremental backups share blocks and lifecycle deletion corrupts them.

## Overview
Restore a Longhorn PVC from an S3 backup

## Process

### 1. Restore Volume in Longhorn UI

1. Open https://longhorn.cowlab.org
2. Navigate to **Backup and Restore** → **Backups**
3. Find the backup for your PVC
4. Click **⋮** → **Restore**
5. Note the restored volume name (e.g., `backup-1e0a71b480e741a4`)

### 2. Create PersistentVolume for Restored Volume

Create `<app>-backup-pv.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: backup-1e0a71b480e741a4  # Use restored volume name
spec:
  capacity:
    storage: 50Mi  # Match original PVC size
  volumeMode: Filesystem
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: longhorn
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: backup-1e0a71b480e741a4  # Use restored volume name
    volumeAttributes:
      numberOfReplicas: "3"
      staleReplicaTimeout: "20"
```

### 3. Create PVC Pointing to Restored Volume

Create `<app>-config-restore-pvc.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: app-config  # Match original PVC name
  namespace: app-namespace
  annotations:
    longhorn.io/volume-name: "backup-1e0a71b480e741a4"  # Restored volume name
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 50Mi  # Match original size
  storageClassName: longhorn
```

### 4. Apply the Restore

```bash
# 1. Disable ArgoCD auto-sync
kubectl patch app bootstrap -n argocd --type merge -p '{"spec":{"syncPolicy":null}}'
kubectl patch app <app-name> -n argocd --type merge -p '{"spec":{"syncPolicy":null}}'

# Verify sync is disabled (should return empty/null)
kubectl get app <app-name> -n argocd -o jsonpath='{.spec.syncPolicy}' && echo

# 2. Scale down application
kubectl scale deployment <app-name> -n <namespace> --replicas=0

# 3. Delete existing PVC
kubectl delete pvc <pvc-name> -n <namespace>

# 4. Create PV and PVC
kubectl apply -f <app>-backup-pv.yaml
kubectl apply -f <app>-config-restore-pvc.yaml
```

### 5. Update Git Repository

```bash
# Copy restore manifests to replace originals
cp <app>-backup-pv.yaml manifests/cluster/<app>/backup-pv.yaml
cp <app>-config-restore-pvc.yaml manifests/cluster/<app>/config-pvc.yaml

# Remove temporary restore PVC file
rm <app>-config-restore-pvc.yaml

# Add backup-pv.yaml to kustomization.yaml if needed
# Commit and push
git add manifests/cluster/<app>/
git commit -m "chore: restore <app> PVC from backup"
git push
```

### 6. Re-enable ArgoCD

```bash
kubectl patch app <app-name> -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true},"retry":{"backoff":{"duration":"30s","factor":2,"maxDuration":"2m"},"limit":5}}}}'
kubectl patch app bootstrap -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true},"retry":{"backoff":{"duration":"30s","factor":2,"maxDuration":"2m"},"limit":5}}}}'
```

## Verification

```bash
# Check pod is running
kubectl get pods -n <namespace>

# Check PVC is using correct volume
kubectl get pvc <pvc-name> -n <namespace> -o jsonpath='{.spec.volumeName}'

# Check application logs
kubectl logs -n <namespace> deployment/<app-name>

# Verify data in application UI
```

## Key Points

- **PV is required**: Longhorn doesn't auto-create PVs for restored volumes
- **Annotation matters**: `longhorn.io/volume-name` tells Longhorn which volume to use
- **ArgoCD sync**: Must be disabled during restore to prevent reconciliation
- **Git update**: Critical to prevent ArgoCD from reverting changes
- **Volume name**: Must match exactly between PV, PVC annotation, and Longhorn volume
