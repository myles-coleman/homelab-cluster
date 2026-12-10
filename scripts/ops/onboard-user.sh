#!/usr/bin/env bash
# onboard-user.sh — give one enrolled user access to the homelab applications.
#
# Authentik's Google source enrolls any Google account, and membership of the
# `homelab` group is the opt-in allowlist the forward-auth gate checks. That is
# why onboarding is a per-user command and not a blueprint: automating the group
# add would hand every Gmail address the whole homelab. See
# docs/operator-guide/runbooks/user-onboarding.md for the model and the why.
#
# The command is idempotent and does two things:
#   1. adds the user to a group in Authentik (default: homelab);
#   2. clears Open WebUI's `pending` role if the account already exists.
#      New accounts are created as `user` by default, so step 2 only matters for
#      an account that predates that default or was set back to pending.
#
# Usage:
#   scripts/ops/onboard-user.sh <username-or-email> [--group homelab]
#   scripts/ops/onboard-user.sh <username-or-email> [--group homelab] --revoke
#   scripts/ops/onboard-user.sh --help
#
# The identifier is matched against Authentik username OR email, exactly and
# case-insensitively. The username is not the display name: a user named
# "Tayari Coleman" may have enrolled as "Tmoney". Pass the email when unsure.
#
# Environment:
#   AUTHENTIK_NAMESPACE   default: authentik
#   OPENWEBUI_NAMESPACE   default: open-webui
#
# Exit: 0 when the requested state is reached (including "already there"),
#       1 on an error, 2 on a usage error.

set -euo pipefail

AUTHENTIK_NAMESPACE="${AUTHENTIK_NAMESPACE:-authentik}"
OPENWEBUI_NAMESPACE="${OPENWEBUI_NAMESPACE:-open-webui}"
AUTHENTIK_DEPLOY="${AUTHENTIK_DEPLOY:-authentik-server}"
OPENWEBUI_DEPLOY="${OPENWEBUI_DEPLOY:-open-webui}"
OPENWEBUI_DB="${OPENWEBUI_DB:-/app/backend/data/webui.db}"

usage() {
  sed -n '2,/^$/{ s/^# \{0,1\}//; p; }' "$0" | sed -e '$d'
}

die() { echo "onboard-user: $*" >&2; exit 1; }
usage_die() { echo "onboard-user: $*" >&2; echo >&2; usage >&2; exit 2; }

# report_error OUTPUT — print the message from an ONBOARD_ERROR line.
report_error() {
  printf '%s\n' "$1" \
    | grep -m1 '^ONBOARD_ERROR ' \
    | sed 's/^ONBOARD_ERROR //' \
    | python3 -c 'import json,sys; print("onboard-user: " + json.load(sys.stdin).get("message", "unknown error"), file=sys.stderr)'
}

ident=""
group="homelab"
revoke="0"

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --group)
      [ "$#" -ge 2 ] || usage_die "--group needs a value"
      group="$2"
      shift 2
      ;;
    --group=*)
      group="${1#--group=}"
      shift
      ;;
    --revoke)
      revoke="1"
      shift
      ;;
    --)
      shift
      [ "$#" -eq 0 ] || usage_die "unexpected argument: $1"
      ;;
    -*)
      usage_die "unknown option: $1"
      ;;
    *)
      [ -z "$ident" ] || usage_die "unexpected argument: $1"
      ident="$1"
      shift
      ;;
  esac
done

[ -n "$ident" ] || usage_die "missing <username-or-email>"
case "$group" in
  ""|*[!A-Za-z0-9._\ -]*) usage_die "invalid group name: $group" ;;
esac

command -v kubectl >/dev/null 2>&1 || die "kubectl is not on PATH"
command -v python3 >/dev/null 2>&1 || die "python3 is not on PATH"

kubectl -n "$AUTHENTIK_NAMESPACE" get "deploy/$AUTHENTIK_DEPLOY" >/dev/null 2>&1 \
  || die "cannot reach deploy/$AUTHENTIK_DEPLOY in namespace $AUTHENTIK_NAMESPACE (wrong kube context?)"

# ── Authentik: membership is the allowlist ────────────────────────────────────

read -r -d '' AUTHENTIK_PY <<'PY' || true
import json
import os

from authentik.core.models import Group, User

ident = os.environ["IDENT"].strip()
group_name = os.environ["GROUP"]
revoke = os.environ["REVOKE"] == "1"


def emit(kind, payload):
    print("ONBOARD_" + kind + " " + json.dumps(payload))


def fail(message):
    emit("ERROR", {"message": message})
    raise SystemExit(1)


matches = {
    user.pk: user
    for user in list(User.objects.filter(username__iexact=ident))
    + list(User.objects.filter(email__iexact=ident))
    if ident
}
if not matches:
    fail("no Authentik user matches %r (try the email)" % ident)
if len(matches) > 1:
    fail(
        "ambiguous identifier %r; matches: %s"
        % (ident, ", ".join(sorted(user.username for user in matches.values())))
    )

user = next(iter(matches.values()))
group = Group.objects.filter(name=group_name).first()
if group is None:
    fail("no Authentik group named %r" % group_name)

before = user.groups.filter(pk=group.pk).exists()
if revoke:
    user.groups.remove(group)
