#!/usr/bin/env bash
set -euo pipefail

# Prepare a GitLab validation job: install the job's own tools, make the merge
# request's base commit available to git diff, and install R packages along
# with the system libraries they need into $R_LIBS.
#
# Usage: gitlab/setup.sh <pak-spec>...
# EXTRA_PACKAGES_JSON, EXTRA_REPOSITORIES_JSON: the templates' array inputs, as
# JSON arrays. Either may be unset.

# jq and curl are used by mr-comment.sh.
#
# tzdata-legacy: the submission window check uses the timezone in the hub's
# admin.json. Hubs often set a legacy name such as US/Eastern or
# Australia/Victoria, which Ubuntu 24.04 and later recognise only with this
# package. Without it R silently treats the zone as UTC, so the window is
# checked on the wrong clock with no error. Older images ship the legacy names
# in tzdata and have no such package.
if command -v apt-get >/dev/null; then
  apt-get update -qq
  pkgs=(jq curl)
  if apt-cache show tzdata-legacy >/dev/null 2>&1; then
    pkgs+=(tzdata-legacy)
  fi
  apt-get install -y -qq --no-install-recommends "${pkgs[@]}"
fi

if [ -n "${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}" ] &&
  ! git cat-file -e "${CI_MERGE_REQUEST_DIFF_BASE_SHA}^{commit}" 2>/dev/null; then
  git fetch --no-tags origin "${CI_MERGE_REQUEST_DIFF_BASE_SHA}"
fi

# R drops a library path that does not exist, so without the directory pak would
# install into the image's site library and nothing would reach the cache.
mkdir -p "${R_LIBS}"

# install-deps.R takes the extras one per line.
EXTRA_PACKAGES="$(jq -r '.[]' <<<"${EXTRA_PACKAGES_JSON:-[]}")"
EXTRA_REPOSITORIES="$(jq -r '.[]' <<<"${EXTRA_REPOSITORIES_JSON:-[]}")"
export EXTRA_PACKAGES EXTRA_REPOSITORIES

Rscript "$(dirname "$0")/install-deps.R" "$@"
