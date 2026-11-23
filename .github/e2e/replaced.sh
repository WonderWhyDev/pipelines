#!/usr/bin/env bash
# Has a newer Deploy run replaced this one?
#
#   bash replaced.sh <run_id> "<apps>"     apps: "backend web", "backend" or "web"
#
# The newest Deploy run of the same apps wins. A run replaces this one when it
# was dispatched later (higher run id), deploys at least this run's apps, and
# was not cancelled. Its E2E is the one that counts, so this run stops its own:
# its commit will not go to prod. To ship this commit anyway, dispatch Deploy
# again with its SHA; its passed legs are not run again.
#
# The apps of a Deploy run come from its run name, set by 0_deploy.yml:
#   Deploy_-_<branch>_-_backend+web | Deploy_-_<branch>_-_backend | ..._-_web
#
# Prints "<run id> <run name> <url>" of the newest such run, or nothing. When
# the runs cannot be read it prints nothing and warns: an API error never stops
# a deploy.
#
# Needs gh with GH_TOKEN and GITHUB_REPOSITORY. The tests set E2E_RUNS_JSON to
# a file with the API's answer instead.
set -euo pipefail

me=${1:?usage: replaced.sh <run_id> \"<apps>\"}
apps=${2:-}
case "$me" in
  "" | *[!0-9]*)
    echo "replaced: run_id must be a number, got '$me'" >&2
    exit 2
    ;;
esac
[ -n "${apps// /}" ] || exit 0

if [ -n "${E2E_RUNS_JSON:-}" ]; then
  runs=$(cat "$E2E_RUNS_JSON")
elif ! runs=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/0_deploy.yml/runs?per_page=30" 2>&1); then
  echo "::warning::could not read the Deploy runs: $runs" >&2
  exit 0
fi

if ! printf '%s' "$runs" | jq -er --argjson me "$me" --arg apps "$apps" '
  ($apps | split(" ") | map(select(. != ""))) as $mine
  | [.workflow_runs[]?
     | select(.id > $me)
     | select((.conclusion // "") != "cancelled")
     | select(((.display_title // "") | split("_-_") | last | split("+")) as $theirs
              | ($mine - $theirs) == [])]
  | if length == 0 then "" else (max_by(.id) | "\(.id) \(.display_title) \(.html_url)") end
' 2>/dev/null; then
  echo "::warning::could not read the Deploy runs from the API answer" >&2
fi
