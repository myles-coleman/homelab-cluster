#!/usr/bin/env python3
"""Verify the phone-research guard: Open WebUI chat + SearXNG web search, no
code/write tooling, and egress fenced to public web + in-cluster SearXNG.

The feature is deliberately narrow: the chat UI may search the web through the
self-hosted SearXNG and fetch result pages from the public internet, but it
must not expose workspace tools, functions, tool servers, code execution,
sub-agents, memories, notes, automations, channels or webhooks. NetworkPolicy
keeps both pods from reaching cluster-private or tailnet addresses.

Requires PyYAML (pinned by scripts/tools.env for task check). Run directly or
through `task check`.
"""

import json
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
DEPLOY = ROOT / "manifests/cluster/open-webui/deployment.yaml"
OW_NETPOL = ROOT / "manifests/cluster/open-webui/network-policy.yaml"
SEARX_NETPOL = ROOT / "manifests/cluster/searxng/network-policy.yaml"
SEARX_KUST = ROOT / "manifests/cluster/searxng/kustomization.yaml"
SEARX_QUERY_URL = "http://searxng.searxng.svc.cluster.local/search"
PRIVATE_CIDRS = {
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "169.254.0.0/16",
    "100.64.0.0/10",
}


def fail(message: str) -> None:
    print(f"FAIL {message}", file=sys.stderr)
    raise SystemExit(1)


def pass_(message: str) -> None:
    print(f"PASS {message}")


def load_docs(path: Path) -> list[dict]:
    if not path.is_file():
        fail(f"missing {path.relative_to(ROOT)}")
    docs = [doc for doc in yaml.safe_load_all(path.read_text()) if doc]
    if not docs:
        fail(f"{path.relative_to(ROOT)} is empty")
    return docs


def env_entries(deployment: dict) -> list[dict]:
    containers = deployment["spec"]["template"]["spec"]["containers"]
    container = next(c for c in containers if c["name"] == "open-webui")
    return container.get("env", [])


def env_map(deployment: dict) -> dict[str, str]:
    out: dict[str, str] = {}
    for item in env_entries(deployment):
        if "value" in item:
            out[item["name"]] = str(item["value"])
    return out


def is_private_rule(rule: dict) -> bool:
    """True when an ipBlock rule excludes the cluster/tailnet address space."""
    for peer in rule.get("to", []) + rule.get("from", []):
        block = peer.get("ipBlock") if isinstance(peer, dict) else None
        if not block:
            continue
        if block.get("cidr") in ("0.0.0.0/0", "::/0"):
            return PRIVATE_CIDRS.issubset(set(block.get("except", [])))
    return False


def has_public_egress(egress: list[dict], ports: set[int]) -> bool:
    for rule in egress:
        if not is_private_rule(rule):
            continue
        rule_ports = {
            p.get("port") for p in rule.get("ports", []) if p.get("protocol") == "TCP"
        }
        if ports.issubset(rule_ports) and all(
            (p.get("protocol"), p.get("port")) in {("TCP", 80), ("TCP", 443)}
            for p in rule.get("ports", [])
        ):
            return True
    return False


def namespace_rule(rules: list[dict], direction: str, namespace: str, port: int) -> bool:
    peer_key = "to" if direction == "egress" else "from"
    for rule in rules:
        peers = rule.get(peer_key, [])
        if not any(
            isinstance(peer, dict)
            and peer.get("namespaceSelector", {})
            .get("matchLabels", {})
            .get("kubernetes.io/metadata.name")
            == namespace
            for peer in peers
        ):
            continue
        if any(
            p.get("protocol") == "TCP" and p.get("port") == port
            for p in rule.get("ports", [])
        ):
            return True
    return False


# ── Open WebUI Deployment: web search on, code/write tooling off ─────────────

deployment = load_docs(DEPLOY)[0]
env = env_map(deployment)

