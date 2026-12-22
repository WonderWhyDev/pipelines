#!/usr/bin/env bash
# Tests for the web E2E runner scripts: passed_units.sh, replaced.sh and
# run_units.sh (with stub dart, patrol, flutter and docker commands).
#
#   bash .github/e2e/e2e.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d)
trap 'pkill -f "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$3] got [$2]"; fi; }
has() { if grep -qF -- "$3" "$2"; then ok "$1"; else bad "$1: no [$3] in $2"; fi; }
hasnt() { if grep -qF -- "$3" "$2"; then bad "$1: [$3] found in $2"; else ok "$1"; fi; }

SHA=0123456789abcdef0123456789abcdef01234567
CFG=abcdef0123456789

echo "passed_units.sh"
cat >"$TMP/caches.json" <<EOF
{"actions_caches":[
 {"key":"e2e-ok-$SHA-$CFG-111-1-2-journey.lease+suite.books"},
 {"key":"e2e-ok-$SHA-$CFG-111-2-3-suite.fuel"},
 {"key":"e2e-ok-$SHA-$CFG-222-1-1-journey.lease+journey.trading"},
 {"key":"e2e-ok-$SHA-ffffffffffffffff-111-1-1-suite.other_config"},
 {"key":"e2e-ok-ffff${SHA:4}-$CFG-111-1-1-suite.other_commit"},
 {"key":"e2e-ok-$SHA-$CFG-111-1-4-not a unit"},
 {"key":"something-else"}
]}
EOF
got=$(E2E_CACHES_JSON="$TMP/caches.json" bash "$HERE/passed_units.sh" "$SHA" "$CFG")
eq "this commit and config only, sorted, once each" "$got" "journey.lease journey.trading suite.books suite.fuel"
echo '{"actions_caches":[]}' >"$TMP/none.json"
eq "no record: nothing" "$(E2E_CACHES_JSON="$TMP/none.json" bash "$HERE/passed_units.sh" "$SHA" "$CFG")" ""
if E2E_CACHES_JSON="$TMP/none.json" bash "$HERE/passed_units.sh" "main" "$CFG" >/dev/null 2>&1; then
  bad "a branch name instead of a sha: error"
else ok "a branch name instead of a sha: error"; fi

echo "replaced.sh"
JOBS=$TMP/jobs
mkdir -p "$JOBS"
job() { printf '{"jobs":[{"name":"resolve","conclusion":%s},{"name":"e2e","conclusion":null}]}' "$2" >"$JOBS/$1.json"; }
for id in 50 100 150 200 250 300; do job "$id" '"success"'; done
run() { # runs_json_items run_id apps
  printf '{"workflow_runs":[%s]}' "$1" >"$TMP/runs.json"
  E2E_RUNS_JSON="$TMP/runs.json" E2E_JOBS_DIR="$JOBS" bash "$HERE/replaced.sh" "$2" "$3"
}
mk() { printf '{"id":%s,"display_title":"Deploy_-_main_-_%s","conclusion":%s,"html_url":"u%s"}' "$1" "$2" "$3" "$1"; }
eq "newer run, same apps" "$(run "$(mk 200 backend+web null)" 100 "backend web")" "200 Deploy_-_main_-_backend+web u200"
eq "newer run with more apps" "$(run "$(mk 200 backend+web null)" 100 "web")" "200 Deploy_-_main_-_backend+web u200"
eq "newer run with fewer apps: not replaced" "$(run "$(mk 200 web null)" 100 "backend web")" ""
eq "newer run of the other app: not replaced" "$(run "$(mk 200 backend null)" 100 "web")" ""
eq "newer cancelled run: not replaced" "$(run "$(mk 200 backend+web '"cancelled"')" 100 "backend web")" ""
eq "newer failed run still replaces" "$(run "$(mk 200 web '"failure"')" 100 "web")" "200 Deploy_-_main_-_web u200"
eq "older run: not replaced" "$(run "$(mk 50 backend+web null)" 100 "backend web")" ""
eq "own run: not replaced" "$(run "$(mk 100 backend+web null)" 100 "backend web")" ""
eq "the newest of several" "$(run "$(mk 150 web null),$(mk 300 web null),$(mk 250 web null)" 100 "web")" "300 Deploy_-_main_-_web u300"
eq "a run name of another format: ignored" \
  "$(run '{"id":200,"display_title":"Web_Pipeline_-_main","conclusion":null,"html_url":"u"}' 100 "web")" ""
eq "no apps: never replaced" "$(run "$(mk 200 backend+web null)" 100 "")" ""
job 400 '"failure"'
eq "a newer run whose resolve failed (mistyped branch): not replaced" "$(run "$(mk 400 web '"failure"')" 100 web)" ""
job 401 null
eq "a newer run still resolving: not replaced yet" "$(run "$(mk 401 web null)" 100 web)" ""
eq "an unresolved newest run is passed over for a resolved one" \
  "$(run "$(mk 400 web '"failure"'),$(mk 200 web null)" 100 web)" "200 Deploy_-_main_-_web u200"
echo "not json" >"$TMP/runs.json"
got=$(E2E_RUNS_JSON="$TMP/runs.json" bash "$HERE/replaced.sh" 100 web 2>/dev/null)
eq "an answer that is not JSON: nothing, no failure" "$?:$got" "0:"

echo "run_units.sh"
# A fake wonderWhy checkout and stub commands that log their calls.
WW=$TMP/ww
BIN=$TMP/bin
LOG=$TMP/calls
mkdir -p "$WW/functional-test/bin" "$WW/functional-test/scripts" "$WW/functional-test/testReports" \
  "$WW/flutter/apps/wondermove_web/web" "$WW/flutter/apps/wondermake_web/web" "$BIN"
cat >"$WW/functional-test/bin/wait-for-backend.sh" <<'EOF'
#!/usr/bin/env bash
echo "wait-for-backend" >>"$CALLS"
EOF
cat >"$WW/functional-test/scripts/gen_test_report.py" <<'EOF'
open('testReports/report.html', 'w').write('gate report')
EOF
cat >"$BIN/dart" <<'EOF'
#!/usr/bin/env bash
echo "dart $*" >>"$CALLS"
case "$1" in
  run)
    name=${2#tool/seed_}
    name=${name%.dart}
    echo "seed $name E2E_RUN=${E2E_RUN:-}" >>"$CALLS"
    if [ "${3:-}" = "--off" ]; then
      echo "[seed-$name] switched off."
      if [ -n "${OFF_HANG:-}" ]; then exec sleep 30; fi
      exit "${OFF_RC:-0}"
    fi
    case " ${SEED_SILENT:-} " in *" $name "*) exec sleep 30 ;; esac
    echo "[seed-$name] done."
    # Like a real seed it does not exit, and it has a child of its own.
    sleep 30 &
    printf '%s\n' $$ $! >>"${CALLS%/*}/seed.pids"
    wait
    ;;
  test) exit "${GATE_RC:-0}" ;;
