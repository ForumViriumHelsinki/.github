#!/usr/bin/env bash
# Regression test (#224, #226): a pull request opened by a bot that the
# workflow's allowed bots input does not list must skip the Claude run green
# and say why, not run anthropics/claude-code-action into its
# "Workflow initiated by non-human actor" throw and fail red.
#
# Scans every reusable workflow that calls claude-code-action with an
# allowed bots input (the --json-schema analysis workflows and the review
# workflow). For each it checks the wiring with yq, then EXTRACTS the shipped
# `Check actor is allowed` body and runs it against a stub `gh` per case.
#
# Usage: bash .github/tests/actor-gate/run.sh   (or: just test actor-gate)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

NAME=actor-gate
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
checks=0
CASE=setup
fail() { printf '  FAIL [%s] %s\n' "$CASE" "$1"; failures=$((failures + 1)); }
ok()   { checks=$((checks + 1)); }

command -v yq >/dev/null || { echo "FATAL: yq (mikefarah) is required" >&2; exit 1; }

workflows=()
shopt -s nullglob
for f in .github/workflows/reusable-*.yml .github/workflows/reusable-*.yaml; do
  grep -Eq '^ +allowed_bots: \$\{\{ inputs\.allowed[-_]bots \}\}' "$f" || continue
  workflows+=("$f")
done
shopt -u nullglob
if [ "${#workflows[@]}" -lt 9 ]; then
  echo "FATAL: expected at least 9 workflows forwarding an allowed bots input, found ${#workflows[@]}" >&2
  exit 1
fi

# Stub gh: answers `gh api users/<login> --jq .type` from STUB_MODE.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "STUB-GH-CALLED $*" >> "$STUB_LOG"
case "$STUB_MODE" in
  User | Bot | Organization) echo "$STUB_MODE" ;;
  404) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  notuser) echo "gh: Copilot is not a user (HTTP 422)" >&2; exit 1 ;;
  500) echo "gh: Server Error (HTTP 500)" >&2; exit 1 ;;
  junk) printf 'Bot\nallowed=true\n' ;;
esac
STUB
chmod +x "$work/bin/gh"
CASE=stub
ok
[ -x "$work/bin/gh" ] || fail "stub gh is not executable"

# run_gate <actor> <allowed-bots> <stub-mode>
run_gate() {
  CASE="$WF_SHORT/actor=$1 allowed='$2' gh=$3"
  rm -rf "$work/run"; mkdir -p "$work/run"
  : > "$work/run/stub.log"
  set +e
  PATH="$work/bin:$PATH" STUB_LOG="$work/run/stub.log" STUB_MODE="$3" \
    ACTOR="$1" ALLOWED_BOTS="$2" GH_TOKEN=dummy \
    GITHUB_OUTPUT="$work/run/output" \
    bash "$work/actor.sh" > "$work/run/out.txt" 2> "$work/run/err.txt"
  RC=$?
  set -e
  touch "$work/run/output"
  ok
  grep -Fq "STUB-GH-CALLED api users/$1 --jq .type" "$work/run/stub.log" \
    || fail "stub gh was not called with 'api users/$1 --jq .type' (real gh ran, or the call changed)"
}
assert_rc()      { ok; [ "$RC" = "$1" ] || fail "expected rc $1, got $RC ($(head -c 300 "$work/run/err.txt"))"; }
assert_allowed() {
  ok
  local n; n="$(grep -c '^allowed=' "$work/run/output" || true)"
  [ "$n" = "1" ] || { fail "expected exactly 1 allowed= line, got $n"; return; }
  ok
  grep -Fxq "allowed=$1" "$work/run/output" || fail "expected allowed=$1, got $(grep '^allowed=' "$work/run/output")"
}
assert_reason()  { ok; grep -Eq "^reason=.*'$1'" "$work/run/output" || fail "no reason= line naming '$1'"; }
assert_no_reason() { ok; ! grep -q '^reason=' "$work/run/output" || fail "unexpected reason= line"; }

