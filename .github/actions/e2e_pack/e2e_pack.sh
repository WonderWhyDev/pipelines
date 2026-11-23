#!/usr/bin/env bash
# Pack web E2E legs into bins: one bin = one runner = one docker stack, its
# units run one after another.
#
#   bash e2e_pack.sh <journeys_json> <suites_json> <units_file> [passed] [box_legs_json] [cap_minutes]
#
# journeys_json  the "legs=" list pick_legs.sh prints for .github/legs/web_journeys.json.
#                Used fields: name, target, seed_cmd, seed_marker, needs_mock, and
#                optional video, gate, app_dir, base_href, extra_args, after_cmd,
#                after_marker.
#                The dummy [{"name":"none"}] means no journeys.
# suites_json    the "legs=" list e2e_suites.sh prints for web (leg, mock,
#                timezone, suites, seeds, targets). The dummy [{"leg":"none"}]
#                means no suites.
# units_file     a JSON object keyed by unit id (journey.<name>, suite.<leg>):
#                {"journey.x": {"minutes": 16.4, "first": true, "alone": false}}
#                minutes: number > 0 (default 5). first: this unit runs first in
#                its bin, one per bin (default false). alone: its own bin
#                (default false). Any other field is an error. Ids that are not
#                picked this run are ignored.
# passed         space-separated unit ids that already passed on this commit; dropped.
# box_legs_json  JSON list of leg names (journey names, suite legs) that must run
#                on the self-hosted box. Default [].
# cap_minutes    target sum of unit minutes per bin. Default 16.5.
#
# Rules:
#   - a bin never mixes mock with non-mock, nor box with non-box
#   - an "alone" unit gets a bin to itself
#   - a bin holds at most one "first" unit, and it runs first
#   - otherwise first-fit decreasing by minutes (ties by id): a unit joins the
#     first bin whose sum stays <= cap; a unit bigger than the cap gets its own
#   - inside a bin: the first unit, then minutes descending, then id
#   - bins are numbered "1".."N": box=false before true, then mock=false before
#     true, then in creation order
#
# Prints two GITHUB_OUTPUT lines:
#   bins=<compact JSON list>; each bin is
#        {"bin","mock","box","minutes","names","units":[...]}, names = unit ids in
#        run order. One dummy [{"bin":"none"}] when no unit is left, so a
#        matrix built from it is never empty
#   has_bins=true|false
set -euo pipefail

usage='usage: e2e_pack.sh <journeys_json> <suites_json> <units_file> [passed] [box_legs_json] [cap_minutes]'
journeys=${1:?$usage}
suites=${2:?$usage}
units_file=${3:?$usage}
passed=${4:-}
box_legs=${5:-[]}
cap=${6:-16.5}
[ -n "$box_legs" ] || box_legs='[]'
[ -n "$cap" ] || cap=16.5

if [ ! -f "$units_file" ]; then
  echo "e2e_pack: units file $units_file not found" >&2
  exit 1
fi

