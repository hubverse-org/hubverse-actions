#!/usr/bin/env bash
# Tests for gitlab/mr-comment.sh against a local stub of the GitLab v4 API.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../mr-comment.sh"

failures=0
pass() { echo "ok - $1"; }
fail() {
  echo "not ok - $1"
  shift
  printf '    %s\n' "$@"
  failures=$((failures + 1))
}
expect_equal() {
  local name="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    pass "$name"
  else
    fail "$name" \
      "expected: $(printf '%s' "$expected" | tr '\n' '|')" \
      "actual:   $(printf '%s' "$actual" | tr '\n' '|')"
  fi
}
expect_failure() {
  local name="$1"
  shift
  if "$@" > /dev/null 2>&1; then
    fail "$name" "it succeeded, and was expected to fail"
  else
    pass "$name"
  fi
}

workdir="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$workdir"
}
trap cleanup EXIT

port_file="$workdir/port"
python3 "$here/stub-gitlab-api.py" "$port_file" &
server_pid=$!

for _ in {1..50}; do
  [ -s "$port_file" ] && break
  sleep 0.1
done
if [ ! -s "$port_file" ]; then
  echo "stub GitLab API server failed to start" >&2
  exit 1
fi

base_url="http://127.0.0.1:$(cat "$port_file")"
api_url="$base_url/api/v4"

reset_api() {
  local payload='{}'
  if [ "$#" -gt 0 ]; then
    payload="$1"
  fi
  printf '%s' "$payload" | curl -sf -X POST -H "Content-Type: application/json" --data-binary @- "$base_url/__reset" > /dev/null || exit 1
}

get_state() {
  curl -sf "$base_url/__state"
}

summary="$workdir/summary.md"
printf '## Validation\n\n:white_check_mark: All checks passed.' > "$summary"

run_comment() {
  CI_API_V4_URL="$api_url" \
    CI_PROJECT_ID="123" \
    CI_MERGE_REQUEST_IID="7" \
    GITLAB_MR_COMMENT_TOKEN="test-token" \
    bash "$script" "$@" > /dev/null 2>&1
}

# --- No-token and skip paths ---

reset_api
CI_API_V4_URL="$api_url" CI_PROJECT_ID="123" CI_MERGE_REQUEST_IID="7" \
  GITLAB_MR_COMMENT_TOKEN="" bash "$script" "$summary" "test-header" > /dev/null 2>&1
expect_equal "no token: exits 0" "0" "$?"
expect_equal "no token: makes no API calls" "0" "$(get_state | jq '.requests | length')"

reset_api
CI_API_V4_URL="$api_url" CI_PROJECT_ID="123" CI_MERGE_REQUEST_IID="" \
  GITLAB_MR_COMMENT_TOKEN="test-token" bash "$script" "$summary" "test-header" > /dev/null 2>&1
expect_equal "no MR IID: exits 0" "0" "$?"
expect_equal "no MR IID: makes no API calls" "0" "$(get_state | jq '.requests | length')"

reset_api
empty_file="$workdir/empty.md"
: > "$empty_file"
run_comment "$empty_file" "test-header"
expect_equal "empty summary: exits 0" "0" "$?"
expect_equal "empty summary: makes no API calls" "0" "$(get_state | jq '.requests | length')"

# --- Input guards (fail before any API call) ---

reset_api
expect_failure "header with colon is rejected" run_comment "$summary" "bad:header"
expect_equal "invalid header: makes no API calls" "0" "$(get_state | jq '.requests | length')"

reset_api
expect_failure "revision closing HTML comment is rejected" run_comment "$summary" "ok-header" "abc --> <script>"
expect_equal "invalid revision: makes no API calls" "0" "$(get_state | jq '.requests | length')"

# --- Create and edit sticky comment (no revision) ---

reset_api
run_comment "$summary" "submission-validation"
expect_equal "create sticky: exits 0" "0" "$?"
state="$(get_state)"
expect_equal "create sticky: last request is POST" "POST" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"
expect_equal "create sticky: sends PRIVATE-TOKEN" "test-token" "$(printf '%s' "$state" | jq -r '.requests[-1].token')"
expect_equal "create sticky: creates 1 note" "1" "$(printf '%s' "$state" | jq '.notes | length')"
expect_equal "create sticky: body starts with marker and has no footer" \
  "<!-- hubverse-comment:submission-validation -->
## Validation