esac
EOF
cat >"$BIN/patrol" <<'EOF'
#!/usr/bin/env bash
if [ -n "${E2E_SERVE_DIR:-}" ]; then
  # Serving an app once: like patrol, run the Playwright spec in its
  # web_runner folder, which hold/npx (first on PATH) holds.
  echo "patrol-serve $* @${PWD##*/apps/}" >>"$CALLS"
  echo $$ >>"${CALLS%/*}/serve.pids"
  [ -z "${SERVE_FAIL:-}" ] || exit 1
  mkdir -p "${CALLS%/*}/web_runner" && cd "${CALLS%/*}/web_runner" &&
    BASE_URL=http://localhost:3005 npx playwright test tests/test.spec.ts
  echo "patrol-serve stopped" >>"$CALLS"
  exit 0
fi
echo "patrol $* @${PWD##*/apps/}" >>"$CALLS"
target=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target) target=$2; shift ;;
    --web-report-dir) mkdir -p "$2" && echo report >"$2/index.html"; report=$2; shift ;;
  esac
  shift
done
web-coverage "${report:-}"
if [ -n "${PATROL_SLEEP:-}" ]; then sleep "$PATROL_SLEEP"; fi
[ -z "${RESTARTS:-}" ] || echo restarted >"$E2E_USAGE_DIR/recorder.id"
case "$target" in *"${PATROL_FAIL:-no-such-target}"*) exit 1 ;; esac
exit 0
EOF
# shellcheck disable=SC2016 # the stubs expand these when they run
printf '#!/usr/bin/env bash\necho "flutter $* @${PWD##*/apps/}" >>"$CALLS"\n' >"$BIN/flutter"
cat >"$BIN/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$CALLS"
case " $* " in *" exec "*) exit "${DOCKER_EXEC_RC:-0}" ;; esac
exit 0
EOF
# What a Playwright run is given to record with, and then, as Patrol's web
# runner does, one raw coverage file and results.json.
cat >"$BIN/web-coverage" <<'EOF'
#!/usr/bin/env bash
echo "web-env coverage=${PATROL_WEB_COVERAGE_DIR-unset} reporter=${PATROL_WEB_REPORTER-unset}" >>"$CALLS"
[ -n "${PATROL_WEB_COVERAGE_DIR:-}" ] || exit 0
[ -z "${NO_COVERAGE:-}" ] || exit 0
cp "${CALLS%/*}/raw.json" "$PATROL_WEB_COVERAGE_DIR/t1.json"
: >"$PATROL_WEB_COVERAGE_DIR/.hooked"
echo "preload ${NODE_OPTIONS-unset}" >>"$CALLS"
[ -z "${NO_RESULTS:-}" ] || exit 0
mkdir -p "$1" &&
  echo '{"suites":[{"specs":[{"id":"t1","title":"opens home","tests":[{"results":[{"status":"passed"}]}]}]}]}' >"$1/results.json"
EOF
# The real npx: a leg's Playwright run on the served app.
cat >"$BIN/npx" <<'EOF'
#!/usr/bin/env bash
grep="" prev=""
for a in "$@"; do
  if [ "$prev" = --grep ]; then grep=$a; fi
  prev=$a
done
state=${PATROL_WEB_STORAGE_STATE:-/dev/null}
echo "npx $* @${PWD##*/} tz=${PATROL_WEB_TIMEZONE:-} video=${PATROL_WEB_VIDEO:-}" \
  "timeout=${PATROL_WEB_TIMEOUT:-} base=${BASE_URL:-}" \
  "run=$(jq -r '.origins[0].localStorage[] | select(.name == "e2e_run.E2E_RUN") | .value' "$state" 2>/dev/null)" \
  "ids=$(jq '.origins[0].localStorage | length' "$state" 2>/dev/null)" \
  "origin=$(jq -r '.origins[0].origin' "$state" 2>/dev/null)" >>"$CALLS"
if [ -n "${PATROL_TEST_REPORT_DIR:-}" ]; then
  mkdir -p "$PATROL_TEST_REPORT_DIR" && echo report >"$PATROL_TEST_REPORT_DIR/index.html"
fi
web-coverage "${PATROL_TEST_REPORT_DIR:-}"
if [ -n "${NPX_SLEEP:-}" ]; then sleep "$NPX_SLEEP"; fi
case "$grep" in *"${NPX_FAIL:-no-such-group}"*) exit 1 ;; esac
exit 0
EOF
cat >"$BIN/curl" <<'EOF'
#!/usr/bin/env bash
exit "${CURL_RC:-0}"
EOF
# The runner frees port 3005 with fuser; that must not reach this machine's
# processes.
cat >"$BIN/fuser" <<'EOF'
#!/usr/bin/env bash
echo "fuser $*" >>"$CALLS"
# NEWER_RUN: a newer Deploy run appears now, just before the Patrol run starts,
# and this returns once the watcher has noticed it.
if [ -n "${NEWER_RUN:-}" ]; then
  date +%s >"${CALLS%/*}/appeared"
  cp "$NEWER_RUN" "$E2E_RUNS_JSON.new" && mv "$E2E_RUNS_JSON.new" "$E2E_RUNS_JSON"
  for ((i = 0; i < 300; i++)); do
    [ -s "$OUT/.replaced" ] && break
    sleep 0.2
  done
  sleep 2 # the watcher has looked for a run to stop by now, and found none
