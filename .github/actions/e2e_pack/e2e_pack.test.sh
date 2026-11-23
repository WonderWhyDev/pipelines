#!/usr/bin/env bash
# Tests for e2e_pack.sh: picked journeys + suite legs + minutes -> runner bins.
#
#   bash .github/actions/e2e_pack/e2e_pack.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/e2e_pack.sh"
PASS=0
FAIL=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
# check "<desc>" "<want>" "<got>"
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi; }

# pack <journeys> <suites> <units_json> [passed] [box] [cap]: the bins JSON, or ERR
pack() {
  printf '%s\n' "$3" >"$TMP/units.json"
  local out
  out=$(bash "$SCRIPT" "$1" "$2" "$TMP/units.json" "${4:-}" "${5:-[]}" "${6:-16.5}" 2>"$TMP/err") || {
    echo ERR
    return
  }
  printf '%s\n' "$out" | sed -n 's/^bins=//p'
}
# bins <...same args>: one line per bin, "<bin> <names>", or ERR
bins() {
  local out
  out=$(pack "$@")
  if [ "$out" = ERR ]; then echo ERR; else printf '%s\n' "$out" | jq -r '.[] | "\(.bin) \(.names)"'; fi
}

J='[
  {"name":"a","target":"t/a_test.dart","seed_cmd":"dart run tool/seed_a.dart","seed_marker":"seed-a] done","needs_mock":true,"video":"on","gate":"test/mock/","report_name":"r","about":"x"},
  {"name":"b","target":"t/b_test.dart","seed_cmd":"dart run tool/seed_b.dart","seed_marker":"seed-b] done","needs_mock":true},
  {"name":"c","target":"t/c_test.dart","seed_cmd":"dart run tool/seed_c.dart","seed_marker":"seed-c] done","needs_mock":false},
  {"name":"d","target":"t/d_test.dart","seed_cmd":"dart run tool/seed_d.dart","seed_marker":"seed-d] done","needs_mock":false},
  {"name":"e","target":"t/e_test.dart","seed_cmd":"dart run tool/seed_e.dart","seed_marker":"seed-e] done","needs_mock":false}
]'
S='[
  {"leg":"s1","mock":false,"timezone":"","suites":"x y","seeds":"x=tool/seed_x.dart y=tool/seed_y.dart","targets":"patrol_test/suites/x_test.dart,patrol_test/suites/y_test.dart"},
  {"leg":"s2","mock":true,"timezone":"Asia/Dubai","suites":"z","seeds":"z=tool/seed_z.dart","targets":"patrol_test/suites/z_test.dart"}
]'
NOJ='[{"name":"none"}]'
NOS='[{"leg":"none"}]'
U='{"journey.a":{"minutes":10},"journey.b":{"minutes":8},"journey.c":{"minutes":9},"journey.d":{"minutes":9,"first":true},"journey.e":{"minutes":3,"first":true},"suite.s1":{"minutes":4},"suite.s2":{"minutes":2}}'

echo "packing"
out=$(pack "$J" "$S" "$U")
ids=$(printf '%s\n' "$out" | jq -r '[.[].units[].id] | sort | join(" ")')
check "every unit packed, none lost" "journey.a journey.b journey.c journey.d journey.e suite.s1 suite.s2" "$ids"
dups=$(printf '%s\n' "$out" | jq -r '[.[].units[].id] | length - (unique | length)')
check "no unit in two bins" "0" "$dups"
over=$(printf '%s\n' "$out" | jq -r '[.[] | select(.minutes > 16.5 and (.units | length) > 1)] | length')
check "cap respected" "0" "$over"
sums=$(printf '%s\n' "$out" | jq -r 'all(.[]; .minutes == ([.units[].minutes] | add))')
check "bin minutes is the sum of its units" "true" "$sums"
check "bins numbered 1..N as strings" '["1","2","3","4"]' "$(printf '%s\n' "$out" | jq -c 'map(.bin)')"
mix=$(printf '%s\n' "$out" | jq -r '[.[] | select(.units | map(.mock) | unique | length > 1)] | length')
check "mock and non-mock never in one bin" "0" "$mix"
mockflag=$(printf '%s\n' "$out" | jq -r 'all(.[]; .mock == (.units[0].mock))')
check "bin mock flag matches its units" "true" "$mockflag"
check "non-mock bins come before mock bins" "false false true true" "$(printf '%s\n' "$out" | jq -r '[.[].mock] | join(" ")')"