truthy = {
    "ENABLE_WEB_SEARCH": "True",
}
falsy_names = [
    "ENABLE_PLUGINS",
    "ENABLE_CODE_INTERPRETER",
    "ENABLE_CODE_EXECUTION",
    "ENABLE_SUBAGENTS",
    "ENABLE_MEMORIES",
    "ENABLE_AUTOMATIONS",
    "ENABLE_CALENDAR",
    "ENABLE_NOTES",
    "ENABLE_CHANNELS",
    "ENABLE_USER_WEBHOOKS",
    "ENABLE_VERSION_UPDATE_CHECK",
    "ENABLE_COMMUNITY_SHARING",
]
for name, expected in truthy.items():
    if env.get(name) != expected:
        fail(f"Deployment {name} must be {expected!r}, got {env.get(name)!r}")
for name in falsy_names:
    if env.get(name) != "False":
        fail(f"Deployment {name} must be 'False', got {env.get(name)!r}")

for name in (
    "USER_PERMISSIONS_FEATURES_CODE_INTERPRETER",
    "USER_PERMISSIONS_FEATURES_IMAGE_GENERATION",
    "USER_PERMISSIONS_FEATURES_MEMORIES",
    "USER_PERMISSIONS_FEATURES_AUTOMATIONS",
    "USER_PERMISSIONS_FEATURES_CALENDAR",
    "USER_PERMISSIONS_FEATURES_USER_WEBHOOKS",
    "USER_PERMISSIONS_WORKSPACE_TOOLS_ACCESS",
    "USER_PERMISSIONS_WORKSPACE_SKILLS_ACCESS",
):
    if env.get(name) != "False":
        fail(f"Deployment {name} must be 'False', got {env.get(name)!r}")
if env.get("USER_PERMISSIONS_FEATURES_WEB_SEARCH") != "True":
    fail("Deployment USER_PERMISSIONS_FEATURES_WEB_SEARCH must be 'True'")

if env.get("WEB_SEARCH_ENGINE") != "searxng":
    fail(f"WEB_SEARCH_ENGINE must be 'searxng', got {env.get('WEB_SEARCH_ENGINE')!r}")
query_url = env.get("SEARXNG_QUERY_URL", "")
if not query_url.startswith(SEARX_QUERY_URL):
    fail(f"SEARXNG_QUERY_URL must use the in-cluster SearXNG Service, got {query_url!r}")
if "<query>" not in query_url:
    fail("SEARXNG_QUERY_URL must contain the <query> placeholder")
if "searxng.cowlab.org" in query_url:
    fail("SEARXNG_QUERY_URL must not use the LAN public hostname")
if env.get("WEB_SEARCH_RESULT_COUNT") != "5":
    fail(f"WEB_SEARCH_RESULT_COUNT must be '5', got {env.get('WEB_SEARCH_RESULT_COUNT')!r}")
if env.get("WEB_SEARCH_CONCURRENT_REQUESTS") != "1":
    fail("WEB_SEARCH_CONCURRENT_REQUESTS must be '1' to avoid engine rate limits")
if env.get("WEB_LOADER_CONCURRENT_REQUESTS") != "2":
    fail("WEB_LOADER_CONCURRENT_REQUESTS must be '2'")
if not env.get("WEB_LOADER_TIMEOUT"):
    fail("WEB_LOADER_TIMEOUT must set a bounded timeout")
if not env.get("WEB_FETCH_MAX_CONTENT_LENGTH"):
    fail("WEB_FETCH_MAX_CONTENT_LENGTH must cap fetched pages")

metadata_raw = env.get("DEFAULT_MODEL_METADATA")
if not metadata_raw:
    fail("DEFAULT_MODEL_METADATA is missing")
try:
    metadata = json.loads(metadata_raw)
except json.JSONDecodeError as exc:
    fail(f"DEFAULT_MODEL_METADATA is not valid JSON: {exc}")

capabilities = metadata.get("capabilities", {})
for key in ("builtin_tools", "web_search"):
    if capabilities.get(key) is not True:
        fail(f"DEFAULT_MODEL_METADATA capabilities.{key} must be true")