fi
exit 0
EOF
chmod +x "$BIN"/* "$WW/functional-test/bin/wait-for-backend.sh"

unit() { # id app_dir base_href targets seeds_json gate after_cmd timezone extra_args mock
  jq -nc --arg id "$1" --arg app "$2" --arg href "$3" --arg targets "$4" --argjson seeds "$5" \
    --arg gate "$6" --arg after "$7" --arg tz "$8" --arg extra "$9" --argjson mock "${10}" \
    '{id: $id, name: ($id | split(".")[1]), kind: ($id | split(".")[0]), mock: $mock, box: false,
      minutes: 5, first: false, app_dir: $app, base_href: $href, targets: $targets, seeds: $seeds,
      gate: $gate, after_cmd: $after, after_marker: "", video: "on", web_timeout: "1200000",
      timezone: $tz, extra_args: $extra}'
}
seeds() { # name... -> seeds json
  local out="[" sep="" n
  for n in "$@"; do
    out="$out$sep{\"cmd\":\"dart run tool/seed_$n.dart\",\"marker\":\"seed-$n] done\"}"
    sep=","
  done
  echo "$out]"
}
WM=flutter/apps/wondermove_web
MK=flutter/apps/wondermake_web
ALPHA=$(unit journey.alpha "$WM" /new/ patrol_test/journey/alpha_test.dart "$(seeds alpha)" test/mock/ "" "" "" true)
BETA=$(unit suite.beta "$WM" /new/ patrol_test/suites/b1_test.dart,patrol_test/suites/b2_test.dart \
  "$(seeds b1 b2)" "" "dart run tool/seed_beta.dart --off" Asia/Dubai "--web-retries 1" true)
GAMMA=$(unit journey.gamma "$MK" /make/ patrol_test "$(seeds gamma)" "" "" "" "" true)
DELTA=$(unit journey.delta "$MK" /make/ patrol_test "$(seeds delta)" "" "" "" "" false)
EPS=$(unit suite.eps "$WM" /new/ patrol_test/suites/e_test.dart "$(seeds e)" "" "" "" "" false)

# runner <units json> [VAR=value...]: runs run_units.sh in a fresh fake checkout;
# sets RC; OUT is $TMP/out.
runner() {
  local units=$1
  shift
  rm -rf "$TMP/out" "$LOG" "$TMP/serve.pids" "$TMP/seed.pids"
  : >"$LOG"
  printf '<base href="/new/">\n' >"$WW/$WM/web/index.html"
  printf '<base href="/make/">\n' >"$WW/$MK/web/index.html"
  rm -f "$WW/functional-test/testReports/report.html"
  (
    cd "$WW" &&
      env PATH="$BIN:$PATH" CALLS="$LOG" UNITS="$units" OUT="$TMP/out" E2E_DIR="$HERE" \
        SHA="$SHA" CFG="$CFG" PATROL_MODE=debug COMPOSE_FILES="-f compose.yml -f compose.mock.yml" \
        PROJECT=e2e-1 WEB_PORT=80 TZ=Asia/Kolkata ND_RUN=7 E2E_RUN=7 RUN_ID=100 DEPLOY_APPS= \
        E2E_CACHES_JSON="$TMP/none.json" E2E_RUNS_JSON="$TMP/runs.json" E2E_JOBS_DIR="$JOBS" \
        GITHUB_STEP_SUMMARY= "$@" \
        bash "$HERE/run_units.sh"
  ) >"$TMP/runner.log" 2>&1
  RC=$?
}
passed_now() { paste -sd' ' "$TMP/out/passed.txt"; }
# Processes listed in a pid file of the last run that are still alive.
alive() { # pid_file
  local p out=""
  [ -f "$1" ] || return 0
  while read -r p; do
    if kill -0 "$p" 2>/dev/null; then out="$out $p"; fi
  done <"$1"
  echo "$out"
}

printf '{"actions_caches":[{"key":"e2e-ok-%s-%s-9-1-1-journey.gamma"}]}' "$SHA" "$CFG" >"$TMP/gamma.json"
# A seed of another E2E run on this machine: the runner must leave it alone.
(exec -a "$TMP/other-run/tool/seed_other.dart" sleep 600) &
other=$!
runner "[$ALPHA,$BETA,$GAMMA]" E2E_CACHES_JSON="$TMP/gamma.json"
if kill -0 "$other" 2>/dev/null; then ok "a seed of another run is left running"; else
  bad "a seed of another run was stopped"
fi
kill "$other" 2>/dev/null
wait "$other" 2>/dev/null
eq "the runner's own seeds and their children are stopped" "$(alive "$TMP/seed.pids")" ""
eq "all green: exit 0" "$RC" 0
eq "all green: passed.txt names the units run now" "$(passed_now)" "journey.alpha suite.beta"
has "a unit that passed before is skipped" "$TMP/out/summary.md" "| journey.gamma | passed before | - |"
hasnt "a skipped unit runs no seed" "$LOG" "seed_gamma"
eq "backend restarted once: before the 2nd mock unit only" "$(grep -c 'restart backend mock-server' "$LOG")" 1
has "restart uses the stack's compose files" "$LOG" "docker compose -f compose.yml -f compose.mock.yml -p e2e-1 restart backend mock-server"
eq "margin queue emptied once: before the 2nd unit only" "$(grep -c 'exec -T ministack python -c' "$LOG")" 1
has "the queue is emptied in the stack's ministack" "$LOG" "docker compose -f compose.yml -f compose.mock.yml -p e2e-1 exec -T ministack python -c"
has "the queue emptied is margin" "$LOG" 'QueueName="margin"'
eq "the queue is emptied after the restart, before the unit's seeds" \
  "$(grep -oE 'restart backend|exec -T ministack|seed_b1' "$LOG" | paste -sd, -)" "restart backend,exec -T ministack,seed_b1"
eq "seeds run in order" "$(grep -o 'seed_[a-z0-9]*\.dart$' "$LOG" | paste -sd' ' -)" \
  "seed_alpha.dart seed_b1.dart seed_b2.dart"
has "the gate runs" "$LOG" "dart test --file-reporter=json:testReports/results.json test/mock/"
eq "gate report kept with the unit" "$(cat "$TMP/out/journey.alpha/hdfc-mock-gate-report.html")" "gate report"
eq "one Patrol run per unit" "$(grep -c '^patrol test' "$LOG")" 2
has "Patrol gets the unit's targets" "$LOG" "--target patrol_test/suites/b1_test.dart,patrol_test/suites/b2_test.dart"
has "Patrol gets the build mode" "$LOG" "--debug --target patrol_test/journey/alpha_test.dart --web-port 3005 --dart-define=ENV=local --dart-define=E2E=true --dart-define=ND_RUN="
eq "Patrol gets all eleven run ids, fixed when the unit starts" \
  "$(grep -m1 'alpha_test' "$LOG" | grep -oE -- '--dart-define=[A-Z0-9]+_RUN=[0-9]{10} ' | wc -l | tr -d ' ')" 11
ids=$(grep -m1 'alpha_test' "$LOG" | grep -oE -- '--dart-define=E2E_RUN=[0-9]+' | cut -d= -f3)
has "the seeds see the same run id" "$LOG" "seed alpha E2E_RUN=$ids"
has "a default Patrol limit: twice the minutes plus 10, at least 20" "$TMP/runner.log" "limit 20 min"
has "a suite's timezone and extra args" "$LOG" "--web-timezone Asia/Dubai --web-retries 1"
has "the default timezone" "$LOG" "--web-timezone Asia/Kolkata --web-browser-args"
has "reports go to the unit's own dir" "$LOG" "--web-report-dir $TMP/out/journey.alpha/playwright-report"
eq "the app is set up once" "$(grep -c '^flutter pub get' "$LOG")" 1
eq "base href rewritten for the app that ran" "$(cat "$WW/$WM/web/index.html")" '<base href="/">'
eq "the app that did not run is untouched" "$(cat "$WW/$MK/web/index.html")" '<base href="/make/">'
has "after_cmd runs" "$LOG" "dart run tool/seed_beta.dart --off"
has "summary row of a passed unit" "$TMP/out/summary.md" "| suite.beta | passed |"

runner "[$ALPHA,$BETA]" PATROL_FAIL=b2_test
eq "a red unit: exit 1" "$RC" 1
eq "a red unit is not recorded" "$(passed_now)" "journey.alpha"
has "after_cmd runs when the tests fail" "$LOG" "dart run tool/seed_beta.dart --off"
has "the reason is in the summary" "$TMP/out/summary.md" "| suite.beta | failed: Patrol tests |"
has "the failure is an error annotation" "$TMP/runner.log" "::error::suite.beta failed: Patrol tests"

runner "[$ALPHA,$BETA]" SEED_SILENT=alpha E2E_SEED_WAIT_TRIES=1
eq "a seed without its marker: exit 1" "$RC" 1
has "the seed is the reason" "$TMP/out/summary.md" "failed: seed 'dart run tool/seed_alpha.dart' never printed 'seed-alpha] done'"
hasnt "no Patrol run after a red seed" "$LOG" "alpha_test.dart"
eq "the next unit still runs" "$(passed_now)" "suite.beta"

runner "[$ALPHA,$BETA]" GATE_RC=1
has "a red gate fails its unit" "$TMP/out/summary.md" "| journey.alpha | failed: gate test/mock/ |"
hasnt "no Patrol run after a red gate" "$LOG" "alpha_test.dart"

runner "[$BETA]" OFF_RC=1
eq "a red after_cmd fails its unit" "$RC" 1
has "after_cmd is the reason" "$TMP/out/summary.md" "failed: after_cmd"
hasnt "one unit: the queue is not emptied" "$LOG" "exec -T ministack"

runner "[$EPS]" PATROL_SLEEP=10 E2E_PATROL_LIMIT_MINUTES=0.05
eq "a Patrol run over its limit: exit 1" "$RC" 1
has "a Patrol run over its limit: the reason" "$TMP/out/summary.md" "failed: Patrol tests did not end within 0.05 min"

OFFU=$(unit journey.offu "$WM" /new/ patrol_test/journey/o_test.dart "$(seeds offu)" "" \
  "dart run tool/seed_offu.dart --off" "" "" false | jq -c '.after_marker = "switched off"')
started=$(date +%s)
runner "[$OFFU]" OFF_HANG=1
eq "an after_cmd that prints its marker, then hangs: passed" "$RC" 0
if [ $(($(date +%s) - started)) -lt 20 ]; then ok "an after_cmd with a marker is stopped once it prints it"; else
  bad "an after_cmd with a marker waited for its exit"
fi

runner "[$DELTA,$EPS]"
eq "units without the mock: exit 0" "$RC" 0
hasnt "no backend restart without the mock" "$LOG" "restart"
eq "without the mock the queue is still emptied before the 2nd unit" "$(grep -c 'exec -T ministack' "$LOG")" 1
eq "two apps: each set up once" "$(grep -c '^flutter pub get' "$LOG")" 2
has "wondermake runs in its own app dir" "$LOG" "@wondermake_web"
eq "wondermake's base href rewritten" "$(cat "$WW/$MK/web/index.html")" '<base href="/">'

runner "[$DELTA,$EPS]" DOCKER_EXEC_RC=1
eq "the queue cannot be emptied: the units still pass" "$RC" 0
eq "the queue cannot be emptied: both recorded" "$(passed_now)" "journey.delta suite.eps"
has "the queue cannot be emptied: a warning" "$TMP/runner.log" "::warning::suite.eps: could not empty the margin queue"

mk 200 backend+web null | sed 's/^/{"workflow_runs":[/; s/$/]}/' >"$TMP/runs.json"
runner "[$ALPHA,$BETA]" DEPLOY_APPS="backend web"
eq "replaced before the start: exit 1" "$RC" 1
hasnt "replaced before the start: no Patrol run" "$LOG" "patrol test"
has "replaced before the start: units not run" "$TMP/out/summary.md" "| journey.alpha | not run: replaced | - |"
eq "replaced: nothing recorded" "$(passed_now)" ""
has "replaced: the newer run is named" "$TMP/runner.log" "200 Deploy_-_main_-_backend+web u200"

NEWER=$TMP/newer.json
mk 200 backend+web null | sed 's/^/{"workflow_runs":[/; s/$/]}/' >"$NEWER"
no_newer_run() {
  echo '{"workflow_runs":[]}' >"$TMP/runs.json"
  rm -f "$TMP/appeared" "$LOG"
}
# A newer run appears once the runner logs a line matching $1, or after 2
# minutes; $TMP/appeared says when.
appear_after() { # pattern
  no_newer_run
  (
    for ((i = 0; i < 600; i++)); do
      grep -q -- "$1" "$LOG" 2>/dev/null && break
      sleep 0.2
    done
    date +%s >"$TMP/appeared"
    cp "$NEWER" "$TMP/runs.json.new" && mv "$TMP/runs.json.new" "$TMP/runs.json"
  ) &
  appear_pid=$!
}
# Seconds since the newer run appeared; a huge number if it never did.
since_appeared() { echo $(($(date +%s) - $(cat "$TMP/appeared" 2>/dev/null || echo 0))); }

appear_after '^patrol test'
runner "[$ALPHA,$BETA]" DEPLOY_APPS="backend web" E2E_WATCH_SECONDS=1 PATROL_SLEEP=20
took=$(since_appeared)
kill "$appear_pid" 2>/dev/null
wait "$appear_pid" 2>/dev/null
eq "replaced while running: exit 1" "$RC" 1
if [ "$took" -lt 15 ]; then ok "replaced while running: the running Patrol run is stopped (${took}s)"; else
  bad "replaced while running: took ${took}s, Patrol was not stopped"
fi
has "replaced while running: the running unit is marked" "$TMP/out/summary.md" "| journey.alpha | stopped: replaced |"
has "replaced while running: the rest do not run" "$TMP/out/summary.md" "| suite.beta | not run: replaced | - |"
eq "replaced while running: nothing recorded" "$(passed_now)" ""

# The watcher can notice between the runner's last check and the Patrol run's
# start; the fuser stub makes it notice there.
no_newer_run
runner "[$EPS]" DEPLOY_APPS="backend web" E2E_WATCH_SECONDS=1 PATROL_SLEEP=20 NEWER_RUN="$NEWER"
took=$(since_appeared)
eq "replaced just before Patrol starts: exit 1" "$RC" 1
if [ "$took" -lt 15 ]; then ok "replaced just before Patrol starts: the Patrol run is stopped (${took}s)"; else
  bad "replaced just before Patrol starts: took ${took}s, Patrol was not stopped"
fi
has "replaced just before Patrol starts: the leg is marked" "$TMP/out/summary.md" "| suite.eps | stopped: replaced |"

echo "run_units.sh: one compile per app"
# once_apps wm|mk...: these apps' tests read the run ids each leg hands in
# (wonderWhy's patrol_test/helpers/run_ids.dart); the others' do not yet.
once_apps() {
  local a d
  rm -f "$WW/$WM/patrol_test/helpers/run_ids.dart" "$WW/$MK/patrol_test/helpers/run_ids.dart"
  for a in "$@"; do
    if [ "$a" = mk ]; then d=$MK; else d=$WM; fi
    mkdir -p "$WW/$d/patrol_test/helpers"
    # shellcheck disable=SC2016 # Dart source, not shell
    echo 'int runId(String name, int compiled) => int.tryParse(web.window.localStorage.getItem('"'"'e2e_run.$name'"'"') ?? "") ?? compiled;' \
      >"$WW/$d/patrol_test/helpers/run_ids.dart"
  done
}
BETA2=$(jq -c '.extra_args = ""' <<<"$BETA")

once_apps wm
runner "[$ALPHA,$BETA2]"
eq "served once: exit 0" "$RC" 0
eq "served once: both recorded" "$(passed_now)" "journey.alpha suite.beta"
eq "served once: one compile for both legs" "$(grep -c '^patrol-serve test' "$LOG")" 1
has "served once: the compile has the tests of both legs" "$LOG" \
  "--target patrol_test/journey/alpha_test.dart,patrol_test/suites/b1_test.dart,patrol_test/suites/b2_test.dart --web-port 3005"
has "served once: compiled in the build mode, served @app" "$LOG" "patrol-serve test -d chrome --debug --target"
hasnt "served once: no Patrol run per leg" "$LOG" "patrol test"
eq "served once: compiled after the first leg's seeds and gate" \
  "$(grep -oE '^seed alpha|^dart test|^patrol-serve test' "$LOG" | paste -sd, -)" "seed alpha,dart test,patrol-serve test"
eq "served once: one Playwright run per leg" "$(grep -c '^npx playwright test tests/test.spec.ts' "$LOG")" 2
has "served once: Playwright runs patrol's spec in its web_runner folder" "$LOG" "@web_runner tz="
has "served once: a leg runs only its own test file" "$LOG" "--grep (^| )(journey\.alpha_test) "
has "served once: a leg with two test files" "$LOG" "--grep (^| )(suites\.b1_test|suites\.b2_test) "
has "served once: the leg's own timezone" "$LOG" "tz=Asia/Dubai"
has "served once: the default timezone" "$LOG" "tz=Asia/Kolkata"
has "served once: the leg's video and test timeout, on the served app" "$LOG" \
  "video=on timeout=1200000 base=http://localhost:3005"
run_alpha=$(sed -n 's/^seed alpha E2E_RUN=//p' "$LOG")
has "served once: a leg hands its seeds' run ids to its pages" "$LOG" \
  "run=$run_alpha ids=11 origin=http://localhost:3005"
eq "served once: the leg's report in its own dir" "$(cat "$TMP/out/journey.alpha/playwright-report/index.html")" report
has "served once: the backend still restarts between mock legs" "$LOG" "restart backend mock-server"
eq "served once: the server is stopped at the end" "$(alive "$TMP/serve.pids")" ""
has "served once: Patrol stopped serving" "$LOG" "patrol-serve stopped"

runner "[$ALPHA,$BETA2]" NPX_FAIL=b2_test
eq "served once, a red leg: exit 1" "$RC" 1
eq "served once, a red leg: the other recorded" "$(passed_now)" "journey.alpha"
has "served once, a red leg: the reason" "$TMP/out/summary.md" "| suite.beta | failed: Patrol tests |"

once_apps wm mk
runner "[$GAMMA,$ALPHA]"
eq "two apps: exit 0" "$RC" 0
eq "two apps: one compile each, wondermake first" \
  "$(grep -E '^patrol-serve test' "$LOG" | sed 's/.*@//' | paste -sd, -)" "wondermake_web,wondermove_web"
has "two apps: each compile has only its own app's tests" "$LOG" "--target patrol_test --web-port 3005"
has "two apps: a folder target runs every test file below it" "$LOG" "--grep (^| )([A-Za-z0-9_.]+_test) "
eq "two apps: the first server is stopped before the second" \
  "$(grep -oE '^patrol-serve (test|stopped)' "$LOG" | paste -sd, -)" \
  "patrol-serve test,patrol-serve stopped,patrol-serve test,patrol-serve stopped"

once_apps mk
runner "[$ALPHA,$BETA2]"
eq "an app whose tests do not read the handed-in ids: a Patrol run per leg" "$(grep -c '^patrol test' "$LOG")" 2
hasnt "an app whose tests do not read the handed-in ids: not served once" "$LOG" "patrol-serve"

once_apps wm
runner "[$ALPHA,$BETA2]" E2E_COMPILE_ONCE=false
eq "E2E_COMPILE_ONCE=false: a Patrol run per leg" "$(grep -c '^patrol test' "$LOG")" 2
hasnt "E2E_COMPILE_ONCE=false: not served once" "$LOG" "patrol-serve"

runner "[$ALPHA,$BETA]"
eq "a leg with extra_args: exit 0" "$RC" 0
eq "a leg with extra_args: a Patrol run of its own, with its flags" "$(grep -c '^patrol test.*--web-retries 1' "$LOG")" 1
eq "a leg with extra_args: the server is stopped before it (port 3005)" \
  "$(grep -oE '^patrol-serve (test|stopped)|^patrol test' "$LOG" | paste -sd, -)" \
  "patrol-serve test,patrol-serve stopped,patrol test"

runner "[$ALPHA,$BETA2]" SERVE_FAIL=1
eq "the app is not served: exit 1" "$RC" 1
has "the app is not served: the reason" "$TMP/out/summary.md" \
  "| journey.alpha | failed: its app was not served (see serve-wondermove_web.log) |"
has "the app is not served: the next leg of the app fails at once" "$TMP/out/summary.md" \
  "| suite.beta | failed: its app was not served"
eq "the app is not served: tried once" "$(grep -c '^patrol-serve test' "$LOG")" 1
has "the app is not served: an error with its log" "$TMP/runner.log" "::error::wondermove_web: Patrol did not serve the app"

runner "[$ALPHA,$BETA2]" CURL_RC=1
eq "the served app stops answering: exit 0" "$RC" 0
eq "the served app stops answering: served again" "$(grep -c '^patrol-serve test' "$LOG")" 2
has "the served app stops answering: a warning" "$TMP/runner.log" "the served app stopped answering; serving it again"

appear_after '^npx playwright test'
runner "[$ALPHA,$BETA2]" DEPLOY_APPS="backend web" E2E_WATCH_SECONDS=1 NPX_SLEEP=20
took=$(since_appeared)
kill "$appear_pid" 2>/dev/null
wait "$appear_pid" 2>/dev/null
eq "served once, replaced while running: exit 1" "$RC" 1
if [ "$took" -lt 15 ]; then ok "served once, replaced while running: the leg's Playwright run is stopped (${took}s)"; else
  bad "served once, replaced while running: took ${took}s"
fi
has "served once, replaced while running: the leg is marked" "$TMP/out/summary.md" "| journey.alpha | stopped: replaced |"
eq "served once, replaced while running: the server is stopped" "$(alive "$TMP/serve.pids")" ""
once_apps

echo "run_units.sh: recording"
echo 'name: wondermove_web' >"$WW/$WM/pubspec.yaml"
# One compiled function, mapped to line 1 of the app's home.dart.
jq -nc '{entries: [{url: "http://localhost/packages/wondermove_web/home.dart.lib.js", scriptId: "1",
  source: "function f() {}\n",
  sourceMap: ({version: 3, sources: ["home.dart"], names: [], mappings: "AAAA"} | tojson),
  functions: [{functionName: "f", ranges: [{startOffset: 0, endOffset: 15, count: 1}]}]}]}' >"$TMP/raw.json"
# A new folder per case for the recorder's requests and answers.
usage_folder() {
  CASE=$((${CASE:-0} + 1))
  USAGE=$TMP/usage-$CASE
  mkdir -p "$USAGE"
}
# The backend's recorder: answers each take, with $ANSWER if set.
recorder() {
  local f name snapshot
  echo first >"$USAGE/recorder.id"
  while :; do
    for f in "$USAGE"/*.take; do
      [ -e "$f" ] || continue
      name=${f##*/}
      name=${name%.take}
      echo "take $name" >>"$LOG"
      snapshot="{\"src/$name.ts\":[\"f\"]}"
      # Renamed into place, as the real recorder does.
      echo "${ANSWER:-$snapshot}" >"$USAGE/$name.tmp" && mv "$USAGE/$name.tmp" "$USAGE/$name.json"
      mv "$f" "$f.done"
    done
    sleep 0.1
  done
}
recording() { # units [VAR=value...]
  local units=$1
  shift
  usage_folder
  recorder &
  recorder_pid=$!
  sleep 0.3
  runner "$units" E2E_RECORD=true E2E_USAGE_DIR="$USAGE" "$@"
  kill "$recorder_pid" 2>/dev/null
  wait "$recorder_pid" 2>/dev/null
}
warnings() { grep -c '^::warning::' "$TMP/runner.log"; }
used() { jq -c "$2" "$TMP/out/$1" 2>/dev/null; }
calls() { grep -oE '^take [a-z.]+|restart backend|exec -T ministack|^seed [a-z0-9]+|^dart test|^patrol test|^npx playwright' "$LOG" | paste -sd, -; }
absent() { if [ ! -e "$2" ]; then ok "$1"; else bad "$1: $2 was written"; fi; }

