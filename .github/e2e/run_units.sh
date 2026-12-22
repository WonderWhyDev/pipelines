#!/usr/bin/env bash
# Run one web E2E runner's units (legs) one after another on its docker stack.
#
#   bash run_units.sh          (from the wonderWhy checkout root)
#
# A unit is one journey leg or one suite leg; .github/actions/e2e_pack packs
# them into runners. For each unit, in order:
#   1. Skip it if it already passed on this commit, so a re-run of a red runner
#      runs only what is still red.
#   2. On a stack with the OCR/HDFC mock, restart backend and mock-server before
#      every unit but the first. The backend keeps some OCR data in memory for
#      up to an hour (known receivers), so each unit gets a fresh process, as
#      when every leg had its own stack.
#   3. Empty the backend's margin queue (SQS in MiniStack) before every unit
#      but the first. The backend takes about one message per 10 s from it,
#      and some seeds wait for theirs: the trip_reports seed waits for a
#      mileage recalc, and behind what the operations leg left that took 3
#      minutes, near its limit. The unit before is done with its messages.
#      A failure here only warns.
#   4. Fix its run ids (ND_RUN ... E2E_RUN) to the time it starts, as when
#      every leg had its own runner: some seeds date their rows from them.
#   5. Run its seeds, each until it prints its marker. Each seed first deletes
#      what its own leg made before, so the legs share the database without a
#      wipe and without test changes.
#   6. Run its gate (a functional-test folder of Dart tests), if it has one.
#   7. Run its Patrol tests within a time limit of twice its usual minutes
#      plus 10 (at least 20), so a hung leg does not take the rest of the
#      runner with it. See "One compile per app" below.
#   8. Run its after_cmd, pass or fail; with an after_marker, until it prints
#      it, like a seed. driver_onboarding switches its tenant setting off
#      there; while it is on, the next legs' seeds cannot add drivers.
# A red unit does not stop the next one.
#
# One compile per app: Patrol compiles an app once, with the tests of all its
# legs in this runner, and serves it while the legs run. hold/npx keeps
# Patrol's own Playwright run waiting, and each leg runs that Playwright spec
# itself, filtered to its own test files: about 2 minutes of compile less per
# leg after the first. The run ids compiled in are the first leg's, so each
# leg hands its own to its pages through localStorage (e2e_run.<NAME>), which
# the tests read (patrol_test/helpers/run_ids.dart in wonderWhy). A leg gets a
# Patrol run and a compile of its own, as before, when E2E_COMPILE_ONCE is
# false, when it sets extra_args (Patrol flags), or when its app's tests do
# not read those ids yet.
#
# Recording (E2E_RECORD=true, web_e2e_journey.yml input record): which backend
# and app source each leg uses. Legs that passed before run too, and Patrol's
# time limit is doubled. usage/backend.cjs in the backend (compose.usage.yml) is
# asked for a snapshot before the leg's seeds (<leg>.boot: what ran since the
# backend started) and after its tests (<leg>.leg); Patrol writes each test's
# raw web coverage (usage/patrol.cjs in its Playwright run keeps it whole), which
# usage/app.mjs reads while the tests run. Results:
#   $OUT/<leg>/used-backend.json  {sha, leg, passed, boot, used}
#   $OUT/<leg>/used-app.json      {sha, leg, passed, tests}
# Both say complete: true or false; used-app.json lists in missing why not.
# This repo is public: a warning holds counts and test names, never a file or
# library name, and the workflow uploads the two files only encrypted
# (usage/seal.sh).
# A recording fault never changes a leg's result: it is a warning, and the file
# it spoils is left out (a test without coverage is null in used-app.json).
# Recording builds in debug: in profile, inlining and missing maps hide files.
#
# In a Deploy run (DEPLOY_APPS set), a newer Deploy run of the same apps
# replaces this one (replaced.sh). It is asked before the first unit and then
# every minute; when it answers, the running Patrol run or gate is killed and
# the rest of the units do not run.
#
# Env (web_e2e_journey.yml sets it):
#   UNITS                        JSON list of the runner's units (e2e_pack)
#   OUT                          absolute dir for reports, passed.txt, summary.md
#   E2E_DIR                      the dir of this script
#   SHA CFG                      commit and config hash of the pass records
#   RUN_ID DEPLOY_APPS           for the newest-Deploy check; empty = no check
#   PATROL_MODE                  debug or profile
#   COMPOSE_FILES PROJECT WEB_PORT   the docker stack
#   TZ                           the browser's timezone unless a unit sets one
#   E2E_COMPILE_ONCE             false: a Patrol run and a compile per leg
#   E2E_RECORD                   true: record the code each leg uses
#   E2E_USAGE_DIR                the backend recorder's folder, mounted at /usage
#
# Writes $OUT/passed.txt (the units that passed now, one per line) and
# $OUT/summary.md. Exits 1 when a unit failed or the run was replaced.
set -uo pipefail

