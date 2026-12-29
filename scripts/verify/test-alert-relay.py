#!/usr/bin/env python3
"""Offline tests for manifests/cluster/alert-relay/config/relay.py.

Stdlib only: `python3 scripts/verify/test-alert-relay.py`.
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import pathlib
import sys
import threading
import unittest
import urllib.error
import urllib.request

sys.dont_write_bytecode = True

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "manifests" / "cluster" / "alert-relay" / "config" / "relay.py"

spec = importlib.util.spec_from_file_location("alert_relay", SCRIPT)
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)


class QuietRelayHandler(relay.Handler):
    def log_message(self, fmt, *args):
        pass


class StubDiscordHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        self.server.requests.append(
            {
                "path": self.path,
                "headers": dict(self.headers.items()),
                "json": json.loads(body),
            }
        )
        self.send_response(204)
        self.end_headers()


class StubDiscordServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, handler):
        super().__init__(address, handler)
        self.requests = []


def start_server(server):
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return thread


def payload(*alerts, status="firing"):
    return {
        "receiver": "homelab-alerts-discord",
        "status": status,
        "alerts": list(alerts),
        "version": "4",
    }


def alert(**overrides):
    base = {
        "status": "firing",
        "labels": {
            "alertname": "Sandbox pod restarted",
            "severity": "warning",
            "component": "sandbox",
        },
        "annotations": {
            "summary": "Sandbox pod restarted",
            "description": "pod=sandbox namespace=agent-sandbox",
        },
        "startsAt": "2026-12-28T12:00:00Z",
        "endsAt": "0001-01-01T00:00:00Z",
        "fingerprint": "abc123",
    }
    base.update(overrides)
    return base


class BuildContentTests(unittest.TestCase):
    def test_firing_alert_is_compact_with_markdown_and_rule_link(self):
        content = relay.build_content(
            payload(
                alert(
                    labels={
                        "alertname": "Sandbox pod restarted",
                        "severity": "warning",
                        "ruleId": "rule-123",
                        "component": "sandbox",
                    },
                    annotations={
                        "summary": "Sandbox pod restarted",
                        "description": "pod=sandbox namespace=agent-sandbox",
                    },
                )
            )
        )

        self.assertIn(
            "🟠 **FIRING** · **Sandbox pod restarted** · `warning`", content
        )
        self.assertIn("> pod=sandbox namespace=agent-sandbox", content)
        self.assertIn(
            "[View in SigNoz](https://signoz.cowlab.org/alerts/overview?ruleId=rule-123)",
            content,
        )
        self.assertEqual(content.count("Sandbox pod restarted"), 1)
        self.assertNotIn("labels:", content)
        self.assertNotIn("component=", content)
        self.assertNotIn("alertname=", content)
        self.assertNotIn("severity=", content)

    def test_critical_severity_uses_red_marker(self):
        content = relay.build_content(
            payload(
                alert(
                    labels={"alertname": "Node is NotReady", "severity": "critical"},
                    annotations={"description": "ready=0"},
                )
            )
        )

        self.assertTrue(content.startswith("🔴 **FIRING** · **Node is NotReady**"))

    def test_resolved_alert_is_short_and_uses_green_marker(self):
        content = relay.build_content(
            payload(
                alert(
                    status="resolved",
                    labels={
                        "alertname": "Sandbox pod restarted",
                        "severity": "warning",
                        "ruleId": "rule-123",
                    },
                    annotations={"description": "should not be repeated on resolve"},
                ),
                status="resolved",
            )
        )

        self.assertIn(
            "🟢 **RESOLVED** · **Sandbox pod restarted** · `warning`", content
        )
        self.assertNotIn("should not be repeated", content)
        self.assertIn(
            "[View in SigNoz](https://signoz.cowlab.org/alerts/overview?ruleId=rule-123)",
            content,
        )

    def test_fallback_link_without_rule_id_points_at_signoz_alerts(self):
        content = relay.build_content(payload(alert()))

        self.assertIn(
            "[View in SigNoz](https://signoz.cowlab.org/alerts/overview)", content
        )

    def test_summary_is_used_when_description_is_missing(self):
        content = relay.build_content(
            payload(
                alert(
                    labels={"alertname": "Something failed", "severity": "warning"},
                    annotations={"summary": "Useful summary"},
                )
            )
        )

        self.assertIn("> Useful summary", content)

    def test_duplicate_summary_is_omitted(self):
        content = relay.build_content(
            payload(
                alert(
                    labels={"alertname": "Same text", "severity": "warning"},
                    annotations={"summary": "Same text"},
                )
            )
        )

        self.assertNotIn("> Same text", content)

    def test_long_description_is_truncated(self):
        content = relay.build_content(
            payload(
                alert(
                    annotations={"description": " ".join(["word"] * 100)},
                )
            )
        )

        self.assertIn("…", content)
        self.assertLess(len(content), 500)

    def test_multiple_alerts_are_combined_into_one_message(self):
        second = alert(
            labels={
                "alertname": "Strata metrics scrape is down",
                "severity": "critical",
                "ruleId": "rule-456",
            },
            annotations={"description": "Strata scrape returned up=0"},
        )

        content = relay.build_content(payload(alert(), second))

        self.assertEqual(content.count("**FIRING**"), 2)
        self.assertIn("Sandbox pod restarted", content)
        self.assertIn("Strata metrics scrape is down", content)
        self.assertIn("ruleId=rule-456", content)

    def test_missing_or_empty_alerts_is_rejected(self):
        with self.assertRaises(ValueError):
            relay.build_content({"status": "firing", "alerts": []})
        with self.assertRaises(ValueError):
            relay.build_content({"status": "firing"})

    def test_long_payload_is_truncated_to_discord_limit(self):
        alerts = [
            alert(
                labels={"alertname": f"Alert {i}", "severity": "warning"},
                annotations={"description": "y" * 1000},
            )
            for i in range(relay.MAX_ALERTS)
        ]

        content = relay.build_content(payload(*alerts))

        self.assertEqual(len(content), relay.MAX_DISCORD_CONTENT)
        self.assertTrue(content.endswith("…"))

    def test_alert_count_is_capped(self):
        alerts = [
            {
                "status": "firing",
                "labels": {"alertname": f"Alert {i}"},
                "annotations": {},
            }
            for i in range(relay.MAX_ALERTS + 2)
        ]

        content = relay.build_content(payload(*alerts))

        self.assertIn("... and 2 more alerts", content)


class WebhookServerTests(unittest.TestCase):
    def setUp(self):
        self.discord = StubDiscordServer(("127.0.0.1", 0), StubDiscordHandler)
        start_server(self.discord)
        self.discord_url = (
            f"http://127.0.0.1:{self.discord.server_address[1]}/api/webhooks/1/token"
        )
        self.relay = relay.RelayServer(("127.0.0.1", 0), QuietRelayHandler, self.discord_url)
        start_server(self.relay)
        self.base_url = f"http://127.0.0.1:{self.relay.server_address[1]}"

    def tearDown(self):
        for server in (self.relay, self.discord):
            server.shutdown()
            server.server_close()

    def post_webhook(self, body):
        request = urllib.request.Request(
            f"{self.base_url}/webhook",
            data=body,
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                return response.status
        except urllib.error.HTTPError as exc:
            return exc.code

    def test_healthz_and_webhook_delivery(self):
        with urllib.request.urlopen(f"{self.base_url}/healthz", timeout=5) as response:
            self.assertEqual(response.status, 200)

        status = self.post_webhook(json.dumps(payload(alert())).encode())

        self.assertEqual(status, 204)
        self.assertEqual(len(self.discord.requests), 1)
        delivered = self.discord.requests[0]
        self.assertEqual(delivered["path"], "/api/webhooks/1/token")
        self.assertEqual(delivered["json"]["allowed_mentions"], {"parse": []})
        self.assertIn("Sandbox pod restarted", delivered["json"]["content"])
        self.assertIn("[View in SigNoz]", delivered["json"]["content"])

    def test_invalid_json_returns_400_without_posting_to_discord(self):
        self.assertEqual(self.post_webhook(b"not json"), 400)
        self.assertEqual(self.discord.requests, [])

    def test_validate_webhook_url_rejects_absent_and_non_discord_urls(self):
        for value in ("", "http://alert-relay/webhook", "https://example.com/hook"):
            with self.assertRaises(ValueError):
                relay.validate_webhook_url(value)
        relay.validate_webhook_url("https://discord.com/api/webhooks/1/token")


if __name__ == "__main__":
    unittest.main()