# Not recording: nothing is asked for, set or written.
usage_folder
runner "[$ALPHA]" E2E_USAGE_DIR="$USAGE"
eq "normal run: no snapshot is asked for" "$(ls -A "$USAGE")" ""
has "normal run: Patrol gets no coverage folder or reporter" "$LOG" "web-env coverage=unset reporter=unset"
hasnt "normal run: nothing is preloaded" "$LOG" "usage/patrol.cjs"
hasnt "normal run: the stack's compose files only" "$LOG" "compose.usage"
eq "normal run: nothing recorded in the results" "$(cd "$TMP/out" && find . -name 'used-*' -o -name .raw -o -name .usage)" ""
once_apps wm
usage_folder
runner "[$ALPHA]" E2E_USAGE_DIR="$USAGE"
hasnt "normal run, served once: nothing is preloaded" "$LOG" "usage/patrol.cjs"
normal_npx=$(grep '^npx' "$LOG" | sed -E 's/ (video|timeout|base)=.*//')
has "normal run, served once: Patrol's usual reporters, no coverage folder" "$LOG" 'web-env coverage=unset reporter=["list","html"]'
once_apps

recording "[$ALPHA,$BETA,$GAMMA]" E2E_CACHES_JSON="$TMP/gamma.json"
eq "recording: exit 0" "$RC" 0
eq "recording: a leg that passed before runs too" "$(passed_now)" "journey.alpha suite.beta journey.gamma"
eq "recording: no warning" "$(warnings)" 0
has "recording: Patrol writes coverage into the leg's folder" "$LOG" \
  "web-env coverage=$TMP/out/.raw/journey.alpha reporter=[\"html\",\"json\"]"