: "${UNITS:?}" "${OUT:?}" "${E2E_DIR:?}" "${SHA:?}" "${CFG:?}" "${PATROL_MODE:?}"
: "${COMPOSE_FILES:?}" "${PROJECT:?}" "${WEB_PORT:?}"
RUN_ID=${RUN_ID:-0}
DEPLOY_APPS=${DEPLOY_APPS:-}
WATCH_SECONDS=${E2E_WATCH_SECONDS:-60}
SEED_WAIT_TRIES=${E2E_SEED_WAIT_TRIES:-120} # 2 s each, as before
BROWSER_TZ=${TZ:-Asia/Kolkata}
COMPILE_ONCE=${E2E_COMPILE_ONCE:-true}
SERVE_WAIT=${E2E_SERVE_WAIT_SECONDS:-1200} # compile and serve one app
# --lang=en-US: headless chromium otherwise gives Flutter a malformed
# navigator.languages and the engine throws before any test runs.
BROWSER_ARGS='["--no-sandbox","--enable-unsafe-swiftshader","--lang=en-US","--accept-lang=en-US"]'
RECORD=${E2E_RECORD:-false}
if [ "$RECORD" = true ] && [ "$PATROL_MODE" != debug ]; then
  echo "Recording builds the app in debug, not $PATROL_MODE."
  PATROL_MODE=debug
fi
USAGE_DIR=${E2E_USAGE_DIR:-$OUT/.usage}
USAGE_WAIT=${E2E_USAGE_WAIT_SECONDS:-30}        # for a backend snapshot
USAGE_READ_SECONDS=${E2E_USAGE_READ_SECONDS:-30} # between reads of raw coverage
RAW=""        # this leg's raw app coverage; empty = not recording
RAW_APP=""    # the app folder that leg tests
BOOT_ID=""    # the recorder that gave this leg's boot snapshot
READER_PID="" # reads $RAW while the tests run
# For a recorded Playwright run: preloads the hook that keeps its coverage whole.
USAGE_NODE_OPTIONS="${NODE_OPTIONS:-} --require \"$E2E_DIR/usage/patrol.cjs\""
RUN_VARS="ND_RUN MK_RUN TR_RUN TB_RUN TP_RUN LV_RUN DO_RUN CT_RUN MH_RUN RS_RUN E2E_RUN"
REAL_NPX=$(command -v npx || true)

ROOT=$PWD
mkdir -p "$OUT"
: >"$OUT/passed.txt"
STOP=$OUT/.replaced
PGID_FILE=$OUT/.pgid
ROWS=$OUT/.rows
SERVE_DIR=$OUT/.serve
rm -f "$STOP"
: >"$PGID_FILE"
: >"$ROWS"

export BACKEND_URL="http://localhost:$WEB_PORT/api"
export KRATOS_ADMIN_URL="http://localhost:$WEB_PORT/auth/api/admin"
export KRATOS_PUBLIC_URL="http://localhost:$WEB_PORT/auth/api/public"
export DB_HOST=localhost
export PATROL_ANALYTICS_ENABLED=false

# One value for every run id of a unit, taken when it starts. Its seeds read it
# from the environment and its Patrol test from the dart-defines, or from
# localStorage on an app served once; each leg reads only its own: ND_RUN No
# Driver, MK_RUN WonderMake, TR_RUN trading, TB_RUN transporter and fuel bills,
# TP_RUN transporter portal, LV_RUN lease, DO_RUN driver onboarding, CT_RUN,
# MH_RUN and RS_RUN container trips, monthly hire and its Reach Stacker journey,
# E2E_RUN the suites.
DEFINES=()
fix_run_ids() {
  local now v
  now=$(date +%s)
  DEFINES=()
  for v in $RUN_VARS; do
    export "$v=$now"
    DEFINES+=("--dart-define=$v=$now")
  done
}