echo "layout"
# non-mock: d 9 (first), c 9, e 3 (first), s1 4. FFD: c9 d9 -> bin 1 is c, d? d first, c next: 18 > 16.5, so
# c -> bin1, d -> bin2 (9+9 > cap), s1 -> bin1 (13), e (first) -> bin1 has no first: 16 <= 16.5
check "first-fit decreasing, first unit leads its bin" "1 journey.e journey.c suite.s1
2 journey.d
3 journey.a suite.s2
4 journey.b" "$(bins "$J" "$S" "$U")"
fb=$(pack "$J" "$S" "$U" | jq -r 'all(.[]; ([.units[] | select(.first)] | length) <= 1 and (.units | map(.first) | index(true) // 0) == 0)')
check "at most one first unit per bin, and it runs first" "true" "$fb"
two='{"journey.c":{"minutes":2,"first":true},"journey.d":{"minutes":2,"first":true},"journey.e":{"minutes":2}}'
check "two first units never share a bin" "1 journey.c journey.e
2 journey.d" "$(bins "$J" "$NOS" "$two" "journey.a journey.b")"
check "rest sorted by minutes desc, then id" "1 journey.d journey.e journey.c" "$(bins "$J" "$NOS" '{"journey.c":{"minutes":1},"journey.d":{"minutes":2},"journey.e":{"minutes":2}}' "journey.a journey.b")"
check "a unit bigger than the cap gets its own bin" "1 journey.c
2 journey.d journey.e" "$(bins "$J" "$NOS" '{"journey.c":{"minutes":30},"journey.d":{"minutes":3},"journey.e":{"minutes":3}}' "journey.a journey.b")"
check "a bigger-than-cap bin takes nothing else" "1 journey.c
2 journey.d" "$(bins "$J" "$NOS" '{"journey.c":{"minutes":30},"journey.d":{"minutes":3}}' "journey.a journey.b journey.e")"
check "a bin may fill up to exactly the cap" "1 journey.d journey.c" "$(bins "$J" "$NOS" '{"journey.c":{"minutes":8},"journey.d":{"minutes":8.5}}' "journey.a journey.b journey.e")"
check "ties on minutes break by id" "1 journey.c
2 journey.d
3 journey.e" "$(bins "$J" "$NOS" '{"journey.c":{"minutes":10},"journey.d":{"minutes":10},"journey.e":{"minutes":10}}' "journey.a journey.b")"
check "cap is an argument" "1 journey.c journey.d journey.e" "$(bins "$J" "$NOS" '{}' "journey.a journey.b" "[]" 15)"
check "a smaller cap makes more bins" "1 journey.c
2 journey.d
3 journey.e" "$(bins "$J" "$NOS" '{}' "journey.a journey.b" "[]" 9)"

echo "alone"
al='{"journey.c":{"minutes":2,"alone":true},"journey.d":{"minutes":2},"journey.e":{"minutes":2}}'
check "alone unit gets its own bin, others fill around it" "1 journey.c
2 journey.d journey.e" "$(bins "$J" "$NOS" "$al" "journey.a journey.b")"
al2='{"journey.c":{"minutes":2,"alone":true},"journey.d":{"minutes":2,"alone":true}}'
check "two alone units, two bins" "1 journey.c
2 journey.d" "$(bins "$J" "$NOS" "$al2" "journey.a journey.b journey.e")"

