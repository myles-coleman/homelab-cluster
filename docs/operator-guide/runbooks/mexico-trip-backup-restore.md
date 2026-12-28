# Mexico Trip Backup and Restore

Operator runbook for the `mexico` namespace (spec 15). The app stores one SQLite database
(`/data/mexico.sqlite`) on the Longhorn `ReadWriteOnce` PVC `mexico/mexico-data`.

## Backup coverage

- The PVC carries `recurring-job.longhorn.io/source: "enabled"` (required for Longhorn to sync recurring-job labels from PVC to volume) and `recurring-job.longhorn.io/mexico-backup-job: "enabled"`.
- `homelab-cluster/manifests/cluster/longhorn/recurring-job-mexico.yaml` defines the dedicated
  `mexico-backup-job` (daily 02:15, `retain: 90`). This is deliberately separate from the shared
  14-day `backup-job` so retention covers at least trip end plus 30 days.
- **Verify after first deploy:**

  ```bash
  kubectl -n longhorn-system get recurringjob mexico-backup-job -o yaml
  kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=NAME:.metadata.name,LABELS:.metadata.labels
  kubectl -n longhorn-system get backups.longhorn.io -l recurring-job=mexico-backup-job
  ```

  Confirm the `mexico-data` volume carries `recurring-job.longhorn.io/mexico-backup-job=enabled` (synced from the PVC) and at least one backup exists
  after the first 02:15 run. If the label is missing on the Longhorn volume, add it to the PVC
  manifest (already present) and re-sync the ArgoCD `mexico` Application.

## Pre-migration local snapshots

- On startup, before applying any pending SQL migration, the app writes an online
  `sqlite.backup()` snapshot to `/data/snapshots/mexico-<timestamp>.sqlite` and keeps the last
  `SNAPSHOT_RETAIN` (default 5).
- Local snapshots protect against a bad migration immediately; they are not a replacement for
  off-cluster Longhorn backups.
- Inspect snapshots before a risky upgrade:

  ```bash
  kubectl -n mexico exec deploy/mexico -- ls -lh /data/snapshots
  ```

## Restore drill and procedure

The generic Longhorn restore steps are in [`backup-and-restore.md`](backup-and-restore.md). For
this app use the following concrete sequence. Treat the `kubectl`/Longhorn UI steps as a manual
operator recovery action, not a GitOps implementation; the Git manifest remains the desired state.

1. **Disable ArgoCD auto-sync for `mexico`** (and keep the PVC/Namespace `Prune=false` protection
   intact, which the manifests already carry):

   ```bash
   kubectl -n argocd patch application mexico --type merge -p '{"spec":{"syncPolicy":null}}'
   kubectl -n argocd get application mexico -o jsonpath='{.spec.syncPolicy}'; echo
   ```

2. **Scale the workload to zero** so no process holds the SQLite volume open:

   ```bash
   kubectl -n mexico scale deployment mexico --replicas=0
   kubectl -n mexico wait --for=delete pod -l app.kubernetes.io/name=mexico --timeout=120s
   ```

3. **Restore the Longhorn backup:** open <https://longhorn.cowlab.org> → Backup and Restore →
   Backups, choose the newest backup for `mexico-data`, click Restore, and note the restored
   volume name.

4. **Recreate the PV/PVC for the restored volume** as shown in
   [`backup-and-restore.md`](backup-and-restore.md), using:
   - restored volume name as the PV name and `spec.csi.volumeHandle`;
   - PVC name `mexico-data` in namespace `mexico`;
   - `storageClassName: longhorn`, `ReadWriteOnce`, request `5Gi` (match the original PVC);
   - annotation `longhorn.io/volume-name: <restored-volume-name>`;
   - `argocd.argoproj.io/sync-options: Prune=false` on the restored PV and PVC.

   Do not delete the namespace or the `mexico` Deployment while restoring.

5. **Start the app and verify:**

   ```bash
   kubectl -n mexico scale deployment mexico --replicas=1
   kubectl -n mexico rollout status deploy/mexico --timeout=180s
   curl -fsS https://mexico.cowlab.org/healthz
   kubectl -n mexico exec deploy/mexico -- ls -lh /data/mexico.sqlite /data/snapshots
   ```

   Sign in as a `mexico-trip` member and confirm trip settings, stay, items, and ideas match the
   backup; exercise add/edit/undo once.

6. **Re-enable ArgoCD auto-sync** only after the restored data is verified, and confirm the
   Application reports `Synced`/`Healthy`. If the restored PVC differs structurally from Git
   (expected after manual restore), record the restore and reconcile the manifest/labels in a
   reviewed PR.

- **Rollback:** if the restored volume is wrong, scale back to zero and repeat from step 3 with an
  older backup; keep the failed restored PV until the correct restore is verified.

## Restore drill record

| Date | Operator | Backup/volume used | Result | Notes |
| --- | --- | --- | --- | --- |
| _pending first deployment_ | — | — | Not yet drilled live | Application-level backup/restore is covered by unit tests; complete this row after the namespace is deployed and the first Longhorn backup exists. |
