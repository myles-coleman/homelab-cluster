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

echo "OK: sandbox config verification passed"