has "recording: Patrol's time limit is doubled" "$TMP/runner.log" "limit 40 min"
has "recording: Patrol's coverage hook is preloaded" "$LOG" "usage/patrol.cjs\""
eq "recording: the first leg's snapshots, before the seeds and after the tests" "$(calls | cut -d, -f1-5)" \
  "take journey.alpha.boot,seed alpha,dart test,patrol test,take journey.alpha.leg"
has "recording: the boot snapshot follows the restart and the queue purge" <(calls) \
  "restart backend,exec -T ministack,take suite.beta.boot,seed b1,seed b2,patrol test,take suite.beta.leg"
eq "recording: the leg's snapshot is taken before after_cmd" \
  "$(grep -oE '^take suite.beta.leg|seed_beta.dart --off' "$LOG" | paste -sd, -)" "take suite.beta.leg,seed_beta.dart --off"
eq "recording: the backend's result" "$(used journey.alpha/used-backend.json .)" \
  "{\"sha\":\"$SHA\",\"leg\":\"journey.alpha\",\"passed\":true,\"complete\":true,\"boot\":{\"src/journey.alpha.boot.ts\":[\"f\"]},\"used\":{\"src/journey.alpha.leg.ts\":[\"f\"]}}"
eq "recording: the app's result" "$(used journey.alpha/used-app.json .)" \
  "{\"sha\":\"$SHA\",\"leg\":\"journey.alpha\",\"passed\":true,\"complete\":true,\"missing\":[],\"tests\":{\"opens home\":{\"$WM/lib/home.dart\":[1]}}}"
