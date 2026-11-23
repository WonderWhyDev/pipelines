#!/usr/bin/env bash
# Which web E2E units (legs) already passed on a commit, from the pass records
# in this repo's Actions cache.
#
#   bash passed_units.sh <sha> <cfg>
#
# When a runner of web_e2e_journey.yml ends, it saves one cache entry whose key
# names the units that passed in it:
#   e2e-ok-<sha>-<cfg>-<run id>-<run attempt>-<bin>-<unit>+<unit>...
# <sha> is the wonderWhy commit. <cfg> is a hash of the E2E workflow, the
# journey legs file, the scripts in .github/e2e and the Patrol build mode, so a
# change to how the legs run starts from zero again. A unit is journey.<name>
# or suite.<leg>.
#
# Prints the ids, space separated and sorted. When the cache cannot be read it
# prints nothing and warns: the run then simply runs every unit.
#
# Needs gh with GH_TOKEN and GITHUB_REPOSITORY. The tests set E2E_CACHES_JSON
# to a file with the API's answer instead.
set -euo pipefail

sha=${1:?usage: passed_units.sh <sha> <cfg>}
cfg=${2:?usage: passed_units.sh <sha> <cfg>}
case "$sha$cfg" in
  *[!0-9a-f]*)
    echo "passed_units: sha and cfg must be lowercase hex, got '$sha' '$cfg'" >&2
    exit 2
    ;;
esac
prefix="e2e-ok-$sha-$cfg-"

if [ -n "${E2E_CACHES_JSON:-}" ]; then
  keys=$(jq -r '.actions_caches[]?.key' "$E2E_CACHES_JSON")
elif ! keys=$(gh api -X GET "repos/$GITHUB_REPOSITORY/actions/caches" \
  -f key="$prefix" -f per_page=100 --paginate --jq '.actions_caches[].key' 2>&1); then
  echo "::warning::could not read the E2E pass records, so every leg runs: $keys" >&2
  exit 0
fi

printf '%s\n' "$keys" |
  sed -n "s/^${prefix}[0-9]*-[0-9]*-[0-9]*-//p" |
  tr '+' '\n' |
  { grep -E '^(journey|suite)\.[a-z0-9_]+$' || true; } |
  LC_ALL=C sort -u |
  paste -sd' ' -
