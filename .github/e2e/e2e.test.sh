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
    exec sleep 30 # like a real seed: the Dart VM does not exit
    ;;
  test) exit "${GATE_RC:-0}" ;;
esac
EOF
cat >"$BIN/patrol" <<'EOF'
#!/usr/bin/env bash
echo "patrol $* @${PWD##*/apps/}" >>"$CALLS"
target=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target) target=$2; shift ;;
    --web-report-dir) mkdir -p "$2" && echo report >"$2/index.html"; shift ;;
  esac
  shift
done
if [ -n "${PATROL_SLEEP:-}" ]; then sleep "$PATROL_SLEEP"; fi
case "$target" in *"${PATROL_FAIL:-no-such-target}"*) exit 1 ;; esac
exit 0
EOF
# shellcheck disable=SC2016 # the stubs expand these when they run
printf '#!/usr/bin/env bash\necho "flutter $* @${PWD##*/apps/}" >>"$CALLS"\n' >"$BIN/flutter"
# shellcheck disable=SC2016 # the stubs expand these when they run
printf '#!/usr/bin/env bash\necho "docker $*" >>"$CALLS"\n' >"$BIN/docker"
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
  rm -rf "$TMP/out" "$LOG"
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

printf '{"actions_caches":[{"key":"e2e-ok-%s-%s-9-1-1-journey.gamma"}]}' "$SHA" "$CFG" >"$TMP/gamma.json"
runner "[$ALPHA,$BETA,$GAMMA]" E2E_CACHES_JSON="$TMP/gamma.json"
eq "all green: exit 0" "$RC" 0
eq "all green: passed.txt names the units run now" "$(passed_now)" "journey.alpha suite.beta"
has "a unit that passed before is skipped" "$TMP/out/summary.md" "| journey.gamma | passed before | - |"
hasnt "a skipped unit runs no seed" "$LOG" "seed_gamma"
eq "backend restarted once: before the 2nd mock unit only" "$(grep -c 'restart backend mock-server' "$LOG")" 1
has "restart uses the stack's compose files" "$LOG" "docker compose -f compose.yml -f compose.mock.yml -p e2e-1 restart backend mock-server"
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
eq "two apps: each set up once" "$(grep -c '^flutter pub get' "$LOG")" 2
has "wondermake runs in its own app dir" "$LOG" "@wondermake_web"
eq "wondermake's base href rewritten" "$(cat "$WW/$MK/web/index.html")" '<base href="/">'

mk 200 backend+web null | sed 's/^/{"workflow_runs":[/; s/$/]}/' >"$TMP/runs.json"
runner "[$ALPHA,$BETA]" DEPLOY_APPS="backend web"
eq "replaced before the start: exit 1" "$RC" 1
hasnt "replaced before the start: no Patrol run" "$LOG" "patrol test"
has "replaced before the start: units not run" "$TMP/out/summary.md" "| journey.alpha | not run: replaced | - |"
eq "replaced: nothing recorded" "$(passed_now)" ""
has "replaced: the newer run is named" "$TMP/runner.log" "200 Deploy_-_main_-_backend+web u200"

echo '{"workflow_runs":[]}' >"$TMP/runs.json"
(sleep 3 && mk 200 backend+web null | sed 's/^/{"workflow_runs":[/; s/$/]}/' >"$TMP/runs.json.new" &&
  mv "$TMP/runs.json.new" "$TMP/runs.json") &
started=$(date +%s)
runner "[$ALPHA,$BETA]" DEPLOY_APPS="backend web" E2E_WATCH_SECONDS=1 PATROL_SLEEP=20
took=$(($(date +%s) - started))
eq "replaced while running: exit 1" "$RC" 1
if [ "$took" -lt 15 ]; then ok "replaced while running: the running Patrol run is stopped (${took}s)"; else
  bad "replaced while running: took ${took}s, Patrol was not stopped"
fi
has "replaced while running: the running unit is marked" "$TMP/out/summary.md" "| journey.alpha | stopped: replaced |"
has "replaced while running: the rest do not run" "$TMP/out/summary.md" "| suite.beta | not run: replaced | - |"
eq "replaced while running: nothing recorded" "$(passed_now)" ""

echo
echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