eq "recording: no raw coverage is left" "$(ls -A "$TMP/out/.raw")" ""

recording "[$ALPHA]" PATROL_FAIL=alpha_test
eq "recording, a red leg: exit 1" "$RC" 1
eq "recording, a red leg: not recorded as passed" "$(passed_now)" ""
eq "recording, a red leg: its results say so" \
  "$(used journey.alpha/used-backend.json .passed),$(used journey.alpha/used-app.json .passed)" "false,false"

usage_folder
runner "[$ALPHA]" E2E_RECORD=true E2E_USAGE_DIR="$USAGE" E2E_USAGE_WAIT_SECONDS=1
eq "a recorder that never answers: the leg still passes" "$RC:$(passed_now)" "0:journey.alpha"
has "a recorder that never answers: a warning" "$TMP/runner.log" \
  "::warning::journey.alpha: used-backend.json is missing: the backend recorder gave no boot snapshot"
eq "a recorder that never answers: one warning" "$(warnings)" 1
absent "a recorder that never answers: no backend file" "$TMP/out/journey.alpha/used-backend.json"
eq "a recorder that never answers: the app is still recorded" "$(used journey.alpha/used-app.json '.tests | length')" 1

ANSWER='{}'
recording "[$ALPHA]"
ANSWER=""
eq "an empty snapshot: the leg still passes" "$RC" 0
has "an empty snapshot: a warning" "$TMP/runner.log" "gave no boot snapshot"
absent "an empty snapshot: no backend file" "$TMP/out/journey.alpha/used-backend.json"

