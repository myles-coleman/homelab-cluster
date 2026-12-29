#!/usr/bin/env python3
"""Offline tests for manifests/cluster/signoz-k8s-infra/cost-exporter.py."""

from __future__ import annotations

import datetime as dt
import importlib.util
import io
import json
import os
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
EXPORTER_PATH = os.path.join(
    ROOT, "manifests", "cluster", "signoz-k8s-infra", "cost-exporter.py"
)
spec = importlib.util.spec_from_file_location("cost_exporter", EXPORTER_PATH)
exporter = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(exporter)

UTC = dt.timezone.utc


class SigV4Tests(unittest.TestCase):
    def test_aws_test_vector(self):
        headers = exporter.sigv4_headers(
            method="GET",
            host="example.amazonaws.com",
            path="/",
            query="",
            headers={},
            payload=b"",
            region="us-east-1",
            service="service",
            access_key="AKIDEXAMPLE",
            secret_key="wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
            now=dt.datetime(2015, 8, 30, 12, 36, 0, tzinfo=UTC),
        )
        self.assertEqual(
            headers["Authorization"],
            "AWS4-HMAC-SHA256 "
            "Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, "
            "SignedHeaders=host;x-amz-date, "
            "Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31",
        )

    def test_security_token_is_signed(self):
        headers = exporter.sigv4_headers(
            method="POST",
            host="ce.us-east-1.amazonaws.com",
            path="/",
            query="",
            headers={"content-type": "application/x-amz-json-1.1"},
            payload=b"{}",
            region="us-east-1",
            service="ce",
            access_key="AKIDEXAMPLE",
            secret_key="secret",
            session_token="token",
            now=dt.datetime(2026, 12, 29, 0, 0, 0, tzinfo=UTC),
        )
        self.assertIn("x-amz-security-token", headers["Authorization"])
        self.assertEqual(headers["X-Amz-Security-Token"], "token")


class AwsCostTests(unittest.TestCase):
    def test_parses_groups_and_paginates(self):
        pages = [
            {
                "ResultsByTime": [
                    {
                        "TimePeriod": {"Start": "2026-12-27"},
                        "Groups": [
                            {
                                "Keys": ["Amazon EC2"],
                                "Metrics": {"UnblendedCost": {"Amount": "1.25"}},
                            }
                        ],
                    }
                ],
                "NextPageToken": "page-2",
            },
            {
                "ResultsByTime": [
                    {
                        "TimePeriod": {"Start": "2026-12-28"},
                        "Groups": [
                            {
                                "Keys": ["Amazon S3"],
                                "Metrics": {"UnblendedCost": {"Amount": "0.10"}},
                            }
                        ],
                    }
                ]
            },
        ]
        bodies = []
        responses = [json.dumps(page).encode() for page in pages]

        def fake_http(url, *, method, headers, body, **kwargs):
            bodies.append(json.loads(body))
            return responses.pop(0)

        with mock.patch.object(exporter, "http_request", side_effect=fake_http):
            rows = exporter.fetch_aws_daily(
                access_key="AKID",
                secret_key="SECRET",
                session_token=None,
                start_day=dt.date(2026, 12, 27),
                end_day=dt.date(2026, 12, 29),
            )

        self.assertEqual(
            rows,
            {
                ("2026-12-27", "Amazon EC2"): 1.25,
                ("2026-12-28", "Amazon S3"): 0.10,
            },
        )
        self.assertNotIn("NextPageToken", bodies[0])
        self.assertEqual(bodies[1]["NextPageToken"], "page-2")


