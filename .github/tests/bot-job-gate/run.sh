#!/usr/bin/env bash
# Regression test: a bot actor that the default allowed bots list refuses is
# skipped in the job `if:`, before a runner starts, instead of billing a
# runner to reach the `Check actor is allowed` step and skip there.
#
# For every reusable workflow with a `Check actor is allowed` step (id
# `actor`) it checks that:
#   - the gated job's `if:` carries the bot clause as an `&&` operand;
#   - the allowed bots literal in that clause equals the input's default, so
#     the skip applies only while the default list is in force;
#   - the clause applies to github.actor, the field the step checks.
# Then it EXTRACTS the shipped step body and runs it against a stub `gh` for
# the [bot] actors the clause skips, with the default list, and requires the
# step to refuse each of them: the job-level skip must never drop a run the
# step would have let through. In the review workflow it also requires the
# clause to exempt claude[bot] and the step to allow it.
#
# Usage: bash .github/tests/bot-job-gate/run.sh   (or: just test bot-job-gate)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

NAME=bot-job-gate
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
  grep -q '^      - name: Check actor is allowed$' "$f" || continue
  # security-deps defaults allowed-bots to '*', so its step never refuses a
  # bot and there is nothing to skip early.
  [ "$(yq '.on.workflow_call.inputs.allowed-bots.default // ""' "$f")" = "*" ] && continue
  workflows+=("$f")
done
shopt -u nullglob
if [ "${#workflows[@]}" -lt 8 ]; then
  echo "FATAL: expected at least 8 workflows with a refusing actor gate, found ${#workflows[@]}" >&2
  exit 1
fi

# Stub gh: `gh api users/<login> --jq .type` answers Bot.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "STUB-GH-CALLED $*" >> "$STUB_LOG"
echo Bot
STUB
chmod +x "$work/bin/gh"
CASE=stub
ok
[ -x "$work/bin/gh" ] || fail "stub gh is not executable"

# run_step <actor> <allowed-bots>; prints the allowed= value.
run_step() {
  rm -rf "$work/run"; mkdir -p "$work/run"
  : > "$work/run/stub.log"
  PATH="$work/bin:$PATH" STUB_LOG="$work/run/stub.log" \
    ACTOR="$1" ALLOWED_BOTS="$2" GH_TOKEN=dummy \
    GITHUB_OUTPUT="$work/run/output" \
    bash "$work/actor.sh" > /dev/null 2>&1 || true
  grep -Fq "STUB-GH-CALLED api users/$1" "$work/run/stub.log" || echo "stub-not-called"
  grep '^allowed=' "$work/run/output" 2>/dev/null | sed 's/^allowed=//' || true
}

for WF in "${workflows[@]}"; do
  WF_SHORT="$(basename "$WF" .yml)"
  CASE="$WF_SHORT/wiring"

  job="$(yq '.jobs | to_entries[] | select(.value.steps[]?.id == "actor") | .key' "$WF" | head -n1)"
  ok
  if [ -z "$job" ]; then fail "no job with a step of id 'actor'"; continue; fi

  input="allowed-bots"
  [ "$(yq '.on.workflow_call.inputs | has("allowed_bots")' "$WF")" = "true" ] && input="allowed_bots"
  default="$(yq ".on.workflow_call.inputs.\"$input\".default // \"\"" "$WF")"
  job_if="$(yq ".jobs.\"$job\".if // \"\"" "$WF")"

  clause="(inputs.$input != '$default' || !endsWith(github.actor, '[bot]')"
  ok
  case "$job_if" in
    "$clause)" | "$clause || github.actor == 'claude[bot]')" | \
    *" && $clause)" | *" && $clause || github.actor == 'claude[bot]')") ;;
    *) fail "jobs.$job.if '$job_if' does not end with the bot clause '$clause...)' keyed on the input default '$default'" ;;
  esac

  # The shipped step body, extracted rather than retyped.
  awk '
    /^      - name: Check actor is allowed$/ { inv = 1 }
    inv && /^        run: \|$/              { inrun = 1; next }
    inrun && /^      [-#]/                  { inrun = 0; inv = 0 }
    inrun && /^[[:space:]]*$/               { blank = blank "\n"; next }
    inrun                                   { printf "%s%s\n", blank, $0; blank = "" }
  ' "$WF" | sed 's/^          //' > "$work/actor.sh"
  ok
  if [ ! -s "$work/actor.sh" ]; then fail "no 'Check actor is allowed' run body found"; continue; fi

  # Every [bot] actor the clause skips must be one the step refuses.
  for actor in 'renovate[bot]' 'dependabot[bot]' 'github-actions[bot]' 'release-please[bot]'; do
    CASE="$WF_SHORT/actor=$actor allowed='$default'"
    got="$(run_step "$actor" "$default")"
    ok
    [ "$got" = "false" ] || fail "the job if: skips this actor but the step answers allowed='$got'"
  done

  # claude[bot] is in the review's default list: exempted by both.
  if [ "$input" = "allowed_bots" ]; then
    CASE="$WF_SHORT/actor=claude[bot] allowed='$default'"
    ok
    case "$job_if" in
      *"|| github.actor == 'claude[bot]')") ;;
      *) fail "the job if: does not exempt claude[bot], which the default list allows" ;;
    esac
    got="$(run_step 'claude[bot]' "$default")"
    ok
    [ "$got" = "true" ] || fail "the step answers allowed='$got' for claude[bot]"
  fi
done

if [ "$failures" -gt 0 ]; then
  echo "FAIL: $NAME ($failures of $checks assertion(s) failed)"
  exit 1
fi
echo "PASS: $NAME ($checks assertion(s))"