echo "passed"
check "passed units are dropped, the rest packed" "1 journey.e journey.c suite.s1" "$(bins "$J" "$S" "$U" "journey.a journey.b  journey.d suite.s2")"
got=$(pack "$J" "$S" "$U" "journey.a journey.b  journey.d suite.s2" | jq -r '[.[].units[].id] | sort | join(" ")')
check "passed units are dropped (ids left)" "journey.c journey.e suite.s1" "$got"
check "passed ids that are not picked are fine" "journey.c journey.d journey.e" "$(pack "$J" "$NOS" "$U" "journey.a journey.b suite.nope" | jq -r '[.[].units[].id] | sort | join(" ")')"
out=$(bash "$SCRIPT" "$J" "$S" "$TMP/units.json" "journey.a journey.b journey.c journey.d journey.e suite.s1 suite.s2" 2>/dev/null)
check "everything passed: dummy none, has_bins=false" 'bins=[{"bin":"none"}]
has_bins=false' "$out"

echo "box"
bx=$(pack "$J" "$S" "$U" "" '["c","s1","a"]')
check "box units never share a bin with non-box" "0" "$(printf '%s\n' "$bx" | jq -r '[.[] | select(.units | map(.box) | unique | length > 1)] | length')"
check "box flag follows the leg name (journey name and suite leg)" "journey.a journey.c suite.s1" "$(printf '%s\n' "$bx" | jq -r '[.[].units[] | select(.box) | .id] | sort | join(" ")')"
check "box bins come after non-box bins" "false false false true true" "$(printf '%s\n' "$bx" | jq -r '[.[].box] | join(" ")')"
bx2=$(pack "$J" "$S" "$U" "" '["c","s1","a"]' | jq -r 'map("\(.bin):\(.box):\(.mock)") | join(" ")')
check "group order: box=false before true, then mock=false before true" "1:false:false 2:false:false 3:false:true 4:true:false 5:true:true" "$bx2"
check "all units on the box: all bins box" "true" "$(pack "$J" "$S" "$U" "" '["a","b","c","d","e","s1","s2"]' | jq -r 'all(.[]; .box)')"

echo "defaults for an id missing from the units file"
d=$(pack "$J" "$NOS" '{}' "journey.a journey.b journey.c journey.d" | jq -c '.[0].units[0] | {minutes, first}')
check "minutes 5, first false" '{"minutes":5,"first":false}' "$d"
check "three default units share a bin" "1 journey.c journey.d journey.e" "$(bins "$J" "$NOS" '{}' "journey.a journey.b")"
check "four default units: two bins" "1 journey.c journey.d journey.e
2 suite.s1" "$(bins "$J" "$S" '{}' "journey.a journey.b suite.s2")"
extra=$(bins "$J" "$NOS" '{"journey.zzz":{"minutes":99},"suite.gone":{"first":true}}' "journey.a journey.b journey.d journey.e")
check "ids in the units file that are not picked are ignored" "1 journey.c" "$extra"
check "alone defaults to false" "1 journey.c journey.d journey.e" "$(bins "$J" "$NOS" '{}' "journey.a journey.b")"

echo "dummy none inputs"
out=$(bash "$SCRIPT" "$NOJ" "$NOS" "$TMP/units.json" 2>/dev/null)
check "none + none: dummy bin, has_bins=false" 'bins=[{"bin":"none"}]
has_bins=false' "$out"
check "none journeys, real suites" "1 suite.s1
2 suite.s2" "$(bins "$NOJ" "$S" '{}')"
check "real journeys, none suites" "1 journey.c journey.d journey.e" "$(bins "$J" "$NOS" '{}' "journey.a journey.b")"
out=$(bash "$SCRIPT" "$NOJ" "$S" "$TMP/units.json" 2>/dev/null)
case "$out" in *'has_bins=true'*) ok "has_bins=true when units are left" ;; *) bad "has_bins: $out" ;; esac

