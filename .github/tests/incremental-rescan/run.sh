#!/usr/bin/env bash
# Test for the incremental re-scan in the analysis workflows.
#
# Every push to an open PR used to send every matched file in the whole PR to
# the model again. On a synchronize event whose previous head was analysed
# clean, `Get changed files` now keeps only the PR files the push changed, and
# a push that changed none of them skips the analysis. Two traps the design
# avoids, both pinned here:
#
#   - a push that merges the base into the branch changes files that are not
#     the PR's, so the push's own range (BEFORE..AFTER) alone is wider than
#     the PR; it is intersected with the PR's files;
#   - "the previous run succeeded" does not mean it analysed anything (the
#     diff-size and no-match skips are green too), so the proof is a cache
#     marker that `Check whether this scan was clean` writes only after a
#     complete, finding-free analysis;
#   - the PR's file set can also grow from the base side (a retarget, a
#     revert on the base of a change the branch also carries) without
#     touching BEFORE..AFTER, so the marker stores the PR files the clean
#     scan covered and every PR file outside that list is scanned again;
#   - a later run on the same head that is not clean writes a dirty marker,
#     which turns narrowing off for the next push.
#
# For every step binding FILE_PATTERNS it checks the wiring with yq, then
# EXTRACTS the shipped file-list and clean-check bodies and runs them on
# scratch repositories and fixture payloads.
#
# Usage: bash .github/tests/incremental-rescan/run.sh
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