ref_body=""
for WF in "${workflows[@]}"; do
  WF_SHORT="$(basename "$WF" .yml)"
  CASE="$WF_SHORT/wiring"

  idx_actor="$(yq '[.jobs.*.steps[]] | to_entries | map(select(.value.id == "actor")) | .[0].key // -1' "$WF")"
  action_ids="$(yq '[.jobs.*.steps[]] | to_entries | map(select(.value.uses // "" | test("^anthropics/claude-code-action@"))) | .[].key' "$WF")"
  ok
  if [ "$idx_actor" = "-1" ]; then
    fail "no step with id 'actor': a refused bot runs the action into its non-human-actor throw"
    continue
  fi
  # shellcheck disable=SC2016 # literal ${{ }} expressions
  {
    ok; yq -e '[.jobs.*.steps[] | select(.id == "actor")] | .[0].env.ACTOR == "${{ github.actor }}"' "$WF" >/dev/null 2>&1 \
      || fail "the 'actor' step does not bind ACTOR to github.actor (the field the action checks)"
    ok; yq -e '[.jobs.*.steps[] | select(.id == "actor")] | .[0].env.ALLOWED_BOTS | test("^\$\{\{ inputs\.allowed[-_]bots \}\}$")' "$WF" >/dev/null 2>&1 \
      || fail "the 'actor' step does not bind ALLOWED_BOTS to the allowed bots input"
  }
  # Every claude-code-action step comes after the gate and requires it as a
  # string equality, so an unset output fails closed.
  for i in $action_ids; do
    ok
    [ "$i" -gt "$idx_actor" ] || fail "claude-code-action step $i runs before the actor gate ($idx_actor)"
    sif="$(yq "[.jobs.*.steps[]] | .[$i].if // \"\"" "$WF")"
    ok
    case " $sif " in
      *"|| "* | *"||"*) fail "claude-code-action if: '$sif' contains ||, which can bypass the gate" ;;
    esac
    ok
    grep -Fq "steps.actor.outputs.allowed == 'true'" <<<"$sif" \
      || fail "claude-code-action step if: '$sif' does not require steps.actor.outputs.allowed == 'true'"
  done
  # Analysis workflows: the shared nothing-scanned report names the reason.
  if grep -q -- '--json-schema' "$WF"; then
    ok
    yq -e '[.jobs.*.steps[] | select(.name == "Report that nothing was scanned")] | .[0].env.NOTHING_SCANNED_REASON | test("^\$\{\{ steps\.actor\.outputs\.reason \|\| ")' "$WF" >/dev/null 2>&1 \
      || fail "NOTHING_SCANNED_REASON does not lead with steps.actor.outputs.reason, so a refused bot is reported as 'no changed file matched'"
  fi

  # The shipped body, extracted rather than retyped.
  awk '
    /^      - name: Check actor is allowed$/ { inv = 1 }
    inv && /^        run: \|$/              { inrun = 1; next }
    inrun && /^      [-#]/                  { inrun = 0; inv = 0 }
    inrun && /^[[:space:]]*$/               { blank = blank "\n"; next }
    inrun                                   { printf "%s%s\n", blank, $0; blank = "" }
  ' "$WF" | sed 's/^          //' > "$work/actor.sh"
  ok
  if [ ! -s "$work/actor.sh" ]; then fail "no 'Check actor is allowed' run body found"; continue; fi
  ok
  # shellcheck disable=SC2016
  if grep -qF '${{' "$work/actor.sh"; then fail "the gate's run body interpolates an expression"; fi
  ok
  if [ -z "$ref_body" ]; then
    ref_body="$work/ref-actor.sh"; cp "$work/actor.sh" "$ref_body"
  elif ! diff -q "$ref_body" "$work/actor.sh" >/dev/null; then
    fail "gate body differs from the one in ${workflows[0]}"
  fi

  # Humans always pass, whatever allowed-bots says.
  run_gate alice '' User;                     assert_rc 0; assert_allowed true; assert_no_reason
  # The two refusals from #224 and #226.
  run_gate fvh-renovate-bot 'claude[bot],claude' Bot; assert_rc 0; assert_allowed false; assert_reason fvh-renovate-bot
  run_gate forumviriumhelsinki-ci '' Bot;     assert_rc 0; assert_allowed false; assert_reason forumviriumhelsinki-ci
  run_gate 'renovate[bot]' '' Organization;   assert_rc 0; assert_allowed false
  # Allow-list matching mirrors the action: case, spaces and [bot] ignored.
  run_gate 'claude[bot]' 'claude[bot],claude' Bot; assert_rc 0; assert_allowed true
  run_gate 'Renovate[bot]' ' foo , renovate ' Bot; assert_rc 0; assert_allowed true
  run_gate fvh-renovate-bot ' * ' Bot;        assert_rc 0; assert_allowed true
  run_gate fvh-renovate-bot 'fvh-renovate' Bot; assert_rc 0; assert_allowed false
  # An app with no user account (404) is a bot, allowed only when listed.
  run_gate Copilot '' 404;                    assert_rc 0; assert_allowed false; assert_reason Copilot
  run_gate Copilot 'copilot' 404;             assert_rc 0; assert_allowed true
  # The action also treats an "is not a user" lookup error as an app.
  run_gate Copilot '' notuser;                assert_rc 0; assert_allowed false; assert_reason Copilot
  run_gate Copilot 'copilot' notuser;         assert_rc 0; assert_allowed true
  # A failed lookup defers to the action rather than hiding a scan.
  run_gate alice '' 500;                      assert_rc 0; assert_allowed true
  # A response that is not a plain type word cannot inject output lines.
  run_gate alice '' junk;                     assert_rc 0; assert_allowed true
done

if [ "$failures" -gt 0 ]; then
  echo "FAIL: $NAME ($failures of $checks assertion(s) failed)"
  exit 1
fi
echo "PASS: $NAME ($checks assertion(s))"