# A unit's Patrol time limit in minutes: twice its usual minutes plus 10, at
# least 20. Patrol's own limits are per test (--web-timeout) and for the web
# server start; this one bounds the whole run.
patrol_limit() { # minutes
  if [ -n "${E2E_PATROL_LIMIT_MINUTES:-}" ]; then
    echo "$E2E_PATROL_LIMIT_MINUTES"
    return
  fi
  # Recording: each test also writes its coverage, within the run's limit.
  local factor=1
  [ "$RECORD" != true ] || factor=2
  awk -v m="$1" -v f="$factor" 'BEGIN { l = 2 * m + 10; if (l < 20) l = 20; printf "%d", f * l + 0.999 }'
}

replaced() { [ -s "$STOP" ]; }

check_replaced() {
  [ -n "$DEPLOY_APPS" ] || return 1
  local r
  r=$(bash "$E2E_DIR/replaced.sh" "$RUN_ID" "$DEPLOY_APPS") || return 1
  [ -n "$r" ] || return 1
  printf '%s\n' "$r" >"$STOP"
}

# Run "$@" in its own process group, so the newest-Deploy watcher can stop all
# of it: Patrol, flutter run and the browser.
in_group() {
  if command -v setsid >/dev/null 2>&1; then setsid "$@" & else "$@" & fi
  local pid=$!
  echo "$pid" >"$PGID_FILE"
  wait "$pid"
  local rc=$?
  : >"$PGID_FILE"
  return "$rc"
}

# Stop a process and all it started, children first.
kill_tree() { # pid
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
  kill "$1" 2>/dev/null
}

# A seed commits its work, prints its marker, then hangs (the Dart VM does not
# exit). Wait for the marker, then stop it. The marker is the seed's verdict.
seed() { # cmd marker log
  local cmd=$1 marker=$2 log=$3 pid
  (cd "$ROOT/functional-test" && exec bash -c "$cmd") >"$log" 2>&1 &
  pid=$!
  local try
  for ((try = 1; try <= SEED_WAIT_TRIES; try++)); do
    grep -qF -- "$marker" "$log" && break
    kill -0 "$pid" 2>/dev/null || break
    replaced && break
    sleep 2
  done
  cat "$log"
  # Only this seed: other E2E runs on the same machine have seeds of their own.
  kill_tree "$pid"
  grep -qF -- "$marker" "$log"
}

restart_backend() {
  # shellcheck disable=SC2086 # COMPOSE_FILES is a list of -f flags
  timeout 300 docker compose $COMPOSE_FILES -p "$PROJECT" restart backend mock-server &&
    (cd "$ROOT/functional-test" && ./bin/wait-for-backend.sh)
}

# MiniStack has python and boto3 inside; it takes any keys. A purge also drops
# the messages the backend holds (in flight), and keeps what is sent after it.
purge_margin_queue() {
  # shellcheck disable=SC2086 # COMPOSE_FILES is a list of -f flags
  timeout 60 docker compose $COMPOSE_FILES -p "$PROJECT" exec -T ministack python -c '
import boto3
q = boto3.client("sqs", endpoint_url="http://localhost:4566", region_name="us-east-1",
                 aws_access_key_id="test", aws_secret_access_key="test")
q.purge_queue(QueueUrl=q.get_queue_url(QueueName="margin")["QueueUrl"])
'
}

gate_run() { # id gate
  local id=$1 gate=$2 rc
  # shellcheck disable=SC2086 # gate may name more than one test path
  (cd "$ROOT/functional-test" &&
    in_group timeout --kill-after=60 15m dart test --file-reporter=json:testReports/results.json $gate)
  rc=$?
  # The HTML report is a small extra; it must never decide the gate.
  (cd "$ROOT/functional-test" && python3 scripts/gen_test_report.py) || true
  if [ -f "$ROOT/functional-test/testReports/report.html" ]; then
    cp "$ROOT/functional-test/testReports/report.html" "$OUT/$id/hdfc-mock-gate-report.html"
  fi
  return "$rc"
}

# Once per app in this runner: serve it at / (prod serves it under its base
# href) and get its packages.
READY=" "
prepare_app() { # app_dir base_href
  local dir=$1 href=$2 tmp
  case "$READY" in *" $dir "*) return 0 ;; esac
  tmp=$(mktemp)
  if ! (cd "$ROOT/$dir" &&
    sed "s#<base href=\"$href\">#<base href=\"/\">#" web/index.html >"$tmp" &&
    cat "$tmp" >web/index.html &&
    flutter pub get); then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  READY="$READY$dir "
}

