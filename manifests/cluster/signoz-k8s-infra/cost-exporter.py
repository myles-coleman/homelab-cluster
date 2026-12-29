#!/usr/bin/env python3
"""Daily cost exporter for the homelab SigNoz dashboard.

Sources
-------
* AWS Cost Explorer `GetCostAndUsage` (UnblendedCost, DAILY, grouped by SERVICE),
  queried with a signed AWS API request using the scoped cost-exporter IAM user.
* OpenCode Console `GET /api/v2/usage/export?range=90d` CSV, which reports
  usage per UTC day, provider, and model. Balance-billed requests (provider
  `opencode`) carry their actual cost. `opencode-go` rows carry the plan's
  list-price usage value (what counts against the Go allowance), not money
  charged to the balance: requests inside the Go plan cost $0 beyond the flat
  subscription, which is present with tokens and its own cost_usd value.
* OpenCode Go `GET /inference/go/v1/usage` reports how much of the Go plan's
  rolling, weekly, and monthly allowance is in use. The same Console service
  account key authenticates both endpoints.
* The flat OpenCode Go subscription (monthly USD) is amortised over the days of
  each UTC month so the dashboard total reflects what is actually billed.

Metrics (OTLP gauges, JSON over HTTP)
-------------------------------------
* `cost.daily.usd`
    daily finished-day cost billed in USD, timestamped at 00:00 UTC of that day.
    Attributes: cost.source (aws|opencode), cost.kind
    (service|usage|subscription), cost.basis=paid, cost.currency=USD, and
      - AWS: cost.service
      - OpenCode: cost.provider, cost.model (balance-billed rows only)
* `cost.daily.go_usage.usd`
    daily OpenCode Go allowance usage at list price, not balance cost. Same day
    timestamp, cost.provider=opencode-go, cost.model, cost.basis=allowance.
* `cost.go.allowance.percent`
    latest OpenCode Go allowance percentage by cost.window
    (rolling|weekly|monthly), with cost.status and cost.resets_at.
* `cost.daily.tokens`
    daily token counts for all OpenCode usage, same day timestamp and
    provider/model attributes plus token.type (input|output|cache_read|
    cache_write_5m|cache_write_1h).
* `cost.month_to_date.usd` and `cost.last_month.usd`
    billed totals pushed at the exporter run time for the current and previous
    UTC calendar months, with cost.source, cost.kind=summary, cost.basis=paid,
    and cost.currency. OpenCode totals include balance-billed usage plus the Go
    subscription and exclude Go-covered usage. The panel queries take the
    latest sample, so re-running the job updates the totals.

The daily metrics are re-published for the last LOOKBACK_DAYS finished days on
each run. That is deliberate: a day can be revised after first appearing, and
the dashboard's daily panels aggregate duplicate samples with `max` at each day
bucket. No local state is kept, so the CronJob can run on any node and a failed
run self-heals on the next schedule.

Dependencies: Python 3 standard library only. Run with --dry-run to print a
summary of the OTLP payload without posting it.
"""

from __future__ import annotations

import calendar
import csv
import datetime as dt
import hashlib
import hmac
import io
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict
from typing import Any

UTC = dt.timezone.utc
DAY_NS = 86_400 * 1_000_000_000

AWS_CE_HOST = "ce.us-east-1.amazonaws.com"
AWS_CE_REGION = "us-east-1"
AWS_CE_TARGET = "AWSInsightsIndexService.GetCostAndUsage"

DAILY_USD_METRIC = "cost.daily.usd"
GO_USAGE_METRIC = "cost.daily.go_usage.usd"
GO_ALLOWANCE_PERCENT_METRIC = "cost.go.allowance.percent"
OPENCODE_TOKENS_METRIC = "cost.daily.tokens"
OPENCODE_MTD_METRIC = "cost.month_to_date.usd"
OPENCODE_LAST_MONTH_METRIC = "cost.last_month.usd"
OPENCODE_GO_PROVIDER = "opencode-go"

TOKEN_COLUMNS = (
    ("input", "input_tokens"),
    ("output", "output_tokens"),
    ("cache_read", "cache_read_tokens"),
    ("cache_write_5m", "cache_write_5m_tokens"),
    ("cache_write_1h", "cache_write_1h_tokens"),
)