:white_check_mark: All checks passed." \
  "$(printf '%s' "$state" | jq -r '.notes[0].body')"

printf '## Validation\n\n:x: Failed.' > "$summary"
run_comment "$summary" "submission-validation"
expect_equal "edit sticky: exits 0" "0" "$?"
state="$(get_state)"
expect_equal "edit sticky: last request is PUT" "PUT" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"
expect_equal "edit sticky: targets note 1" "/api/v4/projects/123/merge_requests/7/notes/1" \
  "$(printf '%s' "$state" | jq -r '.requests[-1].path')"
expect_equal "edit sticky: keeps 1 note" "1" "$(printf '%s' "$state" | jq '.notes | length')"
expect_equal "edit sticky: updates body in place" \
  "<!-- hubverse-comment:submission-validation -->
## Validation

:x: Failed." \
  "$(printf '%s' "$state" | jq -r '.notes[0].body')"

# --- Revision behaviour (same revision edits, new revision creates, SHA abbreviated) ---

reset_api
printf 'Result A.' > "$summary"
run_comment "$summary" "submission-validation" "rev-a"
printf 'Result A updated.' > "$summary"
run_comment "$summary" "submission-validation" "rev-a"
state="$(get_state)"
expect_equal "same revision: edits in place via PUT" "PUT" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"
expect_equal "same revision: keeps 1 note" "1" "$(printf '%s' "$state" | jq '.notes | length')"
expect_equal "non-SHA revision: includes revision footer" \
  "<!-- hubverse-comment:submission-validation:rev-a -->
Result A updated.

---
<sub>Results for revision \`rev-a\`</sub>" \
  "$(printf '%s' "$state" | jq -r '.notes[0].body')"

printf 'Result B.' > "$summary"
run_comment "$summary" "submission-validation" "0123456789abcdef0123456789abcdef01234567"
state="$(get_state)"
expect_equal "new revision: creates new note via POST" "POST" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"
expect_equal "new revision: now has 2 notes" "2" "$(printf '%s' "$state" | jq '.notes | length')"
expect_equal "SHA revision: abbreviates commit to 7 chars in footer" \
  "<!-- hubverse-comment:submission-validation:0123456789abcdef0123456789abcdef01234567 -->
Result B.

---
<sub>Results for commit \`0123456\`</sub>" \
  "$(printf '%s' "$state" | jq -r '.notes[0].body')"

# --- Author ownership check (ignore planted marker from another user) ---

reset_api '{"user_id": 42, "notes": [{"id": 9, "body": "<!-- hubverse-comment:submission-validation -->\nspoofed", "author": {"id": 99}}]}'
printf 'Real result.' > "$summary"
run_comment "$summary" "submission-validation"
state="$(get_state)"
expect_equal "other author's marker: posts new note instead of editing" "POST" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"
expect_equal "other author's marker: leaves original note untouched" "2" "$(printf '%s' "$state" | jq '.notes | length')"

# --- Pagination (find existing note on page 2) ---

page2_fixture="$(jq -n '
  {
    user_id: 42,
    notes: (
      [range(1; 101) | {id: ., body: "other note", author: {id: 99}}]
      + [{id: 500, body: "<!-- hubverse-comment:submission-validation -->\nold", author: {id: 42}}]
    )
  }
')"
reset_api "$page2_fixture"
printf 'Updated on page 2.' > "$summary"
run_comment "$summary" "submission-validation"
state="$(get_state)"
expect_equal "pagination: edits note found on page 2 via PUT" "PUT" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"
expect_equal "pagination: targets note 500" "/api/v4/projects/123/merge_requests/7/notes/500" \
  "$(printf '%s' "$state" | jq -r '.requests[-1].path')"

# --- /user failure fallback ---

reset_api '{"user_id": 42, "fail_user": true, "notes": [{"id": 1, "body": "<!-- hubverse-comment:submission-validation -->\nold", "author": {"id": 42}}]}'
printf 'Fallback post.' > "$summary"
run_comment "$summary" "submission-validation"
expect_equal "/user failure: exits 0" "0" "$?"
state="$(get_state)"
expect_equal "/user failure: falls back to POST" "POST" "$(printf '%s' "$state" | jq -r '.requests[-1].method')"

if [ "$failures" -gt 0 ]; then
  echo "$failures failing case(s)"
  exit 1
fi
echo "all mr-comment cases passed"