# Best effort: a killed run must not leave its web server on the port.
free_port() {
  if command -v fuser >/dev/null 2>&1; then fuser -k -n tcp 3005 >/dev/null 2>&1 || true; fi
}

# A leg's own Patrol run: one compile, then its tests.
# --web-results-dir and --web-report-dir must be absolute: Patrol hands them to
# Playwright, which resolves a relative path against its own config dir.
patrol_run() { # id app_dir targets video web_timeout timezone extra_args limit_minutes
  local id=$1 dir=$2 targets=$3 video=$4 timeout_ms=$5 tz=$6 extra=$7 limit=$8
  local -a extra_args=()
  # shellcheck disable=SC2206 # extra_args is a flat list of flags from the legs file
  [ -z "$extra" ] || extra_args=($extra)
  free_port
  (cd "$ROOT/$dir" &&
    { [ -z "$RAW" ] || export PATROL_WEB_COVERAGE_DIR="$RAW" PATROL_WEB_REPORTER='["html","json"]' \
      NODE_OPTIONS="$USAGE_NODE_OPTIONS"; } &&
    in_group timeout --kill-after=60 "${limit}m" patrol test -d chrome \
    "--$PATROL_MODE" \
    --target "$targets" \
    --web-port 3005 \
    --dart-define=ENV=local --dart-define=E2E=true \
    ${DEFINES[@]+"${DEFINES[@]}"} \
    --web-headless true --web-server-timeout 600 \
    --web-video "$video" \
    --web-results-dir "$OUT/$id/test-results" \
    --web-report-dir "$OUT/$id/playwright-report" \
    --web-timeout "$timeout_ms" \
    --web-timezone "${tz:-$BROWSER_TZ}" \
    ${extra_args[@]+"${extra_args[@]}"} \
    --web-browser-args "$BROWSER_ARGS" \
    --verbose)
}

# --- One compile per app (see the header) ---

SERVE_PID="" # the Patrol run that serves an app
SERVE_APP="" # its app dir
SERVE_URL="" # where it is served
RUNNER_DIR="" # patrol's web_runner folder: Playwright's config and spec
SERVE_FAILED=" " # apps that could not be served; their legs fail at once

# Does unit $1 run on its app served once? Only when its app's tests read the
# run ids each leg hands in (helpers/run_ids.dart in wonderWhy).
served_once() {
  [ "$COMPILE_ONCE" != false ] && [ -n "$REAL_NPX" ] || return 1
  [ -z "$(field "$1" extra_args)" ] || return 1
  grep -rqsF -- "getItem('e2e_run." "$ROOT/$(field "$1" app_dir)/patrol_test"
}

