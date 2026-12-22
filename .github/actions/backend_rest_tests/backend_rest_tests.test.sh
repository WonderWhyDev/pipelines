#!/usr/bin/env bash
# Tests for backend_rest_tests.sh, with a fake workflow file, backend folder, bun
# (which stands for vitest) and node.
#
#   bash .github/actions/backend_rest_tests/backend_rest_tests.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/backend_rest_tests.sh"
REAL_WORKFLOW="$HERE/../../workflows/x_backend_pipeline.yml"
PASS=0
FAIL=0
TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

# The fake bun: "run vitest list" writes $FAKE_LIST, every other "run" is logged
# and exits with $FAKE_EXIT, or with 1 when it is given the file $FAKE_FAIL_ON.
mkdir "$TMP/bin"
cat >"$TMP/bin/bun" <<'EOF'
#!/usr/bin/env bash
if [ "$2 $3" = "vitest list" ]; then
  for arg in "$@"; do
    case "$arg" in --json=*) cp "$FAKE_LIST" "${arg#--json=}" ;; esac
  done
  exit 0
fi
shift
printf '%s\n' "$@" >>"$FAKE_RAN"
for arg in "$@"; do
  [ "$arg" != "${FAKE_FAIL_ON:-}" ] || exit 1
done
exit "${FAKE_EXIT:-0}"
EOF
# The fake node logs its arguments on one line and exits with $FAKE_NODE_EXIT.
cat >"$TMP/bin/node" <<'EOF'
#!/usr/bin/env bash
echo "node $*" >>"$FAKE_RAN"
exit "${FAKE_NODE_EXIT:-0}"
EOF
chmod +x "$TMP/bin/bun" "$TMP/bin/node"
export PATH="$TMP/bin:$PATH" FAKE_LIST="$TMP/list.json" FAKE_RAN="$TMP/ran"

# workflow <cmd>...: a workflow file whose unit_test job has these legs
workflow() {
  {
    printf 'jobs:\n  lint:\n    cmd: %s\n  unit_test:\n    strategy:\n      matrix:\n        include:\n' "'bun run test src/ledger'"
    local cmd
    for cmd in "$@"; do
      printf "          - name: leg\n            cmd: '%s'\n" "$cmd"
    done
    printf '    name: Unit Tests\n  # a comment\n  integration_test:\n    cmd: %s\n' "'bun run test src/geo'"
  } >"$TMP/workflow.yml"
}

# backend <file:project>...: a backend folder holding these files, all listed by
# the fake vitest
backend() {
  rm -rf "$TMP/backend"
  mkdir -p "$TMP/backend/node_modules/dep"
  mkdir -p "$TMP/backend/.git-ignore"
  touch "$TMP/backend/node_modules/dep/dep.test.js" "$TMP/backend/.git-ignore/scratch.test.ts"
  local entry file
  for entry in "$@"; do
    file=${entry%:*}
    mkdir -p "$TMP/backend/$(dirname "$file")"
    touch "$TMP/backend/$file"
    jq -nc --arg file "$TMP/backend/$file" --arg project "${entry##*:}" '{file: $file, projectName: $project}'
  done | jq -sc . >"$FAKE_LIST"
}

# run <shard> <shards> [list]: sets OUT and STATUS, empties the log of runs
run() {
  : >"$FAKE_RAN"
  OUT=$(bash "$SCRIPT" "$TMP/workflow.yml" "$TMP/backend" "$@" 2>&1)
  STATUS=$?
}
# picked <shard> <shards>: the files of that shard, space separated
picked() {
  run "$1" "$2" list
  printf '%s\n' "$OUT" | sed 1d | paste -sd ' ' -
}
expect() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$3] got [$2]"; fi
}
# xargs reports a failed run as 123 (GNU) or 1 (macOS)
expect_fail() {
  if [ "$STATUS" -ne 0 ]; then ok "$1"; else bad "$1: exit 0"; fi
}
expect_out() {
  case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1: no [$2] in [$OUT]" ;; esac
}

FILES=(
  src/accounts/models/a.test.ts:model
  src/accounts/controller/b.test.ts:nonModelTest
  src/accounts/axiosServices/c.test.ts:nonModelTest
  src/geo/d.test.ts:nonModelTest
  "src/geo/Toll Invoices/e.test.ts:model"
  src/ledger/f.test.ts:model
  src/root.test.ts:root
  src/utilitys/g.test.ts:root
  scripts/eslint-rules/h.test.js:nonModelTest
)
# shellcheck disable=SC2016 # the quotes are part of the cmd line
workflow 'bun run test --coverage.include="src/accounts/**" src/accounts/Models src/accounts/axiosService' \
  'bun run test --coverage.include="src/*.ts" --project=root'
backend "${FILES[@]}"
REST="scripts/eslint-rules/h.test.js src/accounts/controller/b.test.ts src/geo/Toll Invoices/e.test.ts src/geo/d.test.ts src/ledger/f.test.ts"

echo "the rest"
expect "files no unit_test leg runs; other jobs and coverage.include do not count" "$(picked 1 1)" "$REST"
run 1 1 list
expect_out "counts" "total 9, named by unit_test 4, rest 5, shard 1/1 5"
expect "shard 1 of 2" "$(picked 1 2)" "scripts/eslint-rules/h.test.js src/geo/Toll Invoices/e.test.ts src/ledger/f.test.ts"
expect "shard 2 of 2: the others, no overlap" "$(picked 2 2)" "src/accounts/controller/b.test.ts src/geo/d.test.ts"