class ExportError(RuntimeError):
    """A source or sink failed; main exits non-zero so the CronJob retries."""


def _env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if value is None or value == "":
        raise ExportError(f"{name} is required")
    return value


def _hmac_sha256(key: bytes, message: str) -> bytes:
    return hmac.new(key, message.encode("utf-8"), hashlib.sha256).digest()


def sigv4_headers(
    *,
    method: str,
    host: str,
    path: str,
    query: str,
    headers: dict[str, str],
    payload: bytes,
    region: str,
    service: str,
    access_key: str,
    secret_key: str,
    session_token: str | None = None,
    now: dt.datetime | None = None,
) -> dict[str, str]:
    """Return the request headers needed for AWS Signature Version 4.

    The caller supplies the non-signature headers; this adds host, x-amz-date,
    optional x-amz-security-token, and authorization. Header values are trimmed
    and header names lower-cased for the canonical request. The standard test
    vector (GET / on example.amazonaws.com, 2015-08-30T12:36:00Z) is checked by
    scripts/verify/test-cost-exporter.py.
    """
    now = now or dt.datetime.now(UTC)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")

    canonical = {key.lower(): str(value).strip() for key, value in headers.items()}
    canonical["host"] = host
    canonical["x-amz-date"] = amz_date
    if session_token:
        canonical["x-amz-security-token"] = session_token

    signed_headers = ";".join(sorted(canonical))
    canonical_headers = "".join(
        f"{key}:{canonical[key]}\n" for key in sorted(canonical)
    )
    canonical_uri = urllib.parse.quote(path or "/", safe="/~-._")
    payload_hash = hashlib.sha256(payload).hexdigest()
    canonical_request = "\n".join(
        [
            method.upper(),
            canonical_uri,
            query,
            canonical_headers,
            signed_headers,
            payload_hash,
        ]
    )
    scope = f"{date_stamp}/{region}/{service}/aws4_request"
    string_to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            amz_date,
            scope,
            hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
        ]
    )
    signing_key = _hmac_sha256(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    signing_key = _hmac_sha256(signing_key, region)
    signing_key = _hmac_sha256(signing_key, service)
    signing_key = _hmac_sha256(signing_key, "aws4_request")
    signature = hmac.new(
        signing_key, string_to_sign.encode("utf-8"), hashlib.sha256
    ).hexdigest()

    out = dict(headers)
    out["Host"] = host
    out["X-Amz-Date"] = amz_date
    if session_token:
        out["X-Amz-Security-Token"] = session_token
    out["Authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )
    return out


def http_request(
    url: str,
    *,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    body: bytes | None = None,
    timeout: int = 30,
    retries: int = 2,
    sleep=time.sleep,
) -> bytes:
    """Make one HTTP request with small retry/backoff for transient failures."""
    last_error: Exception | None = None
    for attempt in range(retries + 1):
        try:
            request = urllib.request.Request(
                url, data=body, headers=headers or {}, method=method
            )
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return response.read()
        except urllib.error.HTTPError as exc:
            data = exc.read()[:1000].decode("utf-8", "replace")
            last_error = ExportError(
                f"{method} {url} returned HTTP {exc.code}: {data}"
            )
            if exc.code not in (429, 500, 502, 503, 504) or attempt == retries:
                raise last_error
        except urllib.error.URLError as exc:
            last_error = ExportError(f"{method} {url} failed: {exc.reason}")
            if attempt == retries:
                raise last_error
        sleep(2 * (attempt + 1))
    assert last_error is not None
    raise last_error


def fetch_aws_daily(
    *,
    access_key: str,
    secret_key: str,
    session_token: str | None,
    start_day: dt.date,
    end_day: dt.date,
) -> dict[tuple[str, str], float]:
    """Return {(day, service): UnblendedCost} for [start_day, end_day)."""
    results: dict[tuple[str, str], float] = defaultdict(float)
    next_token: str | None = None
    while True:
        request_body: dict[str, Any] = {
            "TimePeriod": {
                "Start": start_day.isoformat(),
                "End": end_day.isoformat(),
            },
            "Granularity": "DAILY",
            "Metrics": ["UnblendedCost"],
            "GroupBy": [{"Type": "DIMENSION", "Key": "SERVICE"}],
        }
        if next_token:
            request_body["NextPageToken"] = next_token
        payload = json.dumps(request_body, separators=(",", ":")).encode("utf-8")
        headers = sigv4_headers(
            method="POST",
            host=AWS_CE_HOST,
            path="/",
            query="",
            headers={
                "Content-Type": "application/x-amz-json-1.1",
                "X-Amz-Target": AWS_CE_TARGET,
            },
            payload=payload,
            region=AWS_CE_REGION,
            service="ce",
            access_key=access_key,
            secret_key=secret_key,
            session_token=session_token,
        )
        raw = http_request(
            f"https://{AWS_CE_HOST}/",
            method="POST",
            headers=headers,
            body=payload,
        )
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise ExportError(f"AWS Cost Explorer returned non-JSON: {exc}") from exc

        for period in data.get("ResultsByTime", []):
            day = period["TimePeriod"]["Start"]
            for group in period.get("Groups", []):
                keys = group.get("Keys") or []
                if not keys:
                    continue
                amount = group.get("Metrics", {}).get("UnblendedCost", {}).get(
                    "Amount"
                )
                if amount is None:
                    continue
                results[(day, keys[0])] += float(amount)
        next_token = data.get("NextPageToken")
        if not next_token:
            break
    return dict(results)


def fetch_opencode_usage(
    *,
    api_key: str,
    base_url: str,
    range_value: str,
) -> list[dict[str, Any]]:
    """Return aggregated OpenCode usage rows by day/provider/model.

    The Console endpoint returns one row per day, user/service account,
    provider, and model. Multiple users are folded together because the
    dashboard tracks spend, not individuals.
    """
    url = f"{base_url}?range={urllib.parse.quote(range_value)}"
    raw = http_request(
        url,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Accept": "text/csv",
            # Cloudflare rejects Python's default urllib user agent.
            "User-Agent": "curl/8.10.1",
        },
    )
    reader = csv.DictReader(io.StringIO(raw.decode("utf-8")))
    if not reader.fieldnames:
        raise ExportError("OpenCode usage export returned no header row")

    aggregated: dict[tuple[str, str, str], dict[str, float]] = defaultdict(
        lambda: defaultdict(float)
    )
    for raw_row in reader:
        row = {
            (key or "").strip(): (value or "").strip()
            for key, value in raw_row.items()
        }
        day = row.get("day", "")
        provider = row.get("provider", "")
        model = row.get("model", "")
        if not (day and provider and model):
            continue
        key = (day, provider, model)
        aggregated[key]["cost_usd"] += float(row.get("cost_usd") or 0)
        for _, column in TOKEN_COLUMNS:
            aggregated[key][column] += int(float(row.get(column) or 0))
        aggregated[key]["requests"] += int(float(row.get("requests") or 0))

    return [
        {
            "day": day,
            "provider": provider,
            "model": model,
            "cost_usd": values["cost_usd"],
            "tokens": {
                name: int(values[column]) for name, column in TOKEN_COLUMNS
            },
            "requests": int(values["requests"]),
        }
        for (day, provider, model), values in sorted(aggregated.items())
    ]


def fetch_opencode_go_usage(
    *,
    api_key: str,
    base_url: str,
) -> dict[str, dict[str, Any]]:
    """Return allowance percentages by window from the OpenCode Go API."""
    raw = http_request(
        base_url,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Accept": "application/json",
            "User-Agent": "curl/8.10.1",
        },
    )
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ExportError(f"OpenCode Go usage returned non-JSON: {exc}") from exc
    usage = data.get("usage") if isinstance(data, dict) else None
    if not isinstance(usage, dict):
        raise ExportError("OpenCode Go usage response is missing usage windows")

    parsed: dict[str, dict[str, Any]] = {}
    for window, entry in usage.items():
        if not isinstance(entry, dict):
            continue
        try:
            percent = float(entry.get("percent", 0))
        except (TypeError, ValueError):
            continue
        parsed[str(window)] = {
            "percent": percent,
            "status": str(entry.get("status", "")),
            "resets_at": str(entry.get("resetsAt", "")),
        }
    if not parsed:
        raise ExportError("OpenCode Go usage response has no valid windows")
    return parsed


