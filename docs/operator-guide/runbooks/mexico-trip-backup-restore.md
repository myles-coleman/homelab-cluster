# Mexico Trip Backup and Restore

Operator runbook for the `mexico` namespace (spec 15). The app replicas store their shared data
in Postgres on the Longhorn `ReadWriteOnce` PVC `mexico/mexico-postgres-data`. The legacy SQLite
PVC `mexico/mexico-data` is retained as the migration/rollback source after the Postgres cutover
and is no longer mounted by the app Deployment.

## Backup coverage

- Both `mexico-postgres-data` and legacy `mexico-data` carry `recurring-job.longhorn.io/source: "enabled"`
  (required for Longhorn to sync recurring-job labels from PVC to volume) and
  `recurring-job.longhorn.io/mexico-backup-job: "enabled"`.
- `homelab-cluster/manifests/cluster/longhorn/recurring-job-mexico.yaml` defines the dedicated
  `mexico-backup-job` (daily 02:15, `retain: 90`). This is deliberately separate from the shared
  14-day `backup-job` so retention covers at least trip end plus 30 days.
- **Verify after first deploy:**

  ```bash
  kubectl -n longhorn-system get recurringjob mexico-backup-job -o yaml
  kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=NAME:.metadata.name,LABELS:.metadata.labels
  kubectl -n longhorn-system get backups.longhorn.io -l recurring-job=mexico-backup-job
  ```

  Confirm both `mexico-postgres-data` and `mexico-data` volumes carry
  `recurring-job.longhorn.io/mexico-backup-job=enabled` (synced from the PVCs) and at least one
  backup exists after the first 02:15 run. If a label is missing on a Longhorn volume, add it to
  the PVC manifest (already present) and re-sync the ArgoCD `mexico` Application.

## Legacy SQLite migration

The one-time cutover Job `mexico-import-sqlite` reads `/legacy/mexico.sqlite` from `mexico-data` and
imports all rows into `mexico-postgres-data` before the app Deployment switches to Postgres. It is
safe to re-run: once the destination has rows it logs `destination already populated` and exits
without overwriting Postgres. Keep `mexico-data` unchanged until the Postgres data has been verified
and a Longhorn backup exists.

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

2. **Scale the workloads to zero** so no process holds either data volume open:

   ```bash
   kubectl -n mexico scale deployment mexico --replicas=0
   kubectl -n mexico scale deployment mexico-postgres --replicas=0
   kubectl -n mexico wait --for=delete pod -l 'app.kubernetes.io/name in (mexico,mexico-postgres)' --timeout=120s
   ```

3. **Restore the Longhorn backup:** open <https://longhorn.cowlab.org> → Backup and Restore →
   Backups, choose the newest backup for `mexico-postgres-data`, click Restore, and note the
   restored volume name.

4. **Recreate the PV/PVC for the restored volume** as shown in
   [`backup-and-restore.md`](backup-and-restore.md), using:
   - restored volume name as the PV name and `spec.csi.volumeHandle`;
   - PVC name `mexico-postgres-data` in namespace `mexico`;
   - `storageClassName: longhorn`, `ReadWriteOnce`, request `2Gi` (match the original PVC);
   - annotation `longhorn.io/volume-name: <restored-volume-name>`;
   - `argocd.argoproj.io/sync-options: Prune=false` on the restored PV and PVC.

   Do not delete the namespace, the Deployments, or the legacy `mexico-data` PVC while restoring.

5. **Start Postgres and the app, then verify:**

   ```bash
   kubectl -n mexico scale deployment mexico-postgres --replicas=1
   kubectl -n mexico rollout status deploy/mexico-postgres --timeout=180s
   kubectl -n mexico scale deployment mexico --replicas=2
   kubectl -n mexico rollout status deploy/mexico --timeout=180s
   curl -fsS https://mexico.cowlab.org/healthz
   kubectl -n mexico exec deploy/mexico-postgres -- pg_isready -U mexico -d mexico
   ```

   Sign in as a `mexico-trip` member and confirm trip settings, stay, items, ideas, budget, and
   feedback match the backup; packing data can be checked through the JSON export. Exercise
   add/edit/undo once.

6. **Re-enable ArgoCD auto-sync** only after the restored data is verified, and confirm the
   Application reports `Synced`/`Healthy`. If the restored PVC differs structurally from Git
   (expected after manual restore), record the restore and reconcile the manifest/labels in a
   reviewed PR.

- **Rollback:** if the restored volume is wrong, scale back to zero and repeat from step 3 with an
  older backup; keep the failed restored PV until the correct restore is verified. The legacy
  `mexico-data` SQLite volume remains available for forensic comparison or a pre-Postgres rollback,
  but do not re-import it after Postgres has accepted new writes.

## Restore drill record

| Date | Operator | Backup/volume used | Result | Notes |
| --- | --- | --- | --- | --- |
| _pending first Postgres deployment_ | — | — | Not yet drilled live | Application-level backup/restore is covered by unit tests; complete this row after the namespace is deployed and the first Longhorn Postgres backup exists. |