else:
    user.groups.add(group)
after = user.groups.filter(pk=group.pk).exists()

emit(
    "AUTHENTIK",
    {
        "username": user.username,
        "email": user.email,
        "group": group.name,
        "before": before,
        "after": after,
        "revoked": revoke,
    },
)
PY

auth_output="$(kubectl -n "$AUTHENTIK_NAMESPACE" exec "deploy/$AUTHENTIK_DEPLOY" -- \
  env IDENT="$ident" GROUP="$group" REVOKE="$revoke" \
  ak shell -c "$AUTHENTIK_PY" 2>&1)" || true

if printf '%s\n' "$auth_output" | grep -q '^ONBOARD_ERROR '; then
  report_error "$auth_output"
  exit 1
fi

auth_json="$(printf '%s\n' "$auth_output" | grep -m1 '^ONBOARD_AUTHENTIK ' | sed 's/^ONBOARD_AUTHENTIK //')"
[ -n "$auth_json" ] || {
  printf '%s\n' "$auth_output" >&2
  die "could not read the Authentik result (see output above)"
}

email="$(printf '%s' "$auth_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("email",""))')"

# ── Open WebUI: clear a stale pending role ────────────────────────────────────

webui_status="skipped"
if [ -z "$email" ]; then
  webui_status="no-email"
elif ! kubectl -n "$OPENWEBUI_NAMESPACE" get "deploy/$OPENWEBUI_DEPLOY" >/dev/null 2>&1; then
  webui_status="unreachable"
else
  read -r -d '' WEBUI_PY <<'PY' || true
import json
import os
import sqlite3

email = os.environ["IDENT_EMAIL"].strip().lower()
revoke = os.environ["REVOKE"] == "1"


def emit(kind, payload):
    print("ONBOARD_" + kind + " " + json.dumps(payload))


con = sqlite3.connect(os.environ["DB"], timeout=10)
row = con.execute(
    "select id, email, role from user where lower(email) = ?", (email,)
).fetchone()
if row is None:
    emit("WEBUI", {"email": email, "exists": False})
    raise SystemExit(0)

user_id, user_email, role = row
target = "pending" if revoke else "user"
changed = False
# Never demote an admin, and never "un-revoke" an admin.
if role != "admin" and role != target:
    con.execute("update user set role = ? where id = ?", (target, user_id))
    con.commit()
    changed = True

new_role = con.execute("select role from user where id = ?", (user_id,)).fetchone()[0]
emit(
    "WEBUI",
    {
        "email": user_email,
        "exists": True,
        "role_before": role,
        "role_after": new_role,
        "changed": changed,
    },
)
PY

  webui_output="$(kubectl -n "$OPENWEBUI_NAMESPACE" exec "deploy/$OPENWEBUI_DEPLOY" -- \
    env IDENT_EMAIL="$email" REVOKE="$revoke" DB="$OPENWEBUI_DB" \
    python -c "$WEBUI_PY" 2>&1)" || true

  if printf '%s\n' "$webui_output" | grep -q '^ONBOARD_ERROR '; then
    report_error "$webui_output"
    exit 1
  fi

  webui_json="$(printf '%s\n' "$webui_output" | grep -m1 '^ONBOARD_WEBUI ' | sed 's/^ONBOARD_WEBUI //')"
  if [ -z "$webui_json" ]; then
    printf '%s\n' "$webui_output" >&2
    die "could not read the Open WebUI result (see output above)"
  fi
  webui_status="$webui_json"
fi

# ── Result ────────────────────────────────────────────────────────────────────

AUTH_JSON="$auth_json" WEBUI="$webui_status" python3 <<'PY'
import json
import os

auth = json.loads(os.environ["AUTH_JSON"])
webui_raw = os.environ["WEBUI"]
name = auth["username"] + (" <%s>" % auth["email"] if auth["email"] else "")

if auth["before"] and auth["after"] and not auth["revoked"]:
    print("%s: already a member of %r (no change)" % (name, auth["group"]))
elif not auth["before"] and not auth["after"] and auth["revoked"]:
    print("%s: already not a member of %r (no change)" % (name, auth["group"]))
elif auth["revoked"]:
    print("%s: removed from %r" % (name, auth["group"]))
else:
    print("%s: added to %r" % (name, auth["group"]))

if webui_raw == "no-email":
    print("Open WebUI: skipped (the Authentik account has no email)")
elif webui_raw == "unreachable":
    print("Open WebUI: deployment not reachable; skipped")
elif webui_raw == "skipped":
    print("Open WebUI: skipped")
else:
    webui = json.loads(webui_raw)
    if not webui["exists"]:
        print(
            "Open WebUI: no account yet; it will be created on first sign-in"
        )
    elif webui["role_before"] == webui["role_after"]:
        print("Open WebUI: role already %r (no change)" % webui["role_after"])
    elif webui["changed"]:
        print(
            "Open WebUI: role %r -> %r"
            % (webui["role_before"], webui["role_after"])
        )
    else:
        print("Open WebUI: left %r unchanged" % webui["role_after"])

if not auth["revoked"]:
    print()
    print("Ask them to open https://chat.cowlab.org. If they still see")
    print('"Account Activation Pending", have them hard-reload the page.')
PY