def _day_ns(day: dt.date) -> int:
    return int(
        dt.datetime(day.year, day.month, day.day, tzinfo=UTC).timestamp()
        * 1_000_000_000
    )


def _month_key(day: dt.date) -> tuple[int, int]:
    return (day.year, day.month)


def _previous_month(day: dt.date) -> tuple[int, int]:
    first = day.replace(day=1)
    previous = first - dt.timedelta(days=1)
    return (previous.year, previous.month)


def build_samples(
    *,
    aws_daily: dict[tuple[str, str], float],
    opencode_usage: list[dict[str, Any]],
    today: dt.date,
    now_ns: int,
    lookback_days: int = 30,
    go_monthly_usd: float = 10.0,
    go_usage: dict[str, dict[str, Any]] | None = None,
) -> list[dict[str, Any]]:
    """Turn raw source rows into OTLP gauge samples."""
    samples: list[dict[str, Any]] = []
    daily_start = today - dt.timedelta(days=lookback_days)

    def add(
        metric: str,
        value: float,
        attrs: dict[str, str],
        time_ns: int,
        *,
        unit: str = "USD",
        description: str = "",
    ) -> None:
        samples.append(
            {
                "name": metric,
                "value": float(value),
                "attrs": {k: v for k, v in attrs.items() if v != ""},
                "time_ns": int(time_ns),
                "unit": unit,
                "description": description,
            }
        )

    # Per-day AWS service cost.
    for (day_str, service), amount in sorted(aws_daily.items()):
        day = dt.date.fromisoformat(day_str)
        if not (daily_start <= day < today):
            continue
        if abs(amount) < 1e-9:
            continue
        add(
            DAILY_USD_METRIC,
            amount,
            {
                "cost.source": "aws",
                "cost.kind": "service",
                "cost.basis": "paid",
                "cost.service": service,
                "cost.currency": "USD",
            },
            _day_ns(day),
            description="Daily AWS UnblendedCost by service in USD",
        )

    # Per-day OpenCode usage cost and tokens.
    for row in opencode_usage:
        day = dt.date.fromisoformat(row["day"])
        if not (daily_start <= day < today):
            continue
        provider = row["provider"]
        model = row["model"]
        if abs(row["cost_usd"]) >= 1e-9:
            if provider == OPENCODE_GO_PROVIDER:
                add(
                    GO_USAGE_METRIC,
                    row["cost_usd"],
                    {
                        "cost.source": "opencode",
                        "cost.kind": "allowance",
                        "cost.basis": "allowance",
                        "cost.provider": provider,
                        "cost.model": model,
                        "cost.currency": "USD",
                    },
                    _day_ns(day),
                    description="Daily OpenCode Go allowance usage at list price in USD",
                )
            else:
                add(
                    DAILY_USD_METRIC,
                    row["cost_usd"],
                    {
                        "cost.source": "opencode",
                        "cost.kind": "usage",
                        "cost.basis": "paid",
                        "cost.provider": provider,
                        "cost.model": model,
                        "cost.currency": "USD",
                    },
                    _day_ns(day),
                    description="Daily OpenCode Console balance-billed usage in USD",
                )
        for token_type, tokens in row["tokens"].items():
            if tokens <= 0:
                continue
            add(
                OPENCODE_TOKENS_METRIC,
                tokens,
                {
                    "cost.source": "opencode",
                    "cost.provider": provider,
                    "cost.model": model,
                    "token.type": token_type,
                },
                _day_ns(day),
                unit="{token}",
                description="Daily OpenCode token usage by type",
            )

    # OpenCode Go plan allowance usage from the inference API. This is not
    # billed USD; it shows how much of the subscription allowance is consumed.
    for window, entry in sorted((go_usage or {}).items()):
        add(
            GO_ALLOWANCE_PERCENT_METRIC,
            entry.get("percent", 0),
            {
                "cost.source": "opencode",
                "cost.provider": OPENCODE_GO_PROVIDER,
                "cost.window": window,
                "cost.status": str(entry.get("status", "")),
                "cost.resets_at": str(entry.get("resets_at", "")),
            },
            now_ns,
            unit="percent",
            description="OpenCode Go plan allowance used by window",
        )

    # Flat Go subscription amortised over each UTC month's days.
    if go_monthly_usd > 0:
        for offset in range(lookback_days, 0, -1):
            day = today - dt.timedelta(days=offset)
            days_in_month = calendar.monthrange(day.year, day.month)[1]
            add(
                DAILY_USD_METRIC,
                go_monthly_usd / days_in_month,
                {
                    "cost.source": "opencode",
                    "cost.kind": "subscription",
                    "cost.basis": "paid",
                    "cost.provider": OPENCODE_GO_PROVIDER,
                    "cost.model": "Go subscription",
                    "cost.currency": "USD",
                },
                _day_ns(day),
                description="OpenCode Go flat monthly subscription amortised daily",
            )

    # Calendar-month totals from all fetched rows (including today's partial
    # usage when the source has it) at the exporter run timestamp.
    current_month = _month_key(today)
    previous_month = _previous_month(today)
    aws_by_month: dict[tuple[int, int], float] = defaultdict(float)
    for (day_str, _service), amount in aws_daily.items():
        day = dt.date.fromisoformat(day_str)
        aws_by_month[_month_key(day)] += amount
    opencode_by_month: dict[tuple[int, int], float] = defaultdict(float)
    for row in opencode_usage:
        if row["provider"] == OPENCODE_GO_PROVIDER:
            continue
        day = dt.date.fromisoformat(row["day"])
        opencode_by_month[_month_key(day)] += row["cost_usd"]

    current_days = calendar.monthrange(today.year, today.month)[1]
    prev_days = calendar.monthrange(previous_month[0], previous_month[1])[1]
    if go_monthly_usd > 0:
        opencode_by_month[current_month] += go_monthly_usd * today.day / current_days
        opencode_by_month[previous_month] += go_monthly_usd

    summaries = (
        (OPENCODE_MTD_METRIC, "month_to_date", current_month),
        (OPENCODE_LAST_MONTH_METRIC, "last_month", previous_month),
    )
    for metric, period, month in summaries:
        for source, values in (
            ("aws", aws_by_month.get(month, 0.0)),
            ("opencode", opencode_by_month.get(month, 0.0)),
        ):
            add(
                metric,
                values,
                {
                    "cost.source": source,
                    "cost.kind": "summary",
                    "cost.basis": "paid",
                    "cost.period": period,
                    "cost.currency": "USD",
                },
                now_ns,
                description=f"{period} cost by source in USD",
            )

    return samples