class OpenCodeUsageTests(unittest.TestCase):
    def test_aggregates_users_by_day_provider_model(self):
        csv_body = (
            "day,user_type,user_id,user_name,provider,model,requests,input_tokens,"
            "output_tokens,cache_read_tokens,cache_write_5m_tokens,"
            "cache_write_1h_tokens,cost_micro_cents,cost_usd\r\n"
            "2026-12-28,member,user_1,a@example.com,opencode,claude-opus-5-5,"
            "2,100,20,30,4,0,500000000,5.00\r\n"
            "2026-12-28,service_account,svcacct_1,ci,opencode,claude-opus-5-5,"
            "1,50,10,0,0,0,100000000,1.00\r\n"
            "2026-12-27,member,user_1,a@example.com,opencode-go,deepseek-v4.1-flash,"
            "3,0,0,0,0,0,0,0.00\r\n"
        ).encode()
        with mock.patch.object(exporter, "http_request", return_value=csv_body):
            rows = exporter.fetch_opencode_usage(
                api_key="key",
                base_url="https://opencode.example/usage",
                range_value="90d",
            )
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["day"], "2026-12-27")
        self.assertEqual(rows[0]["provider"], "opencode-go")
        self.assertEqual(rows[0]["cost_usd"], 0.0)
        self.assertEqual(rows[1]["day"], "2026-12-28")
        self.assertEqual(rows[1]["cost_usd"], 6.0)
        self.assertEqual(rows[1]["requests"], 3)
        self.assertEqual(rows[1]["tokens"]["input"], 150)
        self.assertEqual(rows[1]["tokens"]["cache_write_5m"], 4)


class OpenCodeGoUsageTests(unittest.TestCase):
    def test_parses_allowance_windows(self):
        body = json.dumps(
            {
                "usage": {
                    "rolling": {
                        "status": "ok",
                        "percent": 21,
                        "resetsAt": "2026-12-29T05:36:29.000Z",
                    },
                    "monthly": {
                        "status": "ok",
                        "percent": 13,
                        "resetsAt": "2027-01-18T06:24:09.000Z",
                    },
                }
            }
        ).encode()
        with mock.patch.object(exporter, "http_request", return_value=body) as req:
            usage = exporter.fetch_opencode_go_usage(
                api_key="key", base_url="https://opencode.example/usage"
            )
        self.assertEqual(req.call_args.args[0], "https://opencode.example/usage")
        self.assertEqual(usage["rolling"]["percent"], 21.0)
        self.assertEqual(usage["rolling"]["status"], "ok")
        self.assertEqual(usage["monthly"]["resets_at"], "2027-01-18T06:24:09.000Z")
        self.assertEqual(set(usage), {"rolling", "monthly"})

    def test_missing_usage_is_an_error(self):
        with mock.patch.object(exporter, "http_request", return_value=b"{}"):
            with self.assertRaises(exporter.ExportError):
                exporter.fetch_opencode_go_usage(
                    api_key="key", base_url="https://opencode.example/usage"
                )


