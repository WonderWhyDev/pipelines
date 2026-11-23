#!/usr/bin/env bash
# Has a newer Deploy run replaced this one?
#
#   bash replaced.sh <run_id> "<apps>"     apps: "backend web", "backend" or "web"
#
# The newest Deploy run of the same apps wins. A run replaces this one when it
# was dispatched later (higher run id), deploys at least this run's apps, was
# not cancelled, and its resolve job found the commit (a run started with a
# mistyped branch fails there, and must not stop a good deploy). A later
# failure (tests, QA, a rejected approval) does not matter: an older commit
# must never go to prod after a newer one was sent. Its E2E is the one that
# counts, so this run stops its own:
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
# a file with the runs API's answer, and E2E_JOBS_DIR to a dir with one
# <run id>.json per run (the jobs API's answer), instead.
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

# Did run <id> get past its resolve job? (0_deploy.yml's first job.)
resolved() {
  local c
  if [ -n "${E2E_JOBS_DIR:-}" ]; then
    c=$(jq -r '.jobs[]? | select(.name == "resolve") | .conclusion // ""' "$E2E_JOBS_DIR/$1.json" 2>/dev/null)
  else
    c=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$1/jobs?per_page=100" \
      --jq '.jobs[] | select(.name == "resolve") | .conclusion // ""' 2>/dev/null)
  fi
  [ "$c" = success ]
}

# Newer runs of at least this run's apps, newest first: "<id> <run name> <url>".
if ! candidates=$(printf '%s' "$runs" | jq -er --argjson me "$me" --arg apps "$apps" '
  ($apps | split(" ") | map(select(. != ""))) as $mine
  | [.workflow_runs[]?
     | select(.id > $me)
     | select((.conclusion // "") != "cancelled")
     | select(((.display_title // "") | split("_-_") | last | split("+")) as $theirs
              | ($mine - $theirs) == [])]
  | sort_by(-.id)
  | map("\(.id) \(.display_title) \(.html_url)")
  | join("\n")
' 2>/dev/null); then
  echo "::warning::could not read the Deploy runs from the API answer" >&2
  exit 0
fi

while IFS= read -r line; do
  [ -n "$line" ] || continue
  if resolved "${line%% *}"; then
    printf '%s\n' "$line"
    exit 0
  fi
done <<<"$candidates"