def otlp_payload(samples: list[dict[str, Any]]) -> dict[str, Any]:
    """Build an OTLP/HTTP JSON ExportMetricsServiceRequest."""
    grouped: dict[tuple[str, str, str], list[dict[str, Any]]] = defaultdict(list)
    for sample in samples:
        grouped[
            (sample["name"], sample["unit"], sample.get("description", ""))
        ].append(sample)

    metrics = []
    for (name, unit, description), rows in sorted(grouped.items()):
        points = []
        for row in sorted(
            rows, key=lambda item: (item["time_ns"], sorted(item["attrs"].items()))
        ):
            points.append(
                {
                    "attributes": [
                        {"key": key, "value": {"stringValue": value}}
                        for key, value in sorted(row["attrs"].items())
                    ],
                    "timeUnixNano": str(row["time_ns"]),
                    "asDouble": row["value"],
                }
            )
        metrics.append(
            {
                "name": name,
                "description": description,
                "unit": unit,
                "gauge": {"dataPoints": points},
            }
        )

    return {
        "resourceMetrics": [
            {
                "resource": {
                    "attributes": [
                        {
                            "key": "service.name",
                            "value": {"stringValue": "cost-exporter"},
                        },
                        {
                            "key": "service.namespace",
                            "value": {"stringValue": "signoz"},
                        },
                        {
                            "key": "deployment.environment",
                            "value": {"stringValue": "homelab"},
                        },
                    ]
                },
                "scopeMetrics": [
                    {
                        "scope": {"name": "homelab.cost-exporter", "version": "1.0.0"},
                        "metrics": metrics,
                    }
                ],
            }
        ]
    }


