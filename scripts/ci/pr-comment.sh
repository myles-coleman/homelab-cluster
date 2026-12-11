#!/usr/bin/env bash
# pr-comment.sh — create or update one sticky pull-request comment.
#
# The conftest advisory job posts a report on every run. Posting a new comment
# each time buried the discussion, so the first comment carrying a marker is
# edited in place and none is created while one exists. That decision used to be
# eighteen lines of inline gh api; here it can be tested against a fake gh.
#
# Usage:
#   scripts/ci/pr-comment.sh --marker MARKER --body-file FILE [--pr N] [--repo OWNER/NAME]
#   scripts/ci/pr-comment.sh --help
#
# A comment is "ours" when its body starts with MARKER, which should be an HTML
# comment so it stays invisible. The first match is updated; with no match a new
# comment is posted.
#
# --pr and --repo default to $PR and $GITHUB_REPOSITORY, which the workflow
# already sets. GH_TOKEN must be in the environment for gh api to authenticate.
#
# Exit: 0 when the comment was created or updated; 2 on a usage error; 1 when gh
# fails. An empty or missing body file is an error rather than a blank comment.
set -euo pipefail

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' \
    "${BASH_SOURCE[0]}"
}

die() { printf 'pr-comment: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'pr-comment: %s\n' "$*" >&2; usage >&2; exit 2; }

marker=""
body_file=""
pr="${PR:-}"
repo="${GITHUB_REPOSITORY:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --marker)
      [ "$#" -ge 2 ] || usage_error "--marker needs a value"
      marker="$2"; shift 2 ;;
    --body-file)
      [ "$#" -ge 2 ] || usage_error "--body-file needs a value"
      body_file="$2"; shift 2 ;;
    --pr)
      [ "$#" -ge 2 ] || usage_error "--pr needs a value"
      pr="$2"; shift 2 ;;
    --repo)
      [ "$#" -ge 2 ] || usage_error "--repo needs a value"
      repo="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage_error "unknown argument '$1'" ;;
  esac
done

[ -n "$marker" ] || usage_error "--marker is required"
[ -n "$body_file" ] || usage_error "--body-file is required"
[ -n "$pr" ] || usage_error "no pull request: pass --pr or set PR"
[ -n "$repo" ] || usage_error "no repository: pass --repo or set GITHUB_REPOSITORY"

case "$marker" in
  *$'\n'*) usage_error "--marker must be a single line" ;;
esac

[ -f "$body_file" ] || die "body file not found: $body_file"
[ -s "$body_file" ] || die "body file is empty: $body_file"
command -v gh >/dev/null 2>&1 || die "gh is required but not on PATH"

body="$(cat "$body_file")"

# gh's --jq is a program with no argument channel, so the marker is escaped into
# the expression. Quotes and backslashes are enough for the HTML-comment markers
# this is used with; a newline is rejected above.
jq_marker="${marker//\\/\\\\}"
jq_marker="${jq_marker//\"/\\\"}"

existing="$(gh api "repos/${repo}/issues/${pr}/comments" \
  --paginate \
  --jq ".[] | select(.body | startswith(\"${jq_marker}\")) | .id" \
  | head -1)"

if [ -n "$existing" ]; then
  gh api -X PATCH "repos/${repo}/issues/comments/${existing}" \
    -f body="$body" >/dev/null
  printf 'updated comment %s\n' "$existing"
else
  gh api -X POST "repos/${repo}/issues/${pr}/comments" \
    -f body="$body" >/dev/null
  printf 'created comment\n'
fi
