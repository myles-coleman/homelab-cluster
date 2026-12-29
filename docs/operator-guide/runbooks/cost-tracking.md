# Cost Tracking (SigNoz Costs Dashboard)

Daily cost feed for the `Costs` dashboard managed by the
`modules/signoz-dashboards/costs` unit in
[`myles-coleman/homelab-terraform`](https://github.com/myles-coleman/homelab-terraform).

## What it tracks

| Source | What | Metric |
| --- | --- | --- |
| AWS account `361303073995` | Cost Explorer `UnblendedCost`, daily, grouped by `SERVICE`, fetched with the scoped `homelab-k3s-cluster-aws-cost-exporter` IAM user (`ce:GetCostAndUsage` only, owned by `modules/aws-cost` in `homelab-terraform`) | `cost.daily.usd` (`cost.source=aws`) |
| OpenCode Console workspace | `GET https://opencode.ai/console/api/v2/usage/export?range=90d`: balance-billed `opencode` provider usage per UTC day/model; `opencode-go` rows are the plan's list-price allowance value, not balance spend | `cost.daily.usd` (`cost.kind=usage`, `cost.provider=opencode`) and `cost.daily.tokens`; Go allowance rows go to `cost.daily.go_usage.usd` (`cost.basis=allowance`) |
| OpenCode Go subscription | Flat $10/month, amortised over the days of each UTC month (`OPENCODE_GO_MONTHLY_USD=10`); usage inside the plan is included in this fee | `cost.daily.usd` (`cost.kind=subscription`, provider `opencode-go`, `cost.basis=paid`) |
| OpenCode Go allowance | `GET https://opencode.ai/inference/go/v1/usage` with the same `opencode-usage-api-key`; rolling, weekly, and monthly percent used | `cost.go.allowance.percent` (`cost.window`, `cost.status`, `cost.resets_at`) |
| Calendar totals | Current and previous UTC month billed totals pushed at each exporter run; the dashboard takes the latest sample | `cost.month_to_date.usd`, `cost.last_month.usd` |

The exporter lives in `manifests/cluster/signoz-k8s-infra/`:

- `cost-exporter.py` — standard-library Python, mounted from the generated
  `cost-exporter-script-<hash>` ConfigMap
- `cost-exporter-cronjob.yaml` — runs daily at 12:17 UTC (`Etc/UTC`) in the
  `signoz-k8s-infra` namespace; failed jobs retry twice and history is kept
- `cost-exporter-external-secret.yaml` — reads three custom fields from the
  Vaultwarden `Cost exporter` login item via `bitwarden-fields`
- `cost-exporter-networkpolicy.yaml` — egress only to DNS, public HTTPS
  (Cost Explorer and the opencode.ai Console/Go APIs), and SigNoz OTLP on port 4318

It publishes gauges to
`http://signoz-otel-collector.signoz.svc.cluster.local:4318/v1/metrics`. The
daily series is re-published for the last 30 finished UTC days on every run so
late AWS revisions replace earlier values; the dashboard's daily queries use
`time_aggregation = max` to collapse the duplicate samples in each day bucket.
Today's partial OpenCode usage is in the month-to-date total but not in the
daily bars. AWS billing has a publication lag; the Cost Explorer API request
itself costs about $0.01/day (~$0.30/month) and appears under the AWS Cost
Explorer service line on the dashboard.

## Setup (first time)

### 1. Create the OpenCode Console usage key

1. Open <https://opencode.ai>, then Console -> Settings -> API keys.
2. Create a dedicated **service account** key named e.g. `homelab-cost-exporter`
   with custom permissions **Usage: Read**. A full-access key works but is
   broader than the exporter needs.
3. Copy the key once; it will go into Vaultwarden in the next step.

### 2. Create the Vaultwarden item

Create a Vaultwarden login item named **`Cost exporter`** with these three
custom fields (the same shape as the game panel credential item):

| Field | Value |
| --- | --- |
| `aws-access-key-id` | `access_key_id` output of `modules/aws-cost` |
| `aws-secret-access-key` | `secret_access_key` output of `modules/aws-cost` |
| `opencode-usage-api-key` | the Console service-account key from step 1 |

The AWS key values come from the `homelab-terraform` unit after it applies:

```bash
cd ~/homelab-terraform/modules/aws-cost
terragrunt output access_key_id
terragrunt output -raw secret_access_key
```

Record the item UUID in
`manifests/cluster/signoz-k8s-infra/cost-exporter-external-secret.yaml` (`key:`
for all three `remoteRef`s). Never commit a credential value.

### 3. Verify

After ArgoCD syncs, the CronJob will run at 12:17 UTC. To run it once by hand
for verification:

```bash
kubectl -n signoz-k8s-infra get cronjob cost-exporter
kubectl -n signoz-k8s-infra get externalsecret cost-exporter-secrets \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
# waits for the next scheduled run; check the most recent job
kubectl -n signoz-k8s-infra get jobs -l app.kubernetes.io/name=cost-exporter
kubectl -n signoz-k8s-infra logs -l app.kubernetes.io/name=cost-exporter --tail=50
```

The log line ends `published N samples`. In SigNoz, the **Costs** dashboard
shows the data (every panel pins the last month). A direct ClickHouse spot
check from the SigNoz operators' usual path:

```bash
kubectl -n signoz exec chi-signoz-clickhouse-cluster-0-0-0 -c clickhouse -- \
  clickhouse-client --query \
  "SELECT metric_name, count() FROM signoz_metrics.distributed_time_series_v4
   WHERE metric_name LIKE 'cost.%' GROUP BY metric_name ORDER BY metric_name"
```

## Rotation

- **OpenCode key:** create a replacement key with Usage: Read in Console,
  update the `opencode-usage-api-key` field on the Vaultwarden `Cost exporter`
  item, then annotate `cost-exporter-secrets` to refresh
  (`kubectl -n signoz-k8s-infra annotate externalsecret cost-exporter-secrets
  force-sync="$(date +%s)" --overwrite`) and delete the old key in Console.
- **AWS key:** generate a replacement through the reviewed Terraform change
  (`aws_iam_access_key.aws_cost_exporter` replacement), update the two AWS
  fields in Vaultwarden, force-refresh the ExternalSecret, then confirm the
  next exporter run logs `published`; revoke the old key once the new one works.
- **Go plan change:** update `OPENCODE_GO_MONTHLY_USD` in the CronJob manifest
  and re-render `manifests/dist/`. The monthly totals use the new rate from the
  next run onward.

## Notes and limits

- **OpenCode Go vs balance spend.** The usage export's `cost_usd` for
  `opencode-go/*` rows is the list-price value that counts against the Go plan
  allowance, not money charged to the workspace balance. Requests covered by Go
  cost $0 beside the flat $10/month subscription (confirmed by the Go usage
  endpoint and per-request `usage.cost`); only `opencode` provider rows are
  balance-billed. The exporter therefore keeps Go usage out of `cost.daily.usd`
  and monthly billed totals, publishes it separately as
  `cost.daily.go_usage.usd`, and records allowance percentages from the Go usage
  endpoint. If the Go plan is over its allowance and falls back to balance,
  reconcile that spend in the OpenCode Console; the usage export alone does not
  separate covered from overage Go rows.
- **Cutover marker.** Billed `cost.daily.usd` and summary samples carry
  `cost.basis=paid`; the Costs dashboard filters on it so pre-fix stored samples
  (which counted Go list cost as paid spend) are ignored until they age out.
- Cost Explorer only reports `UnblendedCost` by service. Tags, linked accounts,
  and amortised Reserved Instance/Savings Plan splits are not in this feed; add
  another `GroupBy` or metric in `cost-exporter.py` if needed.
- Self-hosted inference (Strata on `bee-gpu-server`, Open WebUI, Ollama, etc.)
  has no metered API cost and is not counted; only its AWS/OpenCode metered
  spend is.
- Web search and other OpenCode hosted services are outside the Console usage
  export per its documentation.
- SigNoz keeps metrics for 30 days, and its collector's `filter/drop_stale`
  processor drops samples older than 360 h (15 days) at ingest. The first
  exporter run therefore seeds about 15 days of daily bars; the remaining days
  accumulate at one per day up to the 30-day retention. The calendar month
  `cost.month_to_date.usd` / `cost.last_month.usd` gauges are computed from
  the source APIs, not from ClickHouse history, so they are complete from the
  first run.