class SampleTests(unittest.TestCase):
    def setUp(self):
        self.today = dt.date(2026, 12, 29)
        self.now_ns = int(
            dt.datetime(2026, 12, 29, 6, 17, tzinfo=UTC).timestamp() * 1_000_000_000
        )
        self.aws = {
            ("2026-11-30", "Amazon EC2"): 1.00,
            ("2026-12-01", "Amazon EC2"): 2.00,
            ("2026-12-28", "Amazon S3"): 0.50,
            ("2026-12-29", "Amazon EC2"): 9.99,
        }
        self.opencode = [
            {
                "day": "2026-11-30",
                "provider": "opencode",
                "model": "claude-opus-5-5",
                "cost_usd": 4.00,
                "tokens": {
                    "input": 100,
                    "output": 20,
                    "cache_read": 30,
                    "cache_write_5m": 0,
                    "cache_write_1h": 0,
                },
                "requests": 2,
            },
            {
                "day": "2026-12-28",
                "provider": "opencode",
                "model": "claude-opus-5-5",
                "cost_usd": 3.00,
                "tokens": {
                    "input": 50,
                    "output": 10,
                    "cache_read": 0,
                    "cache_write_5m": 0,
                    "cache_write_1h": 0,
                },
                "requests": 1,
            },
            {
                "day": "2026-12-29",
                "provider": "opencode",
                "model": "claude-opus-5-5",
                "cost_usd": 0.25,
                "tokens": {
                    "input": 5,
                    "output": 1,
                    "cache_read": 0,
                    "cache_write_5m": 0,
                    "cache_write_1h": 0,
                },
                "requests": 1,
            },
            {
                "day": "2026-12-28",
                "provider": "opencode-go",
                "model": "deepseek-v4.1-flash",
                "cost_usd": 6.34,
                "tokens": {
                    "input": 7_500_000,
                    "output": 1_900_000,
                    "cache_read": 622_000_000,
                    "cache_write_5m": 0,
                    "cache_write_1h": 0,
                },
                "requests": 1711,
            },
        ]
        self.go_usage = {
            "rolling": {
                "percent": 21.0,
                "status": "ok",
                "resets_at": "2026-12-29T05:36:29.000Z",
            },
            "monthly": {
                "percent": 13.0,
                "status": "ok",
                "resets_at": "2027-01-18T06:24:09.000Z",
            },
        }

    def samples(self):
        return exporter.build_samples(
            aws_daily=self.aws,
            opencode_usage=self.opencode,
            today=self.today,
            now_ns=self.now_ns,
            lookback_days=30,
            go_monthly_usd=10.0,
            go_usage=self.go_usage,
        )

    def test_daily_samples_exclude_today_and_old_days(self):
        samples = self.samples()
        daily = [
            s
            for s in samples
            if s["name"] == exporter.DAILY_USD_METRIC
            and s["attrs"].get("cost.source") == "aws"
        ]
        days = {
            dt.datetime.fromtimestamp(s["time_ns"] / 1e9, UTC).date().isoformat()
            for s in daily
        }
        self.assertEqual(days, {"2026-11-30", "2026-12-01", "2026-12-28"})
        self.assertFalse(
            any(
                s["attrs"].get("cost.service") == "Amazon EC2" and s["value"] == 9.99
                for s in daily
            )
        )

    def test_subscription_is_amortised_per_month_day(self):
        samples = self.samples()
        subscription = [
            s
            for s in samples
            if s["attrs"].get("cost.kind") == "subscription"
        ]
        self.assertEqual(len(subscription), 30)
        by_day = {
            dt.datetime.fromtimestamp(s["time_ns"] / 1e9, UTC).date().isoformat(): s
            for s in subscription
        }
        # December has 31 days; the window starts 2026-11-29.
        self.assertAlmostEqual(by_day["2026-11-29"]["value"], 10.0 / 30)
        self.assertAlmostEqual(by_day["2026-12-01"]["value"], 10.0 / 31)

    def test_tokens_are_split_by_type_and_only_nonzero(self):
        tokens = [
            s for s in self.samples() if s["name"] == exporter.OPENCODE_TOKENS_METRIC
        ]
        self.assertEqual(
            {(s["attrs"]["token.type"], s["value"]) for s in tokens},
            {
                ("input", 100.0),
                ("output", 20.0),
                ("cache_read", 30.0),
                ("input", 50.0),
                ("output", 10.0),
                ("input", 7_500_000.0),
                ("output", 1_900_000.0),
                ("cache_read", 622_000_000.0),
            },
        )

    def test_month_summaries(self):
        samples = self.samples()
        mtd = {
            s["attrs"]["cost.source"]: s["value"]
            for s in samples
            if s["name"] == exporter.OPENCODE_MTD_METRIC
        }
        last = {
            s["attrs"]["cost.source"]: s["value"]
            for s in samples
            if s["name"] == exporter.OPENCODE_LAST_MONTH_METRIC
        }
        # Current month through today (Dec 29): AWS has Dec 1, Dec 28 and the
        # partial Dec 29 row; OpenCode has Dec 28 + partial Dec 29 + 29/31 of
        # the Go subscription.
        self.assertAlmostEqual(mtd["aws"], 2.50 + 9.99)
        self.assertAlmostEqual(mtd["opencode"], 3.0 + 0.25 + 10.0 * 29 / 31)
        # Previous month is November: AWS Nov 30 plus OpenCode Nov 30 plus the
        # full subscription fee.
        self.assertAlmostEqual(last["aws"], 1.00)
        self.assertAlmostEqual(last["opencode"], 4.00 + 10.0)
        for sample in samples:
            if sample["name"] in (
                exporter.OPENCODE_MTD_METRIC,
                exporter.OPENCODE_LAST_MONTH_METRIC,
            ):
                self.assertEqual(sample["time_ns"], self.now_ns)

    def test_go_usage_is_allowance_not_paid_spend(self):
        samples = self.samples()
        paid_opencode = [
            s
            for s in samples
            if s["name"] == exporter.DAILY_USD_METRIC
            and s["attrs"].get("cost.source") == "opencode"
        ]
        self.assertFalse(
            any(
                s["attrs"].get("cost.provider") == "opencode-go"
                and s["attrs"].get("cost.kind") == "usage"
                for s in paid_opencode
            )
        )
        self.assertTrue(
            all(s["attrs"].get("cost.basis") == "paid" for s in paid_opencode)
        )
        go_usage = [
            s for s in samples if s["name"] == exporter.GO_USAGE_METRIC
        ]
        self.assertEqual(len(go_usage), 1)
        self.assertEqual(go_usage[0]["value"], 6.34)
        self.assertEqual(go_usage[0]["attrs"]["cost.provider"], "opencode-go")
        self.assertEqual(go_usage[0]["attrs"]["cost.basis"], "allowance")

    def test_go_allowance_percent_samples(self):
        samples = self.samples()
        allowance = {
            s["attrs"]["cost.window"]: s
            for s in samples
            if s["name"] == exporter.GO_ALLOWANCE_PERCENT_METRIC
        }
        self.assertEqual(set(allowance), {"rolling", "monthly"})
        self.assertEqual(allowance["rolling"]["value"], 21.0)
        self.assertEqual(allowance["monthly"]["value"], 13.0)
        self.assertEqual(allowance["monthly"]["attrs"]["cost.status"], "ok")
        self.assertEqual(
            allowance["monthly"]["attrs"]["cost.resets_at"],
            "2027-01-18T06:24:09.000Z",
        )
        self.assertEqual(allowance["monthly"]["unit"], "percent")
        self.assertEqual(allowance["monthly"]["time_ns"], self.now_ns)

    def test_otlp_payload_shape(self):
        payload = exporter.otlp_payload(self.samples())
        metrics = payload["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
        names = {metric["name"] for metric in metrics}
        self.assertEqual(
            names,
            {
                "cost.daily.usd",
                "cost.daily.go_usage.usd",
                "cost.go.allowance.percent",
                "cost.daily.tokens",
                "cost.month_to_date.usd",
                "cost.last_month.usd",
            },
        )
        daily = next(m for m in metrics if m["name"] == "cost.daily.usd")
        point = daily["gauge"]["dataPoints"][0]
        self.assertIn("timeUnixNano", point)
        self.assertIn("asDouble", point)
        self.assertEqual(
            {a["key"] for a in point["attributes"]} >= {"cost.source", "cost.kind"},
            True,
        )


class PostTests(unittest.TestCase):
    def test_partial_rejection_raises(self):
        body = json.dumps(
            {"partialSuccess": {"rejectedDataPoints": 3, "errorMessage": "bad"}}
        ).encode()
        with mock.patch.object(exporter, "http_request", return_value=body):
            with self.assertRaises(exporter.ExportError):
                exporter.post_otlp("http://collector:4318", {"resourceMetrics": []})


if __name__ == "__main__":
    unittest.main(verbosity=2)