# The targets of every unit here that runs on app $1 once and has not passed
# before, comma-separated, each once.
served_targets() { # app_dir
  jq -r --arg dir "$1" --arg skip "$passed_before" '
    ($skip | split(" ") | map(select(. != ""))) as $skip
    | [.[] | select(.app_dir == $dir and (.extra_args // "") == "" and ((.id | IN($skip[])) | not))
       | .targets | split(",")[] | select(. != "")]
    | unique | join(",")' <<<"$UNITS"
}

serving() { curl -fsS -o /dev/null --max-time 10 "$SERVE_URL/" 2>/dev/null; }

stop_server() {
  [ -n "$SERVE_PID" ] || return 0
  # hold/npx returns, and Patrol stops its web server and exits.
  touch "$SERVE_DIR/stop"
  local i
  for ((i = 0; i < 30; i++)); do
    kill -0 "$SERVE_PID" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$SERVE_PID" 2>/dev/null; then
    kill -TERM -- "-$SERVE_PID" 2>/dev/null || kill -TERM "$SERVE_PID" 2>/dev/null
    sleep 2
    kill -KILL -- "-$SERVE_PID" 2>/dev/null || kill -KILL "$SERVE_PID" 2>/dev/null
  fi
  wait "$SERVE_PID" 2>/dev/null
  SERVE_PID="" SERVE_APP="" SERVE_URL=""
}

# Patrol compiles app $1 with the targets of all its legs here and serves it on
# port 3005, in its own process group; hold/npx tells where once it serves.
start_server() { # app_dir
  local dir=$1 targets log waited=0
  local -a group=()
  stop_server
  targets=$(served_targets "$dir")
  log=$OUT/serve-${dir##*/}.log
  rm -rf "$SERVE_DIR"
  mkdir -p "$SERVE_DIR"
  free_port
  if command -v setsid >/dev/null 2>&1; then group=(setsid); fi
  echo "::group::${dir##*/}: compile once and serve for $targets"
  (cd "$ROOT/$dir" &&
    exec env "PATH=$E2E_DIR/hold:$PATH" "E2E_SERVE_DIR=$SERVE_DIR" "REAL_NPX=$REAL_NPX" \
      ${group[@]+"${group[@]}"} patrol test -d chrome "--$PATROL_MODE" \
      --target "$targets" \
      --web-port 3005 \
      --dart-define=ENV=local --dart-define=E2E=true \
      ${DEFINES[@]+"${DEFINES[@]}"} \
      --web-headless true --web-server-timeout 600 \
      --verbose) >"$log" 2>&1 &
  SERVE_PID=$!
  SERVE_APP=$dir
  while [ ! -e "$SERVE_DIR/ready" ] && kill -0 "$SERVE_PID" 2>/dev/null &&
    [ "$waited" -lt "$SERVE_WAIT" ] && ! replaced; do
    sleep 2
    waited=$((waited + 2))
  done
  if [ ! -e "$SERVE_DIR/ready" ]; then
    echo "::error::${dir##*/}: Patrol did not serve the app within ${waited}s; the end of its log:"
    tail -n 60 "$log"
    echo "::endgroup::"
    stop_server
    return 1
  fi
  SERVE_URL=$(sed -n 's/^BASE_URL=//p' "$SERVE_DIR/ready")
  RUNNER_DIR=$(sed -n 's/^RUNNER_DIR=//p' "$SERVE_DIR/ready")
  echo "served at $SERVE_URL after ${waited}s (log: ${log##*/})"
  echo "::endgroup::"
}

# Serve app $1, unless it is served and answers. An app that cannot be served
# is not tried again in this runner: a compile error stays one.
ensure_server() { # app_dir
  local dir=$1
  case "$SERVE_FAILED" in *" $dir "*) return 1 ;; esac
  if [ "$SERVE_APP" = "$dir" ]; then
    serving && return 0
    echo "::warning::${dir##*/}: the served app stopped answering; serving it again"
  fi
  start_server "$dir" && return 0
  SERVE_FAILED="$SERVE_FAILED$dir "
  return 1
}

# Playwright --grep for a leg's targets. Patrol names each test file's group
# after its path below patrol_test, dots for slashes ("suites.fuel_ocr_test"),
# and the group starts each test's title. A folder target takes every test
# file below it.
leg_grep() { # targets
  local t g out="" sep=""
  local IFS=,
  for t in $1; do
    t=${t#patrol_test}
    t=${t#/}
    t=${t%/}
    case "$t" in
      *.dart) g=$(printf '%s' "${t%.dart}" | tr '/' '.' | sed 's/[^A-Za-z0-9_.]/_/g; s/\./\\./g') ;;
      "") g='[A-Za-z0-9_.]+_test' ;;
      *) g="$(printf '%s' "$t" | tr '/' '.' | sed 's/[^A-Za-z0-9_.]/_/g; s/\./\\./g')\\.[A-Za-z0-9_.]+_test" ;;
    esac
    out="$out$sep$g"
    sep="|"
  done
  printf '(^| )(%s) ' "$out"
}

# The leg's run ids for every page Playwright opens (Playwright storageState).
run_ids_state() { # file
  local v sep="" items=""
  for v in $RUN_VARS; do
    items="$items$sep{\"name\":\"e2e_run.$v\",\"value\":\"${!v}\"}"
    sep=","
  done
  printf '{"cookies":[],"origins":[{"origin":"%s","localStorage":[%s]}]}\n' "$SERVE_URL" "$items" >"$1"
}

# A leg's tests on the served app: Patrol's own Playwright spec, with the
# settings `patrol test` would hand it for this leg.
playwright_run() { # id unit limit_minutes
  local id=$1 u=$2 limit=$3 tz reporter='["list","html"]'
  local -a record_env=()
  if [ -n "$RAW" ]; then
    # results.json names the tests that ran. html empties its folder, so first.
    reporter='["list","html","json"]'
    record_env=("PATROL_WEB_COVERAGE_DIR=$RAW" "NODE_OPTIONS=$USAGE_NODE_OPTIONS")
  fi
  tz=$(field "$u" timezone)
  run_ids_state "$OUT/$id/run-ids.json"
  (cd "$RUNNER_DIR" && in_group timeout --kill-after=60 "${limit}m" env \
    BASE_URL="$SERVE_URL" \
    PATROL_WEB_HEADLESS=true \
    PATROL_WEB_VIDEO="$(field "$u" video)" \
    PATROL_WEB_TIMEOUT="$(field "$u" web_timeout)" \
    PATROL_WEB_TIMEZONE="${tz:-$BROWSER_TZ}" \
    PATROL_WEB_BROWSER_ARGS="$BROWSER_ARGS" \
    PATROL_WEB_STORAGE_STATE="$OUT/$id/run-ids.json" \
    PATROL_WEB_REPORTER="$reporter" \
    ${record_env[@]+"${record_env[@]}"} \
    PATROL_TEST_RESULTS_DIR="$OUT/$id/test-results" \
    PATROL_TEST_REPORT_DIR="$OUT/$id/playwright-report" \
    "$REAL_NPX" playwright test tests/test.spec.ts --grep "$(leg_grep "$(field "$u" targets)")")
}

field() { jq -r --arg k "$2" '.[$k] // ""' <<<"$1"; }

# --- Recording (see the header) ---

usage_warning() { echo "::warning::$1: $2"; }

# Ask the backend's recorder for a snapshot: $USAGE_DIR/<name>.json.
usage_take() { # name
  local try
  rm -f "$USAGE_DIR/$1.json"
  : >"$USAGE_DIR/$1.take" || return 1
  for ((try = 0; try < USAGE_WAIT * 5; try++)); do
    [ ! -f "$USAGE_DIR/$1.json" ] || break
    sleep 0.2
  done
  rm -f "$USAGE_DIR/$1.take"
  # An empty answer is a fault too: it must not look like "nothing was used".
  jq -e 'type == "object" and length > 0' "$USAGE_DIR/$1.json" >/dev/null 2>&1
}

# Changes when the backend starts again.
recorder_id() { cat "$USAGE_DIR/recorder.id" 2>/dev/null || echo unknown; }

read_coverage() { # app.mjs arguments
  (cd "$ROOT" && timeout 600 node "$E2E_DIR/usage/app.mjs" "$@")
}

stop_reader() {
  [ -n "$READER_PID" ] || return 0
  touch "$RAW/.stop"
  wait "$READER_PID" 2>/dev/null
  READER_PID=""
}

# Before a leg's seeds.
usage_start() { # id app_dir
  RAW_APP=$2
  mkdir -p "$USAGE_DIR"
  rm -f "$OUT/$1/used-backend.json" "$OUT/$1/used-app.json" "$USAGE_DIR/$1".*
  BOOT_ID=""
  if usage_take "$1.boot"; then
    BOOT_ID=$(recorder_id)
  else
    usage_warning "$1" "used-backend.json is missing: the backend recorder gave no boot snapshot"
  fi
  RAW=$OUT/.raw/$1
  rm -rf "$RAW"
  mkdir -p "$RAW"
  (
    waited=0
    while [ ! -e "$RAW/.stop" ]; do
      sleep 1
      waited=$((waited + 1))
      [ "$waited" -ge "$USAGE_READ_SECONDS" ] || continue
      waited=0
      read_coverage --partial "$RAW_APP" "$RAW" "$RAW/.app.json" >/dev/null 2>&1
    done
  ) &
  READER_PID=$!
}

# After a leg's tests, before its after_cmd.
usage_collect() { # id
  local said rc
  if [ -n "$BOOT_ID" ]; then
    if ! usage_take "$1.leg"; then
      usage_warning "$1" "used-backend.json is missing: the backend recorder gave no snapshot of the leg"
      BOOT_ID=""
    elif [ "$(recorder_id)" != "$BOOT_ID" ]; then
      usage_warning "$1" "used-backend.json is missing: the backend started again during the leg, so what ran before is lost"
      BOOT_ID=""
    fi
  fi
  stop_reader
  said=$(read_coverage "$RAW_APP" "$RAW" "$RAW/.app.json" "$OUT/$1/playwright-report/results.json" 2>&1)
  rc=$?
  # Only its summary: the logs are public, and a crash dump could name files.
  said=$(sed -n 's/^not whole: //p' <<<"$said")
  said=${said:-app.mjs did not finish}
  case "$rc" in
    0) ;;
    2) usage_warning "$1" "used-app.json is incomplete: $said" ;;
    *)
      rm -f "$RAW/.app.json"
      usage_warning "$1" "used-app.json is missing (exit $rc): $said"
      ;;
  esac
}