echo "deterministic"
r1=$(bash "$SCRIPT" "$J" "$S" "$TMP/units.json" "" '["c"]')
r2=$(bash "$SCRIPT" "$J" "$S" "$TMP/units.json" "" '["c"]')
check "two runs, same bytes" "$r1" "$r2"
rev=$(printf '%s\n' "$J" | jq -c 'reverse')
r3=$(bash "$SCRIPT" "$rev" "$S" "$TMP/units.json" "" '["c"]')
check "input order does not change the bins" "$r1" "$r3"

echo "normalized fields"
GJ='[{"name":"adv","target":"patrol_test/journey/adv_test.dart","seed_cmd":"dart run tool/seed_journey.dart","seed_marker":"seed-journey] done","needs_mock":true,"video":"on","gate":"test/mock/","after_cmd":"dart run tool/check.dart","after_marker":"checked","app_dir":"flutter/apps/wondermake_web","base_href":"/make/","extra_args":"--foo","report_name":"zz","about":"zz"}]'
u=$(pack "$GJ" "$NOS" '{"journey.adv":{"minutes":7.5,"first":true}}' | jq -c '.[0].units[0]')
want='{"id":"journey.adv","name":"adv","kind":"journey","mock":true,"box":false,"minutes":7.5,"first":true,"app_dir":"flutter/apps/wondermake_web","base_href":"/make/","targets":"patrol_test/journey/adv_test.dart","seeds":[{"cmd":"dart run tool/seed_journey.dart","marker":"seed-journey] done"}],"gate":"test/mock/","after_cmd":"dart run tool/check.dart","after_marker":"checked","video":"on","web_timeout":"1200000","timezone":"","extra_args":"--foo"}'
check "journey with gate, after_cmd, after_marker, app_dir, base_href, extra_args" "$want" "$u"
MJ='[{"name":"plain","target":"t.dart","seed_cmd":"dart run tool/seed_p.dart","seed_marker":"seed-p] done","needs_mock":false}]'
u=$(pack "$MJ" "$NOS" '{}' | jq -c '.[0].units[0]')
want='{"id":"journey.plain","name":"plain","kind":"journey","mock":false,"box":false,"minutes":5,"first":false,"app_dir":"flutter/apps/wondermove_web","base_href":"/new/","targets":"t.dart","seeds":[{"cmd":"dart run tool/seed_p.dart","marker":"seed-p] done"}],"gate":"","after_cmd":"","after_marker":"","video":"on","web_timeout":"1200000","timezone":"","extra_args":""}'
check "journey defaults" "$want" "$u"
u=$(pack "$NOJ" "$S" '{"suite.s2":{"minutes":6}}' | jq -c '.[] | .units[] | select(.id == "suite.s2")')
want='{"id":"suite.s2","name":"s2","kind":"suite","mock":true,"box":false,"minutes":6,"first":false,"app_dir":"flutter/apps/wondermove_web","base_href":"/new/","targets":"patrol_test/suites/z_test.dart","seeds":[{"cmd":"dart run tool/seed_z.dart","marker":"seed-z] done"}],"gate":"","after_cmd":"","after_marker":"","video":"retain-on-failure","web_timeout":"900000","timezone":"Asia/Dubai","extra_args":""}'
check "suite: one seed, timezone" "$want" "$u"
u=$(pack "$NOJ" "$S" '{}' | jq -c '.[] | .units[] | select(.id == "suite.s1") | {seeds, targets, timezone, mock}')
check "suite: seeds parsed to cmd/marker in the given order" '{"seeds":[{"cmd":"dart run tool/seed_x.dart","marker":"seed-x] done"},{"cmd":"dart run tool/seed_y.dart","marker":"seed-y] done"}],"targets":"patrol_test/suites/x_test.dart,patrol_test/suites/y_test.dart","timezone":"","mock":false}' "$u"
check "bin object keys" '["bin","mock","box","minutes","names","units"]' "$(pack "$MJ" "$NOS" '{}' | jq -c '.[0] | keys_unsorted')"
check "bin minutes rounded to 1 decimal" "[0.3]" "$(pack "$J" "$NOS" '{"journey.c":{"minutes":0.1},"journey.d":{"minutes":0.2}}' "journey.a journey.b journey.e" | jq -c 'map(.minutes)')"