for key in (
    "code_interpreter",
    "image_generation",
    "memory",
    "terminal",
):
    if capabilities.get(key) is not False:
        fail(f"DEFAULT_MODEL_METADATA capabilities.{key} must be false")
if metadata.get("defaultFeatureIds") != ["web_search"]:
    fail("DEFAULT_MODEL_METADATA defaultFeatureIds must start web search by default")

builtin = metadata.get("builtinTools", {})
for key in ("code_interpreter", "image_generation", "memory", "chats", "notes",
            "knowledge", "files", "channels", "notifications", "tasks",
            "automations", "calendar", "subagents", "skills"):
    if builtin.get(key) is not False:
        fail(f"DEFAULT_MODEL_METADATA builtinTools.{key} must be false")
for key in ("time", "user_input", "web_search"):
    if builtin.get(key) is not True:
        fail(f"DEFAULT_MODEL_METADATA builtinTools.{key} must be true")

# ── Second OpenAI-compatible provider: DeepSeek via OpenCode Go ─────────────

urls = [u.strip() for u in env.get("OPENAI_API_BASE_URLS", "").split(";") if u.strip()]
expected_urls = [
    "http://100.127.170.8:8080/v1",
    "https://opencode.ai/zen/go/v1",
]
if urls != expected_urls:
    fail(f"OPENAI_API_BASE_URLS must be {expected_urls!r}, got {urls!r}")

keys_entry = next(
    (item for item in env_entries(deployment) if item["name"] == "OPENAI_API_KEYS"),
    None,
)
if not keys_entry:
    fail("OPENAI_API_KEYS env entry is missing")
ref = keys_entry.get("valueFrom", {}).get("secretKeyRef", {})
if ref.get("name") != "open-webui-openai-keys" or ref.get("key") != "api-keys":
    fail(
        "OPENAI_API_KEYS must come from secret open-webui-openai-keys key api-keys, "
        f"got {ref!r}"
    )

try:
    api_configs = json.loads(env.get("OPENAI_API_CONFIGS", "{}"))
except json.JSONDecodeError as exc:
    fail(f"OPENAI_API_CONFIGS is not valid JSON: {exc}")
if api_configs.get("0", {}).get("enable", True) is not True:
    fail("OPENAI_API_CONFIGS[0] must keep the Strata connection enabled")
opencode_cfg = api_configs.get("1", {})
if opencode_cfg.get("enable") is not True:
    fail("OPENAI_API_CONFIGS[1] must enable the OpenCode Go connection")
if opencode_cfg.get("model_ids") != ["deepseek-v4.1-flash"]:
    fail(
        "OPENAI_API_CONFIGS[1].model_ids must be exactly ['deepseek-v4.1-flash'], "
        f"got {opencode_cfg.get('model_ids')!r}"
    )
headers = opencode_cfg.get("headers", {})
if not isinstance(headers, dict):
    fail("OPENAI_API_CONFIGS[1].headers must be an object")
user_agent = headers.get("User-Agent", "")
if not user_agent or user_agent.lower().startswith(("python", "aiohttp", "httpx")):
    fail(
        "OPENAI_API_CONFIGS[1].headers.User-Agent must identify Open WebUI, "
        f"got {user_agent!r} (OpenCode Go rejects generic HTTP-library agents)"
    )
session_header = headers.get("x-opencode-session", "")
if "{{CHAT_ID}}" not in session_header:
    fail(
        "OPENAI_API_CONFIGS[1].headers.x-opencode-session must include "
        f"{{{{CHAT_ID}}}} for per-chat routing, got {session_header!r}"
    )

eso_docs = load_docs(ROOT / "manifests/cluster/open-webui/external-secret.yaml")
keys_eso = next(
    (
        doc
        for doc in eso_docs
        if doc.get("metadata", {}).get("name") == "open-webui-openai-keys"
    ),
    None,
)
if not keys_eso:
    fail("external-secret.yaml must define ExternalSecret open-webui-openai-keys")
