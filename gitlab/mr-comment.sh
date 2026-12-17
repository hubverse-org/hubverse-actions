#!/usr/bin/env bash
set -euo pipefail

# Post or update a Merge Request comment on GitLab using a hidden HTML marker,
# mirroring hubverse-actions/pr-comment.
#
# Usage: gitlab/mr-comment.sh <summary-file> [header] [revision]

SUMMARY_FILE="${1:-validation-summary.md}"
HEADER="${2:-hubverse-validation}"
REVISION="${3:-}"

if [ -z "${GITLAB_MR_COMMENT_TOKEN:-}" ]; then
  echo "GITLAB_MR_COMMENT_TOKEN is not set; skipping MR comment."
  exit 0
fi

if [ -z "${CI_MERGE_REQUEST_IID:-}" ]; then
  echo "CI_MERGE_REQUEST_IID is not set; skipping MR comment."
  exit 0
fi

if [ ! -s "${SUMMARY_FILE}" ]; then
  echo "Summary file '${SUMMARY_FILE}' is missing or empty; skipping MR comment."
  exit 0
fi

if [[ ! "${HEADER}" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "mr-comment.sh: header must be a slug of letters, digits, '-' or '_'; got '${HEADER}'." >&2
  exit 1
fi

if [ -n "${REVISION}" ] && [[ ! "${REVISION}" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "mr-comment.sh: revision must be letters, digits, '.', '-' or '_'; got '${REVISION}'." >&2
  exit 1
fi

if [ -n "${REVISION}" ]; then
  MARKER="<!-- hubverse-comment:${HEADER}:${REVISION} -->"
else
  MARKER="<!-- hubverse-comment:${HEADER} -->"
fi

FOOTER=""
if [ -n "${REVISION}" ]; then
  if [[ "${REVISION}" =~ ^[0-9a-fA-F]{40}$ ]]; then
    REV_LABEL="commit \`${REVISION:0:7}\`"
  else
    REV_LABEL="revision \`${REVISION}\`"
  fi
  FOOTER=$'\n\n---\n<sub>Results for '"${REV_LABEL}"'</sub>'
fi

# summary.R keeps the summary well under GitLab's comment limit.
PAYLOAD="$(
  jq -n --arg marker "${MARKER}" --rawfile summary "${SUMMARY_FILE}" --arg footer "${FOOTER}" \
    '{body: "\($marker)\n\($summary)\($footer)"}'
)"

gl_api() {
  curl --fail-with-body -sS --connect-timeout 10 --max-time 30 \
    -H "PRIVATE-TOKEN: ${GITLAB_MR_COMMENT_TOKEN}" "$@"
}

# Identify the token's own user ID so we only ever edit comments authored by
# this token (prevents submitters from planting a marker to hijack edits).
TOKEN_USER_ID="$(
  gl_api --retry 2 "${CI_API_V4_URL}/user" \
    | jq -r '.id // empty' 2>/dev/null || true
)"

NOTES_URL="${CI_API_V4_URL}/projects/${CI_PROJECT_ID}/merge_requests/${CI_MERGE_REQUEST_IID}/notes"

# Paginate through MR notes to find an existing comment with the marker.
EXISTING_NOTE_ID=""
if [ -n "${TOKEN_USER_ID}" ]; then
  PAGE=1
  while true; do
    PAGE_JSON="$(gl_api --retry 2 "${NOTES_URL}?per_page=100&sort=desc&page=${PAGE}")"

    EXISTING_NOTE_ID="$(
      printf '%s' "${PAGE_JSON}" \
        | jq -r --arg marker "${MARKER}" --arg uid "${TOKEN_USER_ID}" '
            first(
              .[]
              | select((.body // "") | startswith($marker))
              | select((.author.id | tostring) == $uid)
              | .id
            ) // empty
          '
    )"
    if [ -n "${EXISTING_NOTE_ID}" ]; then
      break
    fi

    NOTE_COUNT="$(printf '%s' "${PAGE_JSON}" | jq 'length')"
    if [ "${NOTE_COUNT}" -lt 100 ]; then
      break
    fi
    PAGE=$((PAGE + 1))
  done
else
  echo "Warning: could not determine token user ID; skipping lookup of existing MR comments." >&2
fi

if [ -n "${EXISTING_NOTE_ID}" ]; then
  echo "Updating existing MR comment (note ${EXISTING_NOTE_ID}, header: ${HEADER})..."
  METHOD=PUT
  TARGET_URL="${NOTES_URL}/${EXISTING_NOTE_ID}"
else
  echo "Posting new MR comment (header: ${HEADER})..."
  METHOD=POST
  TARGET_URL="${NOTES_URL}"
fi

printf '%s' "${PAYLOAD}" | gl_api -o /dev/null -X "${METHOD}" \
  -H "Content-Type: application/json" --data-binary @- "${TARGET_URL}"