def post_otlp(endpoint: str, payload: dict[str, Any]) -> None:
    url = endpoint.rstrip("/")
    if not url.endswith("/v1/metrics"):
        url = url + "/v1/metrics"
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    raw = http_request(
        url,
        method="POST",
        headers={"Content-Type": "application/json"},
        body=body,
        timeout=45,
    )
    try:
        response = json.loads(raw or b"{}")
    except json.JSONDecodeError:
        return
    partial = response.get("partialSuccess") if isinstance(response, dict) else None
    if partial and (
        partial.get("rejectedDataPoints")
        or partial.get("rejectedLogRecords")
        or partial.get("errorMessage")
    ):
        raise ExportError(f"SigNoz OTLP partially rejected metrics: {partial}")


def run(*, dry_run: bool = False, now: dt.datetime | None = None) -> dict[str, Any]:
    now = now or dt.datetime.now(UTC)
    today = now.date()
    now_ns = int(now.timestamp() * 1_000_000_000)
    lookback_days = int(os.environ.get("LOOKBACK_DAYS", "30"))
    go_monthly_usd = float(os.environ.get("OPENCODE_GO_MONTHLY_USD", "10"))

    previous_month_first = _previous_month(today)
    aws_start = dt.date(previous_month_first[0], previous_month_first[1], 1)
    # Cost Explorer's End is exclusive; tomorrow includes today's partial row if
    # Cost Explorer has published one.
    aws_end = today + dt.timedelta(days=1)

    aws_daily = fetch_aws_daily(
        access_key=_env("AWS_ACCESS_KEY_ID"),
        secret_key=_env("AWS_SECRET_ACCESS_KEY"),
        session_token=os.environ.get("AWS_SESSION_TOKEN"),
        start_day=aws_start,
        end_day=aws_end,
    )
    opencode_api_key = _env("OPENCODE_USAGE_API_KEY")
    opencode_usage = fetch_opencode_usage(
        api_key=opencode_api_key,
        base_url=os.environ.get(
            "OPENCODE_USAGE_URL", "https://opencode.ai/console/api/v2/usage/export"
        ),
        range_value=os.environ.get("OPENCODE_USAGE_RANGE", "90d"),
    )
    go_usage: dict[str, dict[str, Any]] = {}
    try:
        go_usage = fetch_opencode_go_usage(
            api_key=opencode_api_key,
            base_url=os.environ.get(
                "OPENCODE_GO_USAGE_URL", "https://opencode.ai/inference/go/v1/usage"
            ),
        )
    except ExportError as exc:
        print(
            f"cost-exporter: warning: OpenCode Go allowance source unavailable: {exc}",
            file=sys.stderr,
        )

    samples = build_samples(
        aws_daily=aws_daily,
        opencode_usage=opencode_usage,
        today=today,
        now_ns=now_ns,
        lookback_days=lookback_days,
        go_monthly_usd=go_monthly_usd,
        go_usage=go_usage,
    )
    payload = otlp_payload(samples)

    if dry_run:
        counts: dict[str, int] = defaultdict(int)
        for sample in samples:
            counts[sample["name"]] += 1
        summary = {
            "samples": len(samples),
            "metrics": dict(sorted(counts.items())),
            "aws_services": sorted({service for (_day, service) in aws_daily}),
            "opencode_models": sorted(
                {f"{row['provider']}/{row['model']}" for row in opencode_usage}
            ),
            "go_allowance_windows": sorted(go_usage),
            "today": today.isoformat(),
        }
        print(json.dumps(summary, indent=2, sort_keys=True))
        return summary

    post_otlp(
        os.environ.get(
            "OTLP_ENDPOINT",
            "http://signoz-otel-collector.signoz.svc.cluster.local:4318",
        ),
        payload,
    )
    print(
        f"cost-exporter: published {len(samples)} samples "
        f"({len(aws_daily)} AWS daily rows, {len(opencode_usage)} OpenCode daily rows) "
        f"for {today.isoformat()}"
    )
    return {"samples": len(samples)}


def main(argv: list[str]) -> int:
    dry_run = "--dry-run" in argv
    try:
        run(dry_run=dry_run)
    except ExportError as exc:
        print(f"cost-exporter: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