echo "running"
run 2 2
expect "runs the shard" "$STATUS $(paste -sd ' ' "$FAKE_RAN")" "0 trun src/accounts/controller/b.test.ts src/geo/d.test.ts"
run 1 2
expect "a path with a space stays one word" "$(sed -n 3p "$FAKE_RAN")" "src/geo/Toll Invoices/e.test.ts"
FAKE_EXIT=1 run 2 2
expect_fail "a failing test run fails"
FAKE_EXIT=1 run 2 2 list
expect "list mode runs nothing" "$STATUS $(cat "$FAKE_RAN")" "0 "

echo "more files than one chunk"
backend
mkdir -p "$TMP/backend/src/big"
(cd "$TMP/backend" && seq -f 'src/big/%04g.test.ts' 1601 | tee "$TMP/big" | xargs touch)
jq -Rnc --arg root "$TMP/backend/" '[inputs | {file: ($root + .), projectName: "model"}]' \
  "$TMP/big" >"$FAKE_LIST"
run 1 1
expect "two runs" "$STATUS $(grep -c '^trun$' "$FAKE_RAN")" "0 2"
expect "every file passed exactly once" "$(grep -v '^trun$' "$FAKE_RAN" | LC_ALL=C sort)" "$(cat "$TMP/big")"
FAKE_FAIL_ON=src/big/0001.test.ts run 1 1
expect_fail "a failing first chunk fails"
expect "and the other chunk still runs" "$(grep -c '^trun$' "$FAKE_RAN")" "2"
backend "${FILES[@]}"

echo "node:test files"
mkdir -p "$TMP/backend/scripts/ask"
echo "import { after, test } from 'node:test'" >"$TMP/backend/scripts/ask/a.test.mjs"
echo 'const test = require("node:test")' >"$TMP/backend/scripts/ask/b.test.cjs"
run 1 2
expect "shard 1 runs them all, though vitest does not list them" \
  "$STATUS $(sed -n 1p "$FAKE_RAN")" "0 node --test scripts/ask/a.test.mjs scripts/ask/b.test.cjs"
expect_out "and counts them" "for node's runner 2"
run 2 2
expect "shard 2 does not" "$STATUS $(grep -c '^node' "$FAKE_RAN")" "0 0"
FAKE_NODE_EXIT=1 run 1 2
expect "their failure fails, after the shard's own files ran" "$STATUS $(grep -c '^trun$' "$FAKE_RAN")" "1 1"
backend src/accounts/models/a.test.ts:model src/root.test.ts:root
mkdir -p "$TMP/backend/scripts/ask"
echo "import { test } from 'node:test'" >"$TMP/backend/scripts/ask/a.test.mjs"
run 1 1
expect "they run when no vitest file is left" "$STATUS $(cat "$FAKE_RAN")" "0 node --test scripts/ask/a.test.mjs"
FAKE_NODE_EXIT=1 run 1 1
expect "and their failure fails there too" "$STATUS" "1"

echo "count check"
backend "${FILES[@]}"
touch "$TMP/backend/src/geo/x.integration.test.ts"
run 1 2
expect "an integration test may be missing from the list" "$STATUS" "0"
touch "$TMP/backend/src/geo/new.test.tsx"
run 1 2
expect "a file no runner knows fails, and nothing runs" "$STATUS $(cat "$FAKE_RAN")" "1 "
expect_out "and is named" "src/geo/new.test.tsx"
expect_out "with what to do" "testProjects.ts"
backend "${FILES[@]}"
echo "// like node:test, but for vitest" >"$TMP/backend/scripts/eslint-rules/new.test.mjs"
run 1 2
expect "a file that only names node:test is not one for node" "$STATUS" "1"
backend
run 1 2
expect "no test file at all fails" "$STATUS" "1"

echo "empty rest"
backend src/accounts/models/a.test.ts:model src/root.test.ts:root
run 1 2
expect "exit 0, nothing run" "$STATUS $(cat "$FAKE_RAN")" "0 "
expect_out "with a line" "No vitest file left"

echo "workflow shape"
backend "${FILES[@]}"
workflow
run 1 1
expect "no leg found fails" "$STATUS" "1"
expect_out "and says why" "no unit_test leg found"
workflow 'bun run test --exclude=src/geo src/accounts'
run 1 1
expect "an unknown option in a leg fails" "$STATUS" "1"
workflow 'yarn test src/accounts'
run 1 1
expect "another command form fails" "$STATUS" "1"
run 3 2
expect "bad shard fails" "$STATUS" "1"

echo "the real workflow file"
# No real leg names this file, so it is the rest only if every leg was readable.
backend src/noSuchModule/a.test.ts:nonModelTest src/accounts/models/a.test.ts:model
: >"$FAKE_RAN"
OUT=$(bash "$SCRIPT" "$REAL_WORKFLOW" "$TMP/backend" 1 1 list 2>&1)
expect_out "its legs read" "total 2, named by unit_test 1, rest 1"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