echo "the real journeys file"
real=$(jq -c '.' "$HERE/../../legs/web_journeys.json")
n=$(printf '%s\n' "$real" | jq length)
out=$(pack "$real" "$NOS" '{}')
check "all $n real journeys packed" "$n" "$(printf '%s\n' "$out" | jq '[.[].units[]] | length')"

echo "errors"
ERRS=(
  'not an object|[1,2]'
  'a string|"x"'
  'entry not an object|{"journey.c":5}'
  'unknown field|{"journey.c":{"mins":3}}'
  'minutes zero|{"journey.c":{"minutes":0}}'
  'minutes negative|{"journey.c":{"minutes":-1}}'
  'minutes a string|{"journey.c":{"minutes":"3"}}'
  'first a string|{"journey.c":{"first":"yes"}}'
  'alone a number|{"journey.c":{"alone":1}}'
)
for e in "${ERRS[@]}"; do
  desc=${e%%|*}
  json=${e#*|}
  check "units file $desc: error" ERR "$(pack "$J" "$NOS" "$json")"
done
check "unknown field message names the id" "yes" "$(pack "$J" "$NOS" '{"journey.c":{"mins":3}}' >/dev/null; grep -q 'journey.c' "$TMP/err" && echo yes || echo no)"
check "empty units file: error" ERR "$(: >"$TMP/units.json"; bash "$SCRIPT" "$J" "$NOS" "$TMP/units.json" >/dev/null 2>&1 && echo ok || echo ERR)"
check "units file not JSON: error" ERR "$(echo '{oops' >"$TMP/units.json"; bash "$SCRIPT" "$J" "$NOS" "$TMP/units.json" >/dev/null 2>&1 && echo ok || echo ERR)"
check "units file missing: error" ERR "$(bash "$SCRIPT" "$J" "$NOS" "$TMP/nope.json" >/dev/null 2>&1 && echo ok || echo ERR)"
check "journeys not JSON: error" ERR "$(pack '[{' "$NOS" '{}')"
check "suites not JSON: error" ERR "$(pack "$NOJ" 'oops' '{}')"
check "journeys not a list: error" ERR "$(pack '{"name":"a"}' "$NOS" '{}')"
check "box_legs not a list of names: error" ERR "$(pack "$J" "$NOS" '{}' "" '[1]')"
check "box_legs not JSON: error" ERR "$(pack "$J" "$NOS" '{}' "" 'c')"
check "cap not a number: error" ERR "$(pack "$J" "$NOS" '{}' "" '[]' 'big')"
check "cap zero: error" ERR "$(pack "$J" "$NOS" '{}' "" '[]' 0)"
check "journey missing seed_cmd: error" ERR "$(pack '[{"name":"a","target":"t","seed_marker":"m"}]' "$NOS" '{}')"
dj=$(printf '%s\n' "$J" | jq -c '. + [.[0]]')
check "duplicate journey ids: error" ERR "$(pack "$dj" "$NOS" '{}')"
ds=$(printf '%s\n' "$S" | jq -c '. + [.[0]]')
check "duplicate suite ids: error" ERR "$(pack "$NOJ" "$ds" '{}')"
check "bad seed pair: error" ERR "$(pack "$NOJ" '[{"leg":"q","mock":false,"timezone":"","suites":"x","seeds":"x-tool/seed_x.dart","targets":"t"}]' '{}')"
check "missing args: error" ERR "$(bash "$SCRIPT" "$J" >/dev/null 2>&1 && echo ok || echo ERR)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