# Once the leg's result is known.
usage_write() { # id passed
  if [ -n "$BOOT_ID" ]; then
    jq -cn --arg sha "$SHA" --arg leg "$1" --argjson passed "$2" \
      --slurpfile boot "$USAGE_DIR/$1.boot.json" --slurpfile used "$USAGE_DIR/$1.leg.json" \
      '{sha: $sha, leg: $leg, passed: $passed, complete: true, boot: $boot[0], used: $used[0]}' >"$OUT/$1/used-backend.json" || {
      rm -f "$OUT/$1/used-backend.json"
      usage_warning "$1" "used-backend.json is missing: it could not be written"
    }
  fi
  if [ -f "$RAW/.app.json" ]; then
    jq -cn --arg sha "$SHA" --arg leg "$1" --argjson passed "$2" \
      --slurpfile tests "$RAW/.app.json" --slurpfile missing "$RAW/.app.json.missing" \
      '{sha: $sha, leg: $leg, passed: $passed, complete: ($missing[0] == []), missing: $missing[0], tests: $tests[0]}' \
      >"$OUT/$1/used-app.json" || {
      rm -f "$OUT/$1/used-app.json"
      usage_warning "$1" "used-app.json is missing: it could not be written"
    }
  fi
  rm -rf "$RAW" "$USAGE_DIR/$1".*
}

