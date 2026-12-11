#!/usr/bin/env bash
# Fixtures for scripts/ci/pr-comment.sh, run against a fake gh on PATH.
#
# The behaviour worth pinning is idempotency: a second run must edit the comment
# it posted last time, not stack another one on the pull request. The fake `gh`
# records its arguments and answers the list call from GH_EXISTING, so both
# branches are exercised without touching GitHub.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${ROOT}/scripts/ci/pr-comment.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

BIN="${TMP}/bin"
GH_LOG="${TMP}/gh.log"
mkdir -p "$BIN"
cat > "${BIN}/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
case " $* " in
  *" --jq "*)
    [ -n "${GH_EXISTING:-}" ] && printf '%s\n' "${GH_EXISTING}"
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "${BIN}/gh"

fail=0
checks=0
ok() { checks=$((checks + 1)); printf 'PASS  %s\n' "$*"; }
bad() { checks=$((checks + 1)); fail=1; printf 'FAIL  %s\n' "$*"; }

expect_text() { # NAME HAYSTACK NEEDLE
  if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 (missing '$3')"; fi
}
no_text() { # NAME HAYSTACK NEEDLE
  if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 (found '$3')"; else ok "$1"; fi
}
expect_rc() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (exit $3, want $2)"; fi; }

OUT=""
RC=0
# invoke EXISTING_ID -- ARGS...
invoke() {
  local existing="$1"; shift
  [ "$1" = "--" ] && shift
  : > "$GH_LOG"
  RC=0
  OUT="$(env -u PR -u GITHUB_REPOSITORY \
    GH_LOG="$GH_LOG" GH_EXISTING="$existing" PATH="${BIN}:${PATH}" \
    "$SCRIPT" "$@" 2>&1)" || RC=$?
}
log() { cat "$GH_LOG"; }

BODY="${TMP}/body.md"
printf '<!-- conftest-advisory -->\n\n3 findings\nsecond line\n' > "$BODY"
MARK='<!-- conftest-advisory -->'

# --- an existing comment is edited, not duplicated -------------------------
invoke 123 -- --marker "$MARK" --body-file "$BODY" --pr 5 --repo o/r
expect_rc "update run exits 0" 0 "$RC"
expect_text "update run reports the comment id" "$OUT" "updated comment 123"
expect_text "update run PATCHes the comment" "$(log)" "-X PATCH repos/o/r/issues/comments/123"
no_text "update run does not POST a second comment" "$(log)" "-X POST"
expect_text "update run sends the whole body" "$(log)" "3 findings"
expect_text "update run sends the body's second line" "$(log)" "second line"

# --- with no existing comment, one is created ------------------------------
invoke "" -- --marker "$MARK" --body-file "$BODY" --pr 5 --repo o/r
expect_rc "create run exits 0" 0 "$RC"
expect_text "create run reports creation" "$OUT" "created comment"
expect_text "create run POSTs to the issue" "$(log)" "-X POST repos/o/r/issues/5/comments"
no_text "create run does not PATCH" "$(log)" "-X PATCH"

# --- PR and repository come from the environment ---------------------------
RC=0
: > "$GH_LOG"
OUT="$(env PR=9 GITHUB_REPOSITORY=o/env \
  GH_LOG="$GH_LOG" GH_EXISTING="" PATH="${BIN}:${PATH}" \
  "$SCRIPT" --marker "$MARK" --body-file "$BODY" 2>&1)" || RC=$?
expect_rc "env defaults exit 0" 0 "$RC"
expect_text "env defaults address the right issue" "$(log)" "repos/o/env/issues/9/comments"

# --- usage and input errors ------------------------------------------------
invoke "" -- --body-file "$BODY" --pr 5 --repo o/r
expect_rc "missing --marker exits 2" 2 "$RC"
invoke "" -- --marker "$MARK" --pr 5 --repo o/r
expect_rc "missing --body-file exits 2" 2 "$RC"
invoke "" -- --marker "$MARK" --body-file "${TMP}/nope.md" --pr 5 --repo o/r
expect_rc "missing body file exits 1" 1 "$RC"
: > "${TMP}/empty.md"
invoke "" -- --marker "$MARK" --body-file "${TMP}/empty.md" --pr 5 --repo o/r
expect_rc "empty body file exits 1" 1 "$RC"
invoke "" -- --marker "$MARK" --body-file "$BODY" --repo o/r
expect_rc "missing PR exits 2" 2 "$RC"
invoke "" -- --marker "$(printf 'a\nb')" --body-file "$BODY" --pr 5 --repo o/r
expect_rc "multi-line marker exits 2" 2 "$RC"

if [ "$fail" -ne 0 ]; then
  printf '\n%d check(s) failed\n' "$checks" >&2
  exit 1
fi
printf '\nAll %d checks passed.\n' "$checks"