recording "[$ALPHA]" RESTARTS=1
eq "a backend that restarted during the leg: the leg still passes" "$RC" 0
has "a backend that restarted during the leg: a warning" "$TMP/runner.log" "the backend started again during the leg"
absent "a backend that restarted during the leg: no backend file" "$TMP/out/journey.alpha/used-backend.json"

recording "[$ALPHA]" NO_COVERAGE=1
eq "no app coverage: the leg still passes" "$RC" 0
has "no app coverage: a warning" "$TMP/runner.log" "::warning::journey.alpha: used-app.json is missing"
absent "no app coverage: no app file" "$TMP/out/journey.alpha/used-app.json"
eq "no app coverage: the backend is still recorded" "$(used journey.alpha/used-backend.json .passed)" true

recording "[$ALPHA]" NO_RESULTS=1
eq "no list of tests: the leg still passes" "$RC" 0
has "no list of tests: a warning" "$TMP/runner.log" "::warning::journey.alpha: used-app.json is incomplete"
eq "no list of tests: the app's result says it is not whole" \
  "$(used journey.alpha/used-app.json '[.complete, (.missing | length), (.tests | keys)]')" '[false,1,["t1"]]'

recording "[$ALPHA]" PATROL_MODE=profile
has "recording with profile set: said" "$TMP/runner.log" "Recording builds the app in debug, not profile."
has "recording with profile set: built in debug" "$LOG" "--debug --target patrol_test/journey/alpha_test.dart"
runner "[$ALPHA]" PATROL_MODE=profile
has "normal run with profile set: built in profile" "$LOG" "--profile --target patrol_test/journey/alpha_test.dart"
# The workflow saves no pass mark for a recording; in a called run record is null.
eq "recording: the workflow saves no pass mark" \
  "$(grep -A5 'name: Name the pass record' "$HERE/../workflows/web_e2e_journey.yml" | grep -c 'if: always() && inputs.record != true$')" 1

once_apps wm
recording "[$ALPHA,$BETA2]"
eq "recording, served once: exit 0" "$RC" 0
eq "recording, served once: the same Playwright command" \
  "$(grep '^npx' "$LOG" | sed -E 's/ (video|timeout|base)=.*//' | head -1)" "$(head -1 <<<"$normal_npx")"
has "recording, served once: coverage folder and results.json per leg" "$LOG" \
  "web-env coverage=$TMP/out/.raw/suite.beta reporter=[\"list\",\"html\",\"json\"]"
eq "recording, served once: the hook is preloaded into each Playwright run" \
  "$(grep -c '^preload .*usage/patrol.cjs"$' "$LOG")" 2
eq "recording, served once: both legs recorded" \
  "$(used journey.alpha/used-app.json '.tests | keys'),$(used suite.beta/used-backend.json '.used | keys')" \
  '["opens home"],["src/suite.beta.leg.ts"]'
once_apps

echo "usage: encrypted upload"
SEAL=$TMP/seal
mkdir -p "$SEAL/out/journey.alpha/playwright-report" "$SEAL/out/suite.beta" "$SEAL/out/.raw/journey.alpha" "$SEAL/two"
echo '{"used":{"src/secret.ts":["f"]}}' >"$SEAL/out/journey.alpha/used-backend.json"
echo '{"tests":{}}' >"$SEAL/out/journey.alpha/used-app.json"
echo '{"passed":true}' >"$SEAL/out/suite.beta/used-app.json"
echo steps >"$SEAL/out/journey.alpha/playwright-report/index.html"
echo raw >"$SEAL/out/.raw/journey.alpha/used-app.json"
for name in own other; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=test \
    -keyout "$SEAL/$name.key" -out "$SEAL/$name.crt" 2>/dev/null
