#!/usr/bin/env bash
# Run one shard of the backend test files that no unit_test leg names, so a new
# folder is tested without anyone editing a list.
#
#   bash backend_rest_tests.sh <workflow_file> <backend_dir> <shard> <shards> [list]
#
# workflow_file  x_backend_pipeline.yml: the cmd lines of its unit_test job say
#                which files have a job already.
# backend_dir    wonderWhy's backend folder, dependencies installed.
# shard, shards  which part of the remaining files to run, e.g. 1 2.
# list           print this shard's files and run nothing.
#
# Shard 1 also runs the files written for node's own test runner (node:test).
#
# Fails when the workflow no longer reads as expected, when no runner knows a
# test file on disk (no job could run it), or when a test fails.
set -euo pipefail

usage="usage: backend_rest_tests.sh <workflow_file> <backend_dir> <shard> <shards> [list]"
workflow=${1:?$usage}
backend=${2:?$usage}
shard=${3:?$usage}
shards=${4:?$usage}
mode=${5:-run}

die() {
  echo "::error::$*" >&2
  exit 1
}

[[ $shard =~ ^[1-9][0-9]*$ && $shards =~ ^[1-9][0-9]*$ && $shard -le $shards ]] ||
  die "bad shard $shard of $shards"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# 1. The legs of unit_test: the path filters and projects each one runs. A word
# this script does not know could narrow a leg without it knowing, so it fails.
awk '/^  unit_test:/ { job = 1; next }
     /^  [A-Za-z0-9_-]+:/ { job = 0 }
     job && /^[ \t]*(- )?cmd:/' "$workflow" >"$TMP/cmds"
[ -s "$TMP/cmds" ] || die "no unit_test leg found in $workflow: its shape changed"

legs=$(jq -Rnc '
  [inputs
   | . as $line
   | (capture("^ *(- )?cmd: *\u0027bun run test (?<args>[^\u0027]*)\u0027 *$").args
      // error("unreadable unit_test leg: \($line)"))
   | [splits(" +") | select(. != "")]
   | {paths: map(select(startswith("src/"))),
      projects: map(select(startswith("--project=")) | ltrimstr("--project=")),
      unknown: map(select(test("^(src/|--project=|--coverage\\.[a-z]+=)") | not))}
   | if .unknown == [] then . else error("unknown word in a unit_test leg: \(.unknown | join(" "))") end]
' "$TMP/cmds") || die "cannot read the unit_test legs of $workflow"

cd "$backend"
root=$(pwd -P)

# 2. Every test file vitest knows, with its project.
bun run vitest list --filesOnly --json="$TMP/list.json" >/dev/null

jq -r --arg root "$root/" '
  .[].file
  | if startswith($root) then ltrimstr($root) else error("test file outside the backend: \(.)") end
' "$TMP/list.json" | LC_ALL=C sort -u >"$TMP/listed"

# 3. Count check: a test file on disk that vitest does not list must be one for
# node's own runner, or it runs in no job.
# Left out: .git-ignore (local scratch) and the integration tests (their own job).
find . \( -name node_modules -o -name .git-ignore \) -prune -o -type f \( -name '*.test.ts' -o -name '*.test.tsx' \
  -o -name '*.test.js' -o -name '*.test.mjs' -o -name '*.test.cjs' \) -print |
  sed 's|^\./||' |
  awk '!/\.integration\.test\.ts$/' |
  LC_ALL=C sort >"$TMP/disk"

LC_ALL=C comm -23 "$TMP/disk" "$TMP/listed" >"$TMP/unlisted"
: >"$TMP/node"
: >"$TMP/unknown"
while IFS= read -r file; do
  if grep -qE "(from|require\()[[:space:]]*['\"]node:test['\"]" "$file"; then
    printf '%s\n' "$file" >>"$TMP/node"
  else
    printf '%s\n' "$file" >>"$TMP/unknown"
  fi
done <"$TMP/unlisted"
if [ -s "$TMP/unknown" ]; then
  cat "$TMP/unknown" >&2
  die "no job runs the test files above: add them to vitest's list (backend/src/testSetup/testProjects.ts), or write them with node:test"
fi

# 4. The rest: files no leg runs. A vitest path filter is a case-blind substring
# of the file's path; a --project leg runs only that project's files.
jq -r --arg root "$root/" --argjson legs "$legs" '
  def named($t):
    any($legs[]; . as $leg
      | ($leg.paths == [] or any($leg.paths[]; ascii_downcase as $p | $t.file | ascii_downcase | contains($p)))
        and ($leg.projects == [] or any($leg.projects[]; . == $t.project)));
  map({file: (.file | ltrimstr($root)), project: .projectName})
  | group_by(.file)[]
  | select(any(.[]; named(.)) | not)
  | .[0].file
' "$TMP/list.json" | LC_ALL=C sort >"$TMP/rest"

awk -v n="$shards" -v i="$shard" '(NR - 1) % n == i - 1' "$TMP/rest" >"$TMP/shard"

total=$(($(wc -l <"$TMP/listed")))
rest=$(($(wc -l <"$TMP/rest")))
mine=$(($(wc -l <"$TMP/shard")))
node_tests=$(($(wc -l <"$TMP/node")))
[ "$total" -gt 0 ] || die "vitest listed no test file"
echo "Backend test files: total $total, named by unit_test $((total - rest)), rest $rest, shard $shard/$shards $mine, for node's runner $node_tests"

if [ "$mode" = list ]; then
  cat "$TMP/shard"
  exit 0
fi

# 5. Run it all, then fail if anything failed. The shard goes a chunk at a time:
# bun hands the whole command to bash as one string, which may not pass 128 KB.
failed=0
if [ "$shard" -eq 1 ] && [ "$node_tests" -gt 0 ]; then
  tr '\n' '\0' <"$TMP/node" | xargs -0 node --test || failed=1
fi
if [ "$mine" -gt 0 ]; then
  tr '\n' '\0' <"$TMP/shard" | xargs -0 -n 1500 bun run trun || failed=1
else
  echo "No vitest file left for this shard to run"
fi
exit "$failed"