NAME=incremental-rescan
command -v yq >/dev/null || { echo "FATAL: yq (mikefarah) is required" >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
checks=0
CASE=setup
fail() { printf '  FAIL [%s] %s\n' "$CASE" "$1"; failures=$((failures + 1)); }
ok()   { checks=$((checks + 1)); }
eq()   { ok; [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --file "$GIT_CONFIG_GLOBAL" user.name fixture
git config --file "$GIT_CONFIG_GLOBAL" user.email fixture@example.invalid
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
git config --file "$GIT_CONFIG_GLOBAL" core.hooksPath /dev/null

g() { git -C "$repo" "$@"; }
edit() { mkdir -p "$repo/$(dirname "$1")"; printf '%s\n' "$2" >> "$repo/$1"; g add -A; g commit -q -m "edit $1"; }

# One repository for every case: main has README.md; the PR branch adds
# src/a.py and src/b.py (head B0, scanned clean). Later heads:
#   B1  edits src/a.py                      (fast-forward of B0)
#   B2  merges main after main added lib/c.py and edited README.md
#   F1  rewrites the branch from main (a force-push; B0 is not an ancestor)
repo="$work/repo"
git init -q "$repo"
edit README.md base
g switch -q -c pr
edit src/a.py a
edit src/b.py b
B0="$(g rev-parse HEAD)"
edit src/a.py a2
B1="$(g rev-parse HEAD)"
g switch -q main
edit lib/c.py c
edit README.md more
MAIN2="$(g rev-parse HEAD)"
g switch -q pr
g merge -q --no-edit main
B2="$(g rev-parse HEAD)"
g switch -q -c rewritten "$MAIN2"
edit src/a.py fresh
F1="$(g rev-parse HEAD)"
g update-ref refs/remotes/origin/main "$MAIN2"

# Base-side growth. Retarget: develop (from the first main commit) adds
# src/d.py; the PR branch rt from develop adds src/e.py (R0, scanned clean
# against develop, so its list is src/e.py), then R1 edits src/e.py and the
# PR now targets main. Base revert: main3 squash-lands src/f.py, which the
# PR branch rv (from MAIN2) also carries next to src/g.py (V0, scanned clean
# against main3 on a merge-commit checkout, so its list is src/g.py); main4
# reverts src/f.py and V1 edits src/g.py. M1 is the merge commit
# actions/checkout builds for V1 on main4.
FIRST="$(g rev-list --max-parents=0 main)"
g switch -q -c develop "$FIRST"
edit src/d.py d
g switch -q -c rt
edit src/e.py e
R0="$(g rev-parse HEAD)"
edit src/e.py e2
R1="$(g rev-parse HEAD)"
g switch -q -c main3 "$MAIN2"
edit src/f.py f
g switch -q -c rv "$MAIN2"
edit src/g.py g
edit src/f.py f
V0="$(g rev-parse HEAD)"
edit src/g.py g2
V1="$(g rev-parse HEAD)"
g switch -q -c main4 main3
g rm -q src/f.py && g commit -q -m "revert src/f.py"
MAIN4="$(g rev-parse HEAD)"
g switch -q --detach "$MAIN4"
g merge -q --no-edit "$V1"
M1="$(g rev-parse HEAD)"
g switch -q pr

# run_changed <head> <prior-hit> <before> <patterns> <prior list|-> [prior-dirty] [checkout] [base sha]
# The prior list is the marker's pr-files (space-separated); '-' means the
# marker carried none. checkout defaults to <head>; base sha to MAIN2.
run_changed() {
  g update-ref refs/remotes/origin/main "${8:-$MAIN2}"
  g checkout -q --detach "${7:-$1}"
  rm -rf "$work/run" && mkdir -p "$work/run"
  : > "$work/run/out"
  if [ "$5" != - ]; then
    mkdir -p "$work/run/analysis-clean-marker"
    tr ' ' '\n' <<<"$5" | sed '/^$/d' > "$work/run/analysis-clean-marker/pr-files"
  fi
  local rc=0
  (
    cd "$repo"
    while IFS=$'\t' read -r k v; do [ -n "$k" ] && export "$k=$v"; done < "$work/literal-env"
    PRIOR_CLEAN="$2" PRIOR_DIRTY="${6:-}" BEFORE="$3" AFTER="$1" EVENT_NAME=pull_request BASE_REF=main \
      FILE_PATTERNS="$4" FILE_LIMIT=50 MAX_DIFF_LINES=0 RUNNER_TEMP="$work/run" \
      GITHUB_OUTPUT="$work/run/out" GITHUB_STEP_SUMMARY="$work/run/summary" bash "$work/changed.sh"
  ) > "$work/run/stdout" 2>&1 || rc=$?
  ok; [ "$rc" = 0 ] || fail "file-list step exited $rc: $(head -c 300 "$work/run/stdout")"
  FILES="$(awk '/^files<<EOF$/ { f = 1; next } /^EOF$/ { f = 0 } f' "$work/run/out" | sed '/^$/d' | tr '\n' ' ')"
  COUNT="$(sed -n 's/^count=//p' "$work/run/out")"
  UNCHANGED="$(sed -n 's/^unchanged=//p' "$work/run/out")"
  NARROWED="$(sed -n 's/^narrowed=//p' "$work/run/out")"
  PR_FILES="$({ tr '\n' ' ' < "$work/run/analysis-pr-files"; } 2>/dev/null || true)"
}

# run_clean <payload json or ''> <analyze outcome> <degraded> <truncated> <unchanged> [pr-files|-]
# pr-files is what the file-list step wrote (space-separated); '-' means it
# wrote nothing. Defaults to 'src/a.py src/b.py'.
run_clean() {
  rm -rf "$work/rt" && mkdir -p "$work/rt"
  if [ -n "$1" ]; then printf '%s\n' "$1" > "$work/rt/publish-findings-input.json"; fi
  local list="${6:-src/a.py src/b.py}"
  if [ "$list" != - ]; then tr ' ' '\n' <<<"$list" > "$work/rt/analysis-pr-files"; fi
  # A stale restored marker from the previous head must not leak into this one.
  mkdir -p "$work/rt/analysis-clean-marker" && echo stale > "$work/rt/analysis-clean-marker/stale"
  : > "$work/rt/out"
  local rc=0
  ANALYZE_OUTCOME="$2" DEGRADED="$3" TRUNCATED="$4" UNCHANGED="$5" RUNNER_TEMP="$work/rt" \
    GITHUB_SHA=abc123 GITHUB_OUTPUT="$work/rt/out" bash "$work/clean.sh" > "$work/rt/stdout" 2>&1 || rc=$?
  ok; [ "$rc" = 0 ] || fail "clean-check step exited $rc: $(head -c 300 "$work/rt/stdout")"
  CLEAN="$(sed -n 's/^clean=//p' "$work/rt/out")"
  MARKER=no
  if [ -s "$work/rt/analysis-clean-marker/scanned" ]; then MARKER=yes; fi
  MARKER_FILES="$({ tr '\n' ' ' < "$work/rt/analysis-clean-marker/pr-files"; } 2>/dev/null || true)"
  STALE=no
  if [ -e "$work/rt/analysis-clean-marker/stale" ]; then STALE=yes; fi
}

found=0
for WF in .github/workflows/reusable-*.yml .github/workflows/reusable-*.yaml; do
  [ -f "$WF" ] || continue
  [ "$(yq '[.jobs.*.steps[] | select(.env.FILE_PATTERNS != null)] | length' "$WF")" -gt 0 ] || continue
  found=$((found + 1))
  W="$(basename "$WF" .yml)"
  sel() { ID="$1" yq "[.jobs.*.steps[] | select(.id == strenv(ID))] | .[0] | $2 // \"\"" "$WF"; }

  # ---------------------------------------------------------------- wiring
  CASE="$W/wiring"
  # shellcheck disable=SC2016 # literal ${{ }} expressions throughout
  {
    eq "$(sel prior .uses | cut -d@ -f1)" actions/cache/restore "lookup step action"
    ok; grep -qE '@[0-9a-f]{40}$' <<<"$(sel prior .uses)" || fail "actions/cache/restore is not SHA-pinned"
    # A full restore, not lookup-only: the file list step reads pr-files.
    eq "$(sel prior '.with.lookup-only')" "" "lookup-only"
    eq "$(sel prior .with.path)" '${{ runner.temp }}/analysis-clean-marker' "lookup path"
    eq "$(sel prior .with.key)" '${{ steps.scankey.outputs.prefix }}-${{ github.event.before }}' "lookup key"
    ok; case "$(sel prior .if)" in *"github.event.action == 'synchronize'"*) ;; *) fail "the lookup does not require a synchronize event" ;; esac
    eq "$(sel priordirty .uses)" "$(sel prior .uses)" "dirty lookup action"
    eq "$(sel priordirty '.with.lookup-only')" true "dirty lookup-only"
    eq "$(sel priordirty .with.key)" '${{ steps.scankey.outputs.prefix }}-dirty-${{ github.event.before }}' "dirty lookup key"
    eq "$(sel priordirty .if)" "steps.event.outputs.supported == 'true' && steps.prior.outputs.cache-hit == 'true'" "dirty lookup if:"
    eq "$(sel changed .env.PRIOR_CLEAN)" '${{ steps.prior.outputs.cache-hit }}' "file list PRIOR_CLEAN"
    eq "$(sel changed .env.PRIOR_DIRTY)" '${{ steps.priordirty.outputs.cache-hit }}' "file list PRIOR_DIRTY"
    eq "$(sel changed .env.BEFORE)" '${{ github.event.before }}' "file list BEFORE"
    eq "$(sel changed .env.AFTER)" '${{ github.event.pull_request.head.sha }}' "file list AFTER"
    eq "$(sel scankey .env.INPUTS_JSON)" '${{ toJSON(inputs) }}' "marker key covers every input"
    ok; [ -n "$(sel scankey .env.SCAN)" ] || fail "the marker key names no scan"
  }
  # The clean marker is written after every other step, so a failing step or
  # gate above (default success()) leaves none; the dirty marker follows it.
  last4="$(yq -r '[.jobs | to_entries | .[0].value.steps[] | .name] | .[-4:] | join("|")' "$WF")"
  eq "$last4" "Check whether this scan was clean|Record a clean scan|Mark a scan that was not clean|Record a scan that was not clean" "last four steps of the scan job"
  # shellcheck disable=SC2016
  {
    eq "$(sel dirty .if)" "\${{ !cancelled() && github.event_name == 'pull_request' && steps.scankey.outputs.prefix != '' && steps.clean.outputs.clean != 'true' && (steps.analyze.outcome != 'skipped' || failure()) }}" "dirty mark if:"
    eq "$(yq '[.jobs | to_entries | .[0].value.steps[] | select(.name == "Record a scan that was not clean")] | .[0].if' "$WF")" \
      "\${{ !cancelled() && steps.dirty.outcome == 'success' }}" "dirty save if:"
    eq "$(yq '[.jobs | to_entries | .[0].value.steps[] | select(.name == "Record a scan that was not clean")] | .[0].with.key' "$WF")" \
      '${{ steps.scankey.outputs.prefix }}-dirty-${{ github.event.pull_request.head.sha }}' "dirty save key"
    eq "$(yq '[.jobs | to_entries | .[0].value.steps[] | select(.name == "Record a scan that was not clean")] | .[0].with.path' "$WF")" \
      '${{ runner.temp }}/analysis-dirty-marker' "dirty save path"
  }
  eq "$(yq '[.jobs | to_entries | .[0].value.steps[] | select(.name == "Record a clean scan")] | .[0].if' "$WF")" \
    "steps.clean.outputs.clean == 'true'" "save step if:"
  # shellcheck disable=SC2016
  eq "$(yq '[.jobs | to_entries | .[0].value.steps[] | select(.name == "Record a clean scan")] | .[0].with.key' "$WF")" \
    '${{ steps.scankey.outputs.prefix }}-${{ github.event.pull_request.head.sha }}' "save key"
  ok
  case "$(sel clean .if)" in *"always()"* | *"failure()"* | *"cancelled()"*) fail "the clean check overrides success(): $(sel clean .if)" ;; esac
  # shellcheck disable=SC2016
  eq "$(yq '[.jobs.*.steps[] | select(.name == "Report that nothing was scanned")] | .[0].env.UNCHANGED_SINCE_CLEAN' "$WF")" \
    '${{ steps.changed.outputs.unchanged }}' "report binds UNCHANGED_SINCE_CLEAN"

  sel changed .run > "$work/changed.sh"
  sel clean .run > "$work/clean.sh"
  # shellcheck disable=SC2016
  yq -r '[.jobs.*.steps[] | select(.id == "changed")] | .[0].env | to_entries | .[]
         | select((.value | tostring) | test("\$\{\{") | not) | .key + "\t" + (.value | tostring)' "$WF" > "$work/literal-env"

  # ------------------------------------------------------------- file list
  P='**/*.py **/*.md'
  AB='src/a.py src/b.py'
  CASE="$W/push-edits-one-pr-file"
  run_changed "$B1" true "$B0" "$P" "$AB"
  eq "$FILES" "src/a.py " "files"; eq "$COUNT" 1 "count"; eq "$NARROWED" true "narrowed"; eq "$UNCHANGED" false "unchanged"
  eq "$PR_FILES" "src/a.py src/b.py " "PR file list for the marker (before narrowing)"
  ok; grep -q 're-scanning the 1 of 2 PR file(s) this push changed' "$work/run/stdout" || fail "no narrowing notice"

  CASE="$W/merge-from-base-adds-nothing"
  run_changed "$B2" true "$B1" "$P" "$AB"
  eq "$COUNT" 0 "count"; eq "$UNCHANGED" true "unchanged"

  CASE="$W/no-marker-scans-whole-pr"
  run_changed "$B1" '' "$B0" "$P" -
  eq "$FILES" "src/a.py src/b.py " "files"; eq "$NARROWED" false "narrowed"

  CASE="$W/marker-without-file-list-scans-whole-pr"
  run_changed "$B1" true "$B0" "$P" -
  eq "$FILES" "src/a.py src/b.py " "files"; eq "$NARROWED" false "narrowed"

  CASE="$W/dirty-marker-scans-whole-pr"
  run_changed "$B1" true "$B0" "$P" "$AB" true
  eq "$FILES" "src/a.py src/b.py " "files"; eq "$NARROWED" false "narrowed"

  CASE="$W/pr-file-outside-the-clean-list-is-scanned"
  run_changed "$B1" true "$B0" "$P" "src/a.py"
  eq "$FILES" "src/a.py src/b.py " "files"; eq "$NARROWED" true "narrowed"

  CASE="$W/force-push-scans-whole-pr"
  run_changed "$F1" true "$B1" "$P" "$AB"
  eq "$FILES" "src/a.py " "files (the rewritten PR's own files)"; eq "$NARROWED" false "narrowed"

  CASE="$W/unknown-before-scans-whole-pr"
  run_changed "$B1" true 0123456789abcdef0123456789abcdef01234567 "$P" "$AB"
  eq "$FILES" "src/a.py src/b.py " "files"; eq "$NARROWED" false "narrowed"

  # The PR moved from develop to main: develop's src/d.py joined the PR.
  CASE="$W/retarget-scans-files-that-joined"
  run_changed "$R1" true "$R0" "$P" "src/e.py"
  eq "$FILES" "src/d.py src/e.py " "files"; eq "$NARROWED" true "narrowed"

  # main reverted src/f.py, which the branch also carries, so it rejoined.
  CASE="$W/base-revert-scans-files-that-rejoined"
  run_changed "$V1" true "$V0" "$P" "src/g.py" '' "$M1" "$MAIN4"
  eq "$FILES" "src/f.py src/g.py " "files"; eq "$NARROWED" true "narrowed"

  # ----------------------------------------------------------- clean check
  CLEAN_PAYLOAD='{"secrets_count": 0, "total_issues": 0, "findings": []}'
  CASE="$W/clean/complete-and-empty";  run_clean "$CLEAN_PAYLOAD" success false false false; eq "$CLEAN" true clean; eq "$MARKER" yes marker
  eq "$MARKER_FILES" "src/a.py src/b.py " "marker stores the PR file list"; eq "$STALE" no "previous marker cleared"
  CASE="$W/clean/no-pr-file-list";     run_clean "$CLEAN_PAYLOAD" success false false false -; eq "$CLEAN" false clean; eq "$MARKER" no marker
  CASE="$W/clean/has-finding";         run_clean '{"total_issues": 1, "findings": [{"file": "a.py", "severity": "Low", "description": "x"}]}' success false false false; eq "$CLEAN" false clean; eq "$MARKER" no marker
  CASE="$W/clean/count-without-item";  run_clean '{"total_issues": 2, "findings": []}' success false false false; eq "$CLEAN" false clean
  CASE="$W/clean/truncated";           run_clean "$CLEAN_PAYLOAD" success false true false; eq "$CLEAN" false clean
  CASE="$W/clean/degraded-unset";      run_clean "$CLEAN_PAYLOAD" success '' false false; eq "$CLEAN" false clean
  CASE="$W/clean/analysis-failed";     run_clean "$CLEAN_PAYLOAD" failure false false false; eq "$CLEAN" false clean
  CASE="$W/clean/analysis-skipped";    run_clean '' skipped '' false false; eq "$CLEAN" false clean
  CASE="$W/clean/no-payload";          run_clean '' success false false false; eq "$CLEAN" false clean
  CASE="$W/clean/unchanged";           run_clean '' skipped '' '' true; eq "$CLEAN" true clean; eq "$MARKER" yes marker
done

CASE=scan
ok; [ "$found" -gt 0 ] || fail "no reusable workflow step binds FILE_PATTERNS; the scan checked nothing"

if [ "$failures" -ne 0 ]; then
  printf 'FAIL: %s (%d of %d assertion(s) failed across %d workflow(s))\n' "$NAME" "$failures" "$checks" "$found"
  exit 1
fi
printf 'PASS: %s (%d assertion(s) across %d workflow(s))\n' "$NAME" "$checks" "$found"