done
# Every openssl here (macOS has LibreSSL, Homebrew and the runners OpenSSL),
# each sealing for each to open.
binaries=() versions=""
for bin in "$(command -v openssl)" /usr/bin/openssl /opt/homebrew/bin/openssl; do
  [ -x "$bin" ] || continue
  version=$("$bin" version)
  case "$versions" in *"<$version>"*) continue ;; esac
  versions="$versions<$version>"
  mkdir -p "$SEAL/bin${#binaries[@]}" && ln -sf "$bin" "$SEAL/bin${#binaries[@]}/openssl"
  binaries+=("$SEAL/bin${#binaries[@]}")
done
for i in "${!binaries[@]}"; do
  PATH="${binaries[$i]}:$PATH" bash "$HERE/usage/seal.sh" "$SEAL/out" "$SEAL/$i.cms" "$SEAL/own.crt" >"$SEAL/seal.log" 2>&1
  eq "seal $i: exit 0 and says what it did" "$?:$(cat "$SEAL/seal.log")" "0:Encrypted 3 result files."
  hasnt "seal $i: the pack is not readable" "$SEAL/$i.cms" "secret.ts"
  for j in "${!binaries[@]}"; do
    mkdir -p "$SEAL/down-$i-$j/e2e-usage-1-1" && cp "$SEAL/$i.cms" "$SEAL/down-$i-$j/e2e-usage-1-1/usage.tar.gz.cms"
    PATH="${binaries[$j]}:$PATH" E2E_USAGE_KEY="$SEAL/own.key" \
      bash "$HERE/usage/open.sh" "$SEAL/down-$i-$j" "$SEAL/open-$i-$j" >"$SEAL/open.log" 2>&1
    eq "round trip, sealed by $i, opened by $j: exit 0" "$?" 0
    eq "round trip, sealed by $i, opened by $j: the lists only" \
      "$(cd "$SEAL/open-$i-$j" && find . -type f | sort | paste -sd, -)" \
      "./journey.alpha/used-app.json,./journey.alpha/used-backend.json,./suite.beta/used-app.json"
    eq "round trip, sealed by $i, opened by $j: unchanged" \
      "$(cat "$SEAL/open-$i-$j/journey.alpha/used-backend.json")" '{"used":{"src/secret.ts":["f"]}}'
  done
done
# A re-run's artifact replaces the first attempt's lists.
echo '{"passed":false}' >"$SEAL/two/first"
for attempt in 2 10; do
  mkdir -p "$SEAL/again/suite.beta" "$SEAL/two/all/e2e-usage-1-$attempt"
  echo "{\"attempt\":$attempt}" >"$SEAL/again/suite.beta/used-app.json"
  bash "$HERE/usage/seal.sh" "$SEAL/again" "$SEAL/two/all/e2e-usage-1-$attempt/usage.tar.gz.cms" "$SEAL/own.crt" >/dev/null
done
E2E_USAGE_KEY="$SEAL/own.key" bash "$HERE/usage/open.sh" "$SEAL/two/all" "$SEAL/two/out" >/dev/null 2>&1
eq "open: the later attempt wins" "$(cat "$SEAL/two/out/suite.beta/used-app.json")" '{"attempt":10}'
E2E_USAGE_KEY="$SEAL/other.key" bash "$HERE/usage/open.sh" "$SEAL/two/all" "$SEAL/two/wrong" >"$SEAL/open.log" 2>&1
eq "open with another key: exit 1" "$?" 1
has "open with another key: says which file" "$SEAL/open.log" "cannot open $SEAL/two/all/e2e-usage-1-2/usage.tar.gz.cms"

echo old >"$SEAL/stale.cms"
bash "$HERE/usage/seal.sh" "$SEAL/out" "$SEAL/stale.cms" "$SEAL/no.crt" >"$SEAL/seal.log" 2>&1
eq "no certificate: exit 0 and one warning" "$?:$(cat "$SEAL/seal.log")" \
  "0:::warning::nothing recorded is uploaded: the certificate is missing"
absent "no certificate: nothing to upload" "$SEAL/stale.cms"
echo "not a certificate" >"$SEAL/bad.crt"
bash "$HERE/usage/seal.sh" "$SEAL/out" "$SEAL/bad.cms" "$SEAL/bad.crt" >"$SEAL/seal.log" 2>&1
eq "encryption fails: exit 0" "$?" 0
has "encryption fails: a warning" "$SEAL/seal.log" "::warning::nothing recorded is uploaded: encryption failed"
absent "encryption fails: nothing to upload" "$SEAL/bad.cms"
bash "$HERE/usage/seal.sh" "$SEAL/binaries-none" "$SEAL/none.cms" "$SEAL/own.crt" >"$SEAL/seal.log" 2>&1
eq "nothing recorded: one warning" "$(cat "$SEAL/seal.log")" \
  "::warning::nothing recorded is uploaded: no leg has a used-*.json"
absent "nothing recorded: nothing to upload" "$SEAL/none.cms"

eq "the repo's certificate is one" \
  "$(openssl x509 -in "$HERE/usage/recording.crt" -noout -subject 2>/dev/null | grep -c 'e2e-usage')" 1
eq "no private key in the repo" "$(grep -rl 'PRIVATE KEY-----' "$HERE/usage")" ""

# The workflow: the repo is public, so only the encrypted pack is uploaded.
WORKFLOW=$HERE/../workflows/web_e2e_journey.yml
step() { awk -v name="- name: $1" 'index($0, name) { on = 1; print; next } on && /^ *- name:/ { exit } on' "$WORKFLOW"; }
eq "workflow: the recording's upload names only the encrypted pack" \
  "$(step 'Upload what each leg used' | grep -E '^ *path:' | sed 's/^ *//')" "path: e2e-out/usage.tar.gz.cms"
eq "workflow: the pack is sealed by seal.sh" \
  "$(step 'Encrypt what each leg used' | grep -c 'usage/seal.sh" e2e-out e2e-out/usage.tar.gz.cms$')" 1
eq "workflow: no upload or cache names a plain list" "$(grep -E '^ *(path: )?e2e-out/.*used' "$WORKFLOW" | grep -vc 'usage.tar.gz.cms')" 0
eq "workflow: a recording does not upload the Playwright report" \
  "$(step 'Upload the reports' | grep -F 'playwright-report' | sed 's/^ *//')" \
  "\${{ inputs.record != true && 'e2e-out/*/playwright-report' || '' }}"

echo
echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
