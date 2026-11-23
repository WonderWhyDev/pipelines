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
#   3. Run its seeds, each until it prints its marker. Each seed first deletes
#      what its own leg made before, so the legs share the database without a
#      wipe and without test changes.
#   4. Run its gate (a functional-test folder of Dart tests), if it has one.
#   5. Run its Patrol tests: one Patrol run, one compile.
#   6. Run its after_cmd, pass or fail. driver_onboarding switches its tenant
#      setting off there; while it is on, the next legs' seeds cannot add
#      drivers.
# A red unit does not stop the next one.
#
# In a Deploy run (DEPLOY_APPS set), a newer Deploy run of the same apps
# replaces this one (replaced.sh). It is asked before the first unit and then
# every minute; when it answers, the running Patrol run is killed and the rest
# of the units do not run.
#
# Env (web_e2e_journey.yml sets it):
#   UNITS                        JSON list of the runner's units (e2e_pack)
#   OUT                          absolute dir for reports, passed.txt, summary.md
#   E2E_DIR                      the dir of this script
#   SHA CFG                      commit and config hash of the pass records
#   RUN_ID DEPLOY_APPS           for the newest-Deploy check; empty = no check
#   PATROL_MODE                  debug or profile
#   COMPOSE_FILES PROJECT WEB_PORT   the docker stack
#   ND_RUN MK_RUN TR_RUN TB_RUN TP_RUN LV_RUN DO_RUN CT_RUN MH_RUN E2E_RUN TZ
#                                run ids and timezone the seeds and tests share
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

ROOT=$PWD
mkdir -p "$OUT"
: >"$OUT/passed.txt"
STOP=$OUT/.replaced
PGID_FILE=$OUT/.pgid
ROWS=$OUT/.rows
rm -f "$STOP"
: >"$PGID_FILE"
: >"$ROWS"

export BACKEND_URL="http://localhost:$WEB_PORT/api"
export KRATOS_ADMIN_URL="http://localhost:$WEB_PORT/auth/api/admin"
export KRATOS_PUBLIC_URL="http://localhost:$WEB_PORT/auth/api/public"
export DB_HOST=localhost
export PATROL_ANALYTICS_ENABLED=false

# Every run id goes to every unit's Patrol run: each leg reads only its own.
DEFINES=()
for v in ND_RUN MK_RUN TR_RUN TB_RUN TP_RUN LV_RUN DO_RUN CT_RUN MH_RUN E2E_RUN; do
  eval "val=\${$v:-}"
  # shellcheck disable=SC2154 # val is set by the eval above
  [ -z "$val" ] || DEFINES+=("--dart-define=$v=$val")
done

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
  kill "$pid" 2>/dev/null
  pkill -f 'tool/seed_' 2>/dev/null || true
  grep -qF -- "$marker" "$log"
}

restart_backend() {
  # shellcheck disable=SC2086 # COMPOSE_FILES is a list of -f flags
  docker compose $COMPOSE_FILES -p "$PROJECT" restart backend mock-server &&
    (cd "$ROOT/functional-test" && ./bin/wait-for-backend.sh)
}

gate_run() { # id gate
  local id=$1 gate=$2 rc
  # shellcheck disable=SC2086 # gate may name more than one test path
  (cd "$ROOT/functional-test" && dart test --file-reporter=json:testReports/results.json $gate)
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

# --web-results-dir and --web-report-dir must be absolute: Patrol hands them to
# Playwright, which resolves a relative path against its own config dir.
# --lang=en-US: headless chromium otherwise gives Flutter a malformed
# navigator.languages and the engine throws before any test runs.
patrol_run() { # id app_dir targets video web_timeout timezone extra_args
  local id=$1 dir=$2 targets=$3 video=$4 timeout_ms=$5 tz=$6 extra=$7
  local -a extra_args=()
  # shellcheck disable=SC2206 # extra_args is a flat list of flags from the legs file
  [ -z "$extra" ] || extra_args=($extra)
  (cd "$ROOT/$dir" && in_group patrol test -d chrome \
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
    --web-browser-args '["--no-sandbox","--enable-unsafe-swiftshader","--lang=en-US","--accept-lang=en-US"]' \
    --verbose)
}

field() { jq -r --arg k "$2" '.[$k] // ""' <<<"$1"; }

passed_before=" $(bash "$E2E_DIR/passed_units.sh" "$SHA" "$CFG" || true) "

watch_pid=""
check_replaced || true
if [ -n "$DEPLOY_APPS" ] && ! replaced; then
  (
    while sleep "$WATCH_SECONDS"; do
      if check_replaced; then
        echo "::warning::A newer Deploy run replaced this one: $(cat "$STOP"). Stopping this runner."
        pg=$(cat "$PGID_FILE" 2>/dev/null)
        if [ -n "$pg" ]; then
          kill -TERM -- "-$pg" 2>/dev/null || kill -TERM "$pg" 2>/dev/null
        fi
        exit 0
      fi
    done
  ) &
  watch_pid=$!
  trap 'kill "$watch_pid" 2>/dev/null' EXIT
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

  if [ "$(field "$u" mock)" = true ] && [ "$ran" -gt 0 ]; then
    echo "::group::$id: restart backend and mock-server"
    restart_backend || { result=failed reason="backend restart"; }
    echo "::endgroup::"
  fi
  ran=$((ran + 1))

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
    echo "::group::$id: Patrol tests ($(field "$u" targets))"
    patrol_run "$id" "$(field "$u" app_dir)" "$(field "$u" targets)" "$(field "$u" video)" \
      "$(field "$u" web_timeout)" "$(field "$u" timezone)" "$(field "$u" extra_args)" ||
      result=failed reason="Patrol tests"
    echo "::endgroup::"
  fi

  after=$(field "$u" after_cmd)
  if [ -n "$after" ]; then
    echo "::group::$id: after ($after)"
    if ! (cd "$ROOT/functional-test" && timeout 300 bash -c "$after"); then
      [ "$result" = failed ] || result=failed reason="after_cmd '$after'"
    fi
    echo "::endgroup::"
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