# A recording runs every leg, so none counts as passed before.
passed_before=" "
[ "$RECORD" = true ] || passed_before=" $(bash "$E2E_DIR/passed_units.sh" "$SHA" "$CFG" || true) "

watch_pid=""
cleanup() {
  stop_server
  stop_reader
  if [ -n "$watch_pid" ]; then kill "$watch_pid" 2>/dev/null; fi
}
trap cleanup EXIT
check_replaced || true
if [ -n "$DEPLOY_APPS" ] && ! replaced; then
  (
    while sleep "$WATCH_SECONDS"; do
      if check_replaced; then
        echo "::warning::A newer Deploy run replaced this one: $(cat "$STOP"). Stopping this runner."
        # A Patrol run or gate may be just about to start, past the runner's
        # own check, so keep looking until the runner ends.
        stopped=""
        while kill -0 $$ 2>/dev/null; do # $$ is the runner, also in this subshell
          pg=$(cat "$PGID_FILE" 2>/dev/null)
          if [ -n "$pg" ] && [ "$pg" != "$stopped" ]; then
            kill -TERM -- "-$pg" 2>/dev/null || kill -TERM "$pg" 2>/dev/null
            stopped=$pg
          fi
          sleep 1
        done
        exit 0
      fi
    done
  ) &
  watch_pid=$!
fi

