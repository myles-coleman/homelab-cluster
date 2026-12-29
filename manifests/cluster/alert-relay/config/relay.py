#!/usr/bin/env python3
"""Translate SigNoz alert webhooks into Discord messages.

SigNoz has no native Discord notification channel. Its generic webhook channel
posts the Prometheus Alertmanager JSON payload, which Discord's incoming webhook
rejects. This internal-only service accepts that payload on /webhook and POSTs
one readable {"content": ...} message to the Discord webhook URL from
DISCORD_WEBHOOK_URL.

Messages are intentionally compact: one status/severity/name line, one quoted
description (firing only), and a link to the rule in SigNoz. Raw labels are
omitted. SigNoz puts the rule UUID in the `ruleId` label, which maps to
<ui>/alerts/overview?ruleId=<uuid>.

Endpoints:
  POST /webhook  Alertmanager-style JSON from SigNoz
  GET  /healthz  liveness/readiness probe
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

MAX_BODY_BYTES = 1_048_576
MAX_ALERTS = 20
MAX_DISCORD_CONTENT = 2000
MAX_DESCRIPTION_CHARS = 280
DISCORD_TIMEOUT_SECONDS = 10
LISTEN_PORT = int(os.environ.get("PORT", "8080"))
SIGNOZ_UI_URL = (
    os.environ.get("SIGNOZ_UI_URL", "https://signoz.cowlab.org").rstrip("/")
    or "https://signoz.cowlab.org"
)

STATUS_EMOJI = {"firing": "🔴", "resolved": "🟢"}
SEVERITY_EMOJI = {"critical": "🔴", "warning": "🟠", "info": "🔵"}


def log(message):
    print(f"alert-relay: {message}", file=sys.stderr, flush=True)


def clean_text(text, limit=MAX_DESCRIPTION_CHARS):
    text = " ".join(str(text).split())
    if len(text) <= limit:
        return text
    cut = text[: limit - 1].rstrip()
    if " " in cut:
        cut = cut.rsplit(" ", 1)[0].rstrip(" ,.;:")
    return cut + "…"


def alert_link(labels):
    rule_id = labels.get("ruleId") or labels.get("rule_id")
    if rule_id:
        query = urllib.parse.urlencode({"ruleId": str(rule_id)})
        return f"{SIGNOZ_UI_URL}/alerts/overview?{query}"
    return f"{SIGNOZ_UI_URL}/alerts/overview"


def format_alert(alert, top_status):
    labels = alert.get("labels") or {}
    annotations = alert.get("annotations") or {}
    status = str(alert.get("status") or top_status or "firing").strip().lower()
    name = clean_text(labels.get("alertname") or "SigNoz alert")
    severity = str(labels.get("severity") or "").strip().lower()

    if status == "resolved":
        emoji = STATUS_EMOJI["resolved"]
    else:
        emoji = SEVERITY_EMOJI.get(severity) or STATUS_EMOJI.get(status, "🔴")
    header = f"{emoji} **{status.upper()}** · **{name}**"
    if severity:
        header += f" · `{severity}`"
    lines = [header]

    if status != "resolved":
        description = annotations.get("description") or annotations.get("summary") or ""
        if not description:
            description = annotations.get("info") or ""
        body = clean_text(description)
        if body and body.lower() != name.lower():
            lines.append(f"> {body}")

    lines.append(f"[View in SigNoz]({alert_link(labels)})")
    return "\n".join(lines)


def build_content(payload):
    if not isinstance(payload, dict):
        raise ValueError("payload must be a JSON object")
    alerts = payload.get("alerts")
    if not isinstance(alerts, list) or not alerts:
        raise ValueError("payload has no alerts")

    top_status = payload.get("status", "firing")
    blocks = []
    for alert in alerts[:MAX_ALERTS]:
        if not isinstance(alert, dict):
            raise ValueError("each alert must be a JSON object")
        blocks.append(format_alert(alert, top_status))
    if len(alerts) > MAX_ALERTS:
        blocks.append(f"... and {len(alerts) - MAX_ALERTS} more alerts")

    content = "\n\n".join(blocks).strip()
    if len(content) > MAX_DISCORD_CONTENT:
        content = content[: MAX_DISCORD_CONTENT - 1].rstrip() + "…"
    return content


def post_discord(webhook_url, content, opener=None):
    opener = opener or urllib.request.urlopen
    body = json.dumps(
        {
            "content": content,
            "allowed_mentions": {"parse": []},
        }
    ).encode("utf-8")
    request = urllib.request.Request(
        webhook_url,
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "User-Agent": "homelab-alert-relay/1.0",
        },
    )
    with opener(request, timeout=DISCORD_TIMEOUT_SECONDS) as response:
        if response.status >= 300:
            raise RuntimeError(f"discord returned HTTP {response.status}")


def validate_webhook_url(url):
    if not url:
        raise ValueError("DISCORD_WEBHOOK_URL is not set")
    if not (
        url.startswith("https://discord.com/api/webhooks/")
        or url.startswith("https://discordapp.com/api/webhooks/")
    ):
        raise ValueError("DISCORD_WEBHOOK_URL must be a Discord webhook URL")


class Handler(BaseHTTPRequestHandler):
    server_version = "alert-relay/1.0"

    def log_message(self, fmt, *args):
        log(fmt % args)

    def reply(self, status, body=b"", content_type="text/plain; charset=utf-8"):
        self.send_response(status)
        if body:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?", 1)[0] == "/healthz":
            self.reply(200, b"ok\n")
        else:
            self.reply(404, b"not found\n")

    def do_POST(self):
        if self.path.split("?", 1)[0] != "/webhook":
            self.reply(404, b"not found\n")
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0:
            self.reply(400, b"missing body\n")
            return
        if length > MAX_BODY_BYTES:
            self.reply(413, b"payload too large\n")
            return

        try:
            payload = json.loads(self.rfile.read(length))
            content = build_content(payload)
        except (ValueError, UnicodeDecodeError) as exc:
            log(f"ignored invalid webhook payload: {exc}")
            self.reply(400, b"invalid payload\n")
            return

        try:
            post_discord(self.server.webhook_url, content)
        except (urllib.error.URLError, RuntimeError, TimeoutError) as exc:
            log(f"discord delivery failed: {exc}")
            self.reply(502, b"discord delivery failed\n")
            return

        self.reply(204)


class RelayServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, handler, webhook_url):
        super().__init__(address, handler)
        self.webhook_url = webhook_url


def main():
    webhook_url = os.environ.get("DISCORD_WEBHOOK_URL", "").strip()
    try:
        validate_webhook_url(webhook_url)
    except ValueError as exc:
        log(f"configuration error: {exc}")
        return 1

    server = RelayServer(("0.0.0.0", LISTEN_PORT), Handler, webhook_url)
    log(f"listening on :{LISTEN_PORT}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
