#!/usr/bin/env bash
# verify-sandbox-config.sh — static checks for the spec 35 sandbox model/egress wiring.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS %s\n' "$*"; }

CONFIG="manifests/cluster/agent-sandbox/configmap.yaml"
ESO="manifests/cluster/agent-sandbox/external-secret.yaml"
SANDBOX="manifests/cluster/agent-sandbox/sandbox.yaml"
SQUID="manifests/cluster/squid/configmap.yaml"

for f in "$CONFIG" "$ESO" "$SANDBOX" "$SQUID"; do
  [ -f "$f" ] || fail "missing $f"
done

# Sandbox config: Strata remains default, opencode-go is opt-in, key from env,
# web tools stay disabled and no MCP servers are added.
grep -q '"model": "strata/qwen3.8-flash-next"' "$CONFIG" || fail "Strata is not the default model"
grep -q '"opencode-go"' "$CONFIG" || fail "opencode-go provider missing"
grep -q '"deepseek-v4.1-flash"' "$CONFIG" || fail "deepseek-v4.1-flash model missing"
grep -q '{env:OPENCODE_API_KEY}' "$CONFIG" || fail "OPENCODE_API_KEY env substitution missing"
grep -q '"webfetch": false' "$CONFIG" || fail "webfetch is not disabled"
grep -q '"websearch": false' "$CONFIG" || fail "websearch is not disabled"
if grep -q '"mcp"' "$CONFIG"; then fail "unexpected MCP config in sandbox"; fi
grep -q '"/home/agent/nixos/images/opencode-sandbox/AGENTS.md"' "$CONFIG" \
  || fail "sandbox config does not load the sandbox-specific AGENTS.md"
pass "sandbox config keeps Strata default, adds opt-in opencode-go, denies web tools, no MCP, and loads sandbox AGENTS.md"

# ExternalSecret + sandbox env wiring.
grep -q 'secretKey: opencode-api-key' "$ESO" || fail "ExternalSecret has no opencode-api-key"
if grep -q 'REPLACE_WITH_' "$ESO"; then fail "ExternalSecret still contains a placeholder UUID"; fi
grep -q 'name: OPENCODE_API_KEY' "$SANDBOX" || fail "sandbox pod has no OPENCODE_API_KEY env"
grep -q 'key: opencode-api-key' "$SANDBOX" || fail "sandbox env does not source opencode-api-key"
pass "ESO and sandbox pod wire OPENCODE_API_KEY"

# Squid: exactly one allowed hostname via dstdomain + sni, peek/splice only.
grep -q 'acl opencode_dst dstdomain opencode.ai' "$SQUID" || fail "missing dstdomain ACL"
grep -q 'acl opencode_sni ssl::server_name opencode.ai' "$SQUID" || fail "missing SNI ACL"
grep -q 'http_access allow CONNECT opencode_dst opencode_sni' "$SQUID" || fail "missing allow rule"
grep -q 'ssl_bump peek step1' "$SQUID" || fail "missing peek step1"
grep -q 'ssl_bump splice all' "$SQUID" || fail "missing splice all"
if grep -q 'ssl_bump bump' "$SQUID"; then fail "TLS decryption (ssl_bump bump) is forbidden"; fi
if grep -qE 'dstdomain .*(github|npmjs)' "$SQUID"; then fail "extra unexpected domain allowlisted"; fi
deny_line="$(grep -n 'http_access deny all' "$SQUID" | head -1 | cut -d: -f1)"
allow_line="$(grep -n 'http_access allow CONNECT opencode_dst opencode_sni' "$SQUID" | head -1 | cut -d: -f1)"
[ "$allow_line" -lt "$deny_line" ] || fail "allow rule is not above deny all"
pass "squid allows only opencode.ai via dstdomain+SNI above deny, peek/splice unchanged"

# Local Whisper transcriber reachability: hostAlias + NO_PROXY hostname + a
# single port-443 egress rule to bee-gpu-server's tailnet IP. No general egress.
NETPOL="manifests/cluster/agent-sandbox/networkpolicy.yaml"
python3 - "$SANDBOX" "$NETPOL" <<'PY'
import re
import sys

sandbox = open(sys.argv[1]).read()
netpol = open(sys.argv[2]).read()
hostname = "bee-gpu-server.tail6d2e9b.ts.net"

alias_block = sandbox.split("hostAliases:", 1)[1].split("securityContext:", 1)[0]
entries = re.split(r"\n\s*-\s+ip:", alias_block)[1:]
if not any(
    entry.splitlines()[0].strip().strip("\"'") == "100.127.170.8" and hostname in entry
    for entry in entries
):
    sys.exit("hostAliases does not map 100.127.170.8 to " + hostname)

no_proxy = re.search(r"name:\s*NO_PROXY\s*\n\s*value:\s*(\S+)", sandbox)
if not no_proxy or hostname not in no_proxy.group(1).split(","):
    sys.exit("NO_PROXY does not contain " + hostname)