target = keys_eso.get("spec", {}).get("target", {})
if target.get("name") != "open-webui-openai-keys":
    fail("open-webui-openai-keys target name must match")
template_data = target.get("template", {}).get("data", {})
template = template_data.get("api-keys", "")
if not (
    ".STRATA_KEY" in template
    and ".OPENCODE_KEY" in template
    and ";" in template
):
    fail("open-webui-openai-keys template must join STRATA_KEY and OPENCODE_KEY with ';'")
eso_data = {
    item["secretKey"]: item["remoteRef"]["key"]
    for item in keys_eso.get("spec", {}).get("data", [])
}
if eso_data.get("STRATA_KEY") != "d7fae6eb-9ce4-46f5-a0bf-3585692fe49d":
    fail("STRATA_KEY must read the shared Strata Vaultwarden note")
if eso_data.get("OPENCODE_KEY") != "69c92627-426a-4f02-8051-8abbf5fa01ee":
    fail("OPENCODE_KEY must read the shared OpenCode Go Vaultwarden note")

# Importable skills: instruction-only, selected per chat and injected when the
# model's Skills built-in category stays off (no create_skill/update_skill_files).
skills_root = ROOT / "manifests/cluster/open-webui/skills"


def frontmatter(path: Path) -> tuple[str, str, str]:
    text = path.read_text()
    if not text.startswith("---\n"):
        fail(f"{path.relative_to(ROOT)} must start with YAML frontmatter")
    end = text.find("\n---\n", 4)
    if end == -1:
        fail(f"{path.relative_to(ROOT)} frontmatter is not closed")
    meta: dict[str, str] = {}
    for line in text[4:end].splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            meta[key.strip()] = value.strip()
    return meta.get("name", ""), meta.get("description", ""), text[end + 5 :]


for skill_id in ("research", "grilling"):
    skill_path = skills_root / skill_id / "SKILL.md"
    if not skill_path.is_file():
        fail(f"missing importable skill {skill_path.relative_to(ROOT)}")
    name, description, body = frontmatter(skill_path)
    if name != skill_id or not description:
        fail(f"{skill_path.relative_to(ROOT)} must declare name: {skill_id} and a description")
    if len(description) > 1024:
        fail(f"{skill_path.relative_to(ROOT)} description exceeds 1024 characters")

research_body = (skills_root / "research/SKILL.md").read_text()
if "search_web" not in research_body or "fetch_url" not in research_body:
    fail("research skill must use the built-in search_web and fetch_url tools")
for forbidden in ("vault-write", "vault-path", "~/ai-skills", "background agent"):
    if forbidden in research_body:
        fail(f"research skill still assumes agent-harness capability: {forbidden!r}")

grilling_body = (skills_root / "grilling/SKILL.md").read_text()
if "sub-agent" in grilling_body or "subagent" in grilling_body:
    fail("grilling skill must not ask the chat model to spawn sub-agents")

pass_("Open WebUI enables SearXNG search only; plugins, code, write and agent tools are off")
pass_("Open WebUI exposes DeepSeek via OpenCode Go with key sourced from the shared note")
pass_("importable research and grilling skills are chat-only and fit the no-write-tool boundary")

# ── Open WebUI NetworkPolicy ─────────────────────────────────────────────────

ow_policy = load_docs(OW_NETPOL)[0]
egress = ow_policy["spec"].get("egress", [])
ingress = ow_policy["spec"].get("ingress", [])
if not namespace_rule(egress, "egress", "searxng", 8080):
    fail("open-webui egress must allow the searxng namespace on TCP/8080")
if not any(
    any(
        peer.get("ipBlock", {}).get("cidr") == "100.127.170.8/32"
        for peer in rule.get("to", [])
        if isinstance(peer, dict)
    )
    and any(p.get("protocol") == "TCP" and p.get("port") == 8080 for p in rule.get("ports", []))
    for rule in egress
):
    fail("open-webui egress must keep the Strata tailnet rule on TCP/8080")