count=$(jq 'length' <<<"$UNITS")
failed=0
ran=0
for ((i = 0; i < count; i++)); do
  u=$(jq -c ".[$i]" <<<"$UNITS")
  id=$(field "$u" id)
  if replaced; then
    printf '| %s | not run: replaced | - |\n' "$id" >>"$ROWS"
    continue
  fi
  case "$passed_before" in
    *" $id "*)
      echo "$id passed on this commit before: skipped"
      printf '| %s | passed before | - |\n' "$id" >>"$ROWS"
      continue
      ;;
  esac
  mkdir -p "$OUT/$id"
  start=$(date +%s)
  result=passed
  reason=""
  fix_run_ids

  if [ "$ran" -gt 0 ]; then
    if [ "$(field "$u" mock)" = true ]; then
      echo "::group::$id: restart backend and mock-server"
      restart_backend || { result=failed reason="backend restart"; }
      echo "::endgroup::"
    fi
    echo "::group::$id: empty the margin queue"
    purge_margin_queue ||
      echo "::warning::$id: could not empty the margin queue; its seeds may wait behind the last leg's messages"
    echo "::endgroup::"
  fi
  ran=$((ran + 1))

  [ "$RECORD" != true ] || usage_start "$id" "$(field "$u" app_dir)"

  if [ "$result" = passed ]; then
    n=$(jq '.seeds | length' <<<"$u")
    for ((s = 0; s < n; s++)); do
      cmd=$(jq -r ".seeds[$s].cmd" <<<"$u")
      marker=$(jq -r ".seeds[$s].marker" <<<"$u")
      echo "::group::$id: seed $((s + 1)) of $n ($cmd)"
      seed "$cmd" "$marker" "$OUT/$id/seed-$((s + 1)).log"
      rc=$?
      echo "::endgroup::"
      if [ "$rc" -ne 0 ]; then
        result=failed reason="seed '$cmd' never printed '$marker'"
        break
      fi
      replaced && break
    done
  fi

  gate=$(field "$u" gate)
  if [ "$result" = passed ] && [ -n "$gate" ] && ! replaced; then
    echo "::group::$id: gate $gate"
    gate_run "$id" "$gate" || result=failed reason="gate $gate"
    echo "::endgroup::"
  fi

  if [ "$result" = passed ] && ! replaced; then
    prepare_app "$(field "$u" app_dir)" "$(field "$u" base_href)" || result=failed reason="app setup"
  fi

  if [ "$result" = passed ] && ! replaced; then
    limit=$(patrol_limit "$(field "$u" minutes)")
    rc=0
    if ! served_once "$u"; then
      stop_server # its own Patrol run needs port 3005
      echo "::group::$id: Patrol tests ($(field "$u" targets)), limit $limit min"
      patrol_run "$id" "$(field "$u" app_dir)" "$(field "$u" targets)" "$(field "$u" video)" \
        "$(field "$u" web_timeout)" "$(field "$u" timezone)" "$(field "$u" extra_args)" "$limit"
      rc=$?
      echo "::endgroup::"
    elif ! ensure_server "$(field "$u" app_dir)"; then
      app=$(field "$u" app_dir)
      result=failed reason="its app was not served (see serve-${app##*/}.log)"
    elif ! replaced; then # it may have been replaced while the app compiled
      echo "::group::$id: Patrol tests ($(field "$u" targets)) on the served app, limit $limit min"
      playwright_run "$id" "$u" "$limit"
      rc=$?
      echo "::endgroup::"
    fi
    if [ "$rc" -eq 124 ]; then
      result=failed reason="Patrol tests did not end within $limit min"
    elif [ "$rc" -ne 0 ]; then
      result=failed reason="Patrol tests"
    fi
  fi

  if [ "$RECORD" = true ] && ! replaced; then usage_collect "$id"; fi

  after=$(field "$u" after_cmd)
  after_marker=$(field "$u" after_marker)
  if [ -n "$after" ]; then
    echo "::group::$id: after ($after)"
    if [ -n "$after_marker" ]; then
      seed "$after" "$after_marker" "$OUT/$id/after.log"
    else
      (cd "$ROOT/functional-test" && timeout 300 bash -c "$after")
    fi
    rc=$?
    echo "::endgroup::"
    if [ "$rc" -ne 0 ] && [ "$result" = passed ]; then
      result=failed reason="after_cmd '$after'"
    fi
  fi

  if [ "$RECORD" = true ] && ! replaced; then
    usage_write "$id" "$([ "$result" = passed ] && echo true || echo false)"
  fi

  minutes=$(awk -v s="$(($(date +%s) - start))" 'BEGIN { printf "%.1f", s / 60 }')
  if replaced; then
    printf '| %s | stopped: replaced | %s |\n' "$id" "$minutes" >>"$ROWS"
  elif [ "$result" = passed ]; then
    echo "$id" >>"$OUT/passed.txt"
    printf '| %s | passed | %s |\n' "$id" "$minutes" >>"$ROWS"
  else
    failed=$((failed + 1))
    echo "::error::$id failed: $reason"
    printf '| %s | failed: %s | %s |\n' "$id" "$reason" "$minutes" >>"$ROWS"
  fi
done

stop_server
if [ -n "$watch_pid" ]; then
  kill "$watch_pid" 2>/dev/null
  wait "$watch_pid" 2>/dev/null
fi

{
  echo "### Web E2E runner: $(jq -r 'map(.id) | join(", ")' <<<"$UNITS")"
  echo
  if replaced; then
    echo "Replaced by a newer Deploy run: $(cat "$STOP")"
    echo
  fi
  echo "| leg | result | minutes |"
  echo "|---|---|---|"
  cat "$ROWS"
} >"$OUT/summary.md"
cat "$OUT/summary.md"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$OUT/summary.md" >>"$GITHUB_STEP_SUMMARY"; fi

if replaced; then
  echo "::error::A newer Deploy run replaced this one, so its E2E stopped: $(cat "$STOP"). To ship this commit anyway, dispatch Deploy again with its SHA."
  exit 1
fi
[ "$failed" -eq 0 ]