rules = re.split(r"\n\s*-\s+to:", netpol)[1:]
if not any(
    re.search(r"cidr:\s*100\.127\.170\.8/32\b", rule)
    and re.search(r"protocol:\s*TCP\b", rule)
    and re.search(r"port:\s*443\b", rule)
    for rule in rules
):
    sys.exit("NetworkPolicy has no TCP/443 egress rule for 100.127.170.8/32")

for rule in rules:
    if re.search(r"port:\s*443\b", rule) and not re.search(r"cidr:\s*100\.127\.170\.8/32\b", rule):
        sys.exit("port 443 egress is allowed for a peer other than 100.127.170.8/32")
if re.search(r"cidr:\s*(?:0\.0\.0\.0/0|::/0)\b", netpol):
    sys.exit("agent-sandbox NetworkPolicy allows general internet egress")
PY
pass "sandbox hostAliases/NO_PROXY/NetworkPolicy wire the tailnet transcriber on port 443 only"

# Local dictation: transcription provider/model, read-only GUI plugin mount, and
# minimal plugin capability. The plugin must not touch model selection.
python3 - "$CONFIG" "$SANDBOX" <<'PY'
import json
import re
import sys

config_text = open(sys.argv[1]).read()
sandbox_text = open(sys.argv[2]).read()


def block(text, key):
    lines = text.splitlines()
    marker = f"  {key}: |"
    try:
        start = lines.index(marker)
    except ValueError:
        sys.exit(f"ConfigMap is missing key {key}")
    out = []
    for line in lines[start + 1 :]:
        if line.startswith("    "):
            out.append(line[4:])
        elif not line.strip():
            out.append("")
        else:
            break
    return "\n".join(out).rstrip("\n") + "\n"


config = json.loads(block(config_text, "opencode.json"))
plugins = config.get("plugins")
if "./plugins/whisper-dictation" not in (plugins or []):
    sys.exit("opencode.json does not load ./plugins/whisper-dictation")

provider = (config.get("providers") or {}).get("whisper-local")
if not isinstance(provider, dict):
    sys.exit("opencode.json has no whisper-local transcription provider")
if provider.get("package") != "@opencode/ai/providers/openai-compatible":
    sys.exit("whisper-local provider package is not openai-compatible")
base_url = (provider.get("settings") or {}).get("baseURL")
if base_url != "https://bee-gpu-server.tail6d2e9b.ts.net/v1":
    sys.exit(f"whisper-local baseURL is wrong: {base_url!r}")
model = (provider.get("models") or {}).get("large-v3-turbo")
if not isinstance(model, dict):
    sys.exit("whisper-local has no large-v3-turbo model")
if model.get("type") != "transcription":
    sys.exit("large-v3-turbo model type is not transcription")
if model.get("package") != "@opencode/ai/protocols/openai-transcription":
    sys.exit("large-v3-turbo model does not use the openai-transcription protocol")
if "apiKey" in json.dumps(provider) or "apiKey" in json.dumps(model):
    sys.exit("whisper-local provider must not inline a credential; it is tailnet-only")

manifest = block(config_text, "whisper-dictation.plugin.toml")
if 'id = "whisper-dictation"' not in manifest:
    sys.exit("plugin.toml id is not whisper-dictation")
if 'entry = "init.js"' not in manifest:
    sys.exit("plugin.toml entry is not init.js")
matches = re.findall(r"capabilities\s*=\s*\[([^\]]*)\]", manifest)
if len(matches) != 1:
    sys.exit("plugin.toml must declare capabilities exactly once")
capabilities = [item.strip().strip('"\'') for item in matches[0].split(",") if item.strip()]
if capabilities != ["microphone"]:
    sys.exit(f"plugin capabilities must be only microphone, got {capabilities!r}")

plugin_js = block(config_text, "whisper-dictation.init.js")
required = [
    "Audio.StartCaptureAsync",
    "StopAsync",
    "Server.RequestAsync",
    "/api/experimental/generate/transcription",
    "Composer.InsertText",
    "whisper-local",
    "large-v3-turbo",
    'mime: "audio/wav"',
]
for token in required:
    if token not in plugin_js:
        sys.exit(f"plugin init.js is missing {token}")
if "SetModel(" in plugin_js or "SetModel " in plugin_js:
    sys.exit("plugin must not change chat model selection")

for key, path in [
    ("whisper-dictation.plugin.toml", "plugins/whisper-dictation/plugin.toml"),
    ("whisper-dictation.init.js", "plugins/whisper-dictation/init.js"),
]:
    if not re.search(rf"key:\s*{re.escape(key)}\s*\n\s*path:\s*{re.escape(path)}", sandbox_text):
        sys.exit(f"sandbox volume does not project {key} to {path}")
if "name: opencode-sandbox-config" not in sandbox_text:
    sys.exit("sandbox volume does not reference opencode-sandbox-config")
PY
pass "dictation provider/model, read-only plugin mount, and microphone-only capability are wired"

echo "OK: sandbox config verification passed"