if not has_public_egress(egress, {80, 443}):
    fail("open-webui public egress must be 80/443 only with private ranges excluded")
for rule in egress:
    for peer in rule.get("to", []):
        block = peer.get("ipBlock") if isinstance(peer, dict) else None
        if block and block.get("cidr") in ("0.0.0.0/0", "::/0"):
            if not PRIVATE_CIDRS.issubset(set(block.get("except", []))):
                fail("open-webui broad egress is missing the private-range exclusions")
            for p in rule.get("ports", []):
                if (p.get("protocol"), p.get("port")) not in {("TCP", 80), ("TCP", 443), ("UDP", 53), ("TCP", 53)}:
                    fail(f"open-webui broad egress allows unexpected port {p}")
if len(ingress) != 1 or not any(
    any(
        peer.get("namespaceSelector", {}).get("matchLabels", {}).get("kubernetes.io/metadata.name")
        == "traefik"
        for peer in rule.get("from", [])
        if isinstance(peer, dict)
    )
    and any(p.get("protocol") == "TCP" and p.get("port") == 8080 for p in rule.get("ports", []))
    for rule in ingress
):
    fail("open-webui ingress must remain Traefik-only on 8080")
pass_("open-webui NetworkPolicy allows SearXNG + public web, not private/tailnet hosts")

# ── SearXNG NetworkPolicy ────────────────────────────────────────────────────

kust = load_docs(SEARX_KUST)[0]
if "network-policy.yaml" not in kust.get("resources", []):
    fail("searxng kustomization must include network-policy.yaml")

searx_policies = load_docs(SEARX_NETPOL)
deny = next(
    (p for p in searx_policies if p.get("metadata", {}).get("name") == "default-deny"),
    None,
)
if not deny:
    fail("searxng network-policy.yaml must define default-deny")
if deny["spec"].get("podSelector") != {}:
    fail("searxng default-deny must select every pod")
if set(deny["spec"].get("policyTypes", [])) != {"Ingress", "Egress"}:
    fail("searxng default-deny must cover Ingress and Egress")

allow = next(
    (p for p in searx_policies if p.get("metadata", {}).get("name") != "default-deny"),
    None,
)
if not allow:
    fail("searxng network-policy.yaml must define the allow policy")
if allow["spec"].get("podSelector", {}).get("matchLabels", {}).get("app") != "searxng":
    fail("searxng allow policy must select app: searxng")
searx_ingress = allow["spec"].get("ingress", [])
searx_egress = allow["spec"].get("egress", [])

if not namespace_rule(searx_ingress, "ingress", "open-webui", 8080):
    fail("searxng ingress must allow the open-webui namespace on 8080")
if not namespace_rule(searx_ingress, "ingress", "traefik", 8080):
    fail("searxng ingress must keep the LAN Traefik UI route on 8080")
if not any(
    any(
        peer.get("namespaceSelector", {}).get("matchLabels", {}).get("kubernetes.io/metadata.name")
        == "kube-system"
        for peer in rule.get("to", [])
        if isinstance(peer, dict)
    )
    and any(p.get("protocol") == "UDP" and p.get("port") == 53 for p in rule.get("ports", []))
    and any(p.get("protocol") == "TCP" and p.get("port") == 53 for p in rule.get("ports", []))
    for rule in searx_egress
):
    fail("searxng egress must allow DNS to kube-system")
if not has_public_egress(searx_egress, {80, 443}):
    fail("searxng public egress must be 80/443 only with private ranges excluded")
for rule in searx_egress:
    for peer in rule.get("to", []):
        block = peer.get("ipBlock") if isinstance(peer, dict) else None
        if block and block.get("cidr") in ("0.0.0.0/0", "::/0"):
            if not PRIVATE_CIDRS.issubset(set(block.get("except", []))):
                fail("searxng broad egress is missing the private-range exclusions")
pass_("searxng is default-deny; only open-webui/Traefik reach it, and only public web leaves it")

print("OK: open-webui research verification passed")