jq -nr \
  --argjson journeys "$journeys" \
  --argjson suites "$suites" \
  --argjson box "$box_legs" \
  --argjson cap "$cap" \
  --arg passed "$passed" \
  --slurpfile unitsin "$units_file" '
  def check(cond; msg): if cond then . else error("e2e_pack: " + msg) end;
  def isstr: type == "string";
  def optstr(k): (has(k) | not) or (.[k] | isstr);
  def allowed: ["minutes", "first", "alone"];

  # first-fit decreasing inside one group (same mock, same box)
  def pack:
    reduce (sort_by([-.minutes, .id])[]) as $u ([];
      if $u.alone then
        . + [{units: [$u], sum: $u.minutes, closed: true, has_first: $u.first}]
      else
        (to_entries
         | map(select((.value.closed | not)
                      and (.value.sum + $u.minutes <= $cap + 1e-9)
                      and (($u.first and .value.has_first) | not)))
         | .[0].key) as $i
        | if $i == null then
            . + [{units: [$u], sum: $u.minutes, closed: false, has_first: $u.first}]
          else
            .[$i].units += [$u] | .[$i].sum += $u.minutes
            | .[$i].has_first = (.[$i].has_first or $u.first)
          end
      end);

  check(($unitsin | length) == 1; "units file must hold one JSON value")
  | $unitsin[0] as $units
  | check($units | type == "object"; "units file must be a JSON object keyed by unit id")
  | check($units | to_entries | all(.value | type == "object"); "units file: every entry must be an object")
  | check($units | to_entries | all(.value | (keys - allowed) == []);
          "units file: unknown field in \($units | to_entries | map(select((.value | keys - allowed) != []) | .key) | join(", ")) (allowed: minutes, first, alone)")
  | check($units | to_entries | all(.value | (has("minutes") | not) or (.minutes | type == "number" and . > 0));
          "units file: minutes must be a number > 0")
  | check($units | to_entries | all(.value | (has("first") | not) or (.first | type == "boolean"));
          "units file: first must be true or false")
  | check($units | to_entries | all(.value | (has("alone") | not) or (.alone | type == "boolean"));
          "units file: alone must be true or false")
  | check($cap | type == "number" and . > 0; "cap_minutes must be a number > 0")
  | check($box | type == "array" and all(.[]; isstr); "box_legs_json must be a JSON list of leg names")
  | check($journeys | type == "array"; "journeys_json must be a JSON list")
  | check($suites | type == "array"; "suites_json must be a JSON list")

  | (if $journeys == [{name: "none"}] then [] else $journeys end) as $js
  | (if $suites == [{leg: "none"}] then [] else $suites end) as $ss
  | check($js | all(.[]; type == "object" and (.name | isstr) and (.target | isstr)
                         and (.seed_cmd | isstr) and (.seed_marker | isstr)
                         and ((.needs_mock // false) | type == "boolean")
                         and optstr("video") and optstr("gate") and optstr("app_dir")
                         and optstr("base_href") and optstr("extra_args") and optstr("after_cmd")
                         and optstr("after_marker"));
          "journeys_json: every journey needs string name, target, seed_cmd, seed_marker, a boolean needs_mock, and string optional fields")
  | check($ss | all(.[]; type == "object" and (.leg | isstr) and ((.mock // false) | type == "boolean")
                         and (.targets | isstr) and (.seeds | isstr) and optstr("timezone"));
          "suites_json: every suite leg needs string leg, targets, seeds, a boolean mock and a string timezone")

  | (($js | map("journey." + .name)) + ($ss | map("suite." + .leg))
     | group_by(.) | map(select(length > 1) | .[0])) as $dups
  | check($dups == []; "duplicate unit ids: \($dups | join(", "))")

  | [$passed | splits(" +") | select(. != "")] as $done

  | [ $js[]
      | {
          id: ("journey." + .name), name: .name, kind: "journey",
          mock: (.needs_mock // false),
          app_dir: (.app_dir // "flutter/apps/wondermove_web"),
          base_href: (.base_href // "/new/"),
          targets: .target,
          seeds: [{cmd: .seed_cmd, marker: .seed_marker}],
          gate: (.gate // ""), after_cmd: (.after_cmd // ""), after_marker: (.after_marker // ""),
          video: (.video // "on"), web_timeout: "1200000",
          timezone: "", extra_args: (.extra_args // "")
        } ] as $jn
  | [ $ss[]
      | {
          id: ("suite." + .leg), name: .leg, kind: "suite",
          mock: (.mock // false),
          app_dir: "flutter/apps/wondermove_web", base_href: "/new/",
          targets: .targets,
          seeds: [.seeds | splits(" +") | select(. != "")
                  | check(test("^[a-z0-9_]+=[^=]+$"); "suites_json: bad seed \"\(.)\" (want name=path)")
                  | capture("^(?<n>[^=]+)=(?<p>.+)$")
                  | {cmd: "dart run \(.p)", marker: "seed-\(.n)] done"}],
          gate: "", after_cmd: "", after_marker: "",
          video: "retain-on-failure", web_timeout: "900000",
          timezone: (.timezone // ""), extra_args: ""
        } ] as $sn
  | ($jn + $sn
     | map(select(.id as $i | $done | index($i) | not))
     | map(. + {
         box: (.name as $n | $box | index($n) != null),
         minutes: ($units[.id].minutes // 5),
         first: ($units[.id].first // false),
         alone: ($units[.id].alone // false)
       })) as $all
  | ($all
     | group_by([.box, .mock])
     | map(. as $g | pack | map({mock: $g[0].mock, box: $g[0].box, sum, units}))
     | add // []
     | to_entries
     | map(.key as $k | .value
           | (.units | sort_by([(if .first then 0 else 1 end), -.minutes, .id])
              | map({id, name, kind, mock, box, minutes, first, app_dir, base_href, targets,
                     seeds, gate, after_cmd, after_marker, video, web_timeout, timezone,
                     extra_args})) as $u
           | {bin: (($k + 1) | tostring), mock, box,
              minutes: ((.sum * 10 | round) / 10),
              names: ($u | map(.id) | join(" ")), units: $u})) as $bins
  | if ($bins | length) == 0 then "bins=[{\"bin\":\"none\"}]", "has_bins=false"
    else "bins=\($bins | tojson)", "has_bins=true"
    end
'
