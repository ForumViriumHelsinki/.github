#!/usr/bin/env bash
# auto-fix-report: where reusable-auto-fix.yml reports a failure it cannot fix.
#
# An issue opened for a PR's failed CI is closed by nothing once the PR is fixed
# or merged, so stale ones pile up. With an open PR the report is a PR comment
# and issue creation is denied; without one it is still an issue.
#
# Runs the shipped 'context' step against a stub gh with and without an open
# PR, then renders the shipped claude_args and prompt with the pr_number that
# step wrote.
#
# Scope: reusable-auto-fix.yml only, the one workflow whose prompt opens issues.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

NAME=auto-fix-report
WORKFLOW=.github/workflows/reusable-auto-fix.yml

for tool in yq python3 jq git; do
  command -v "$tool" >/dev/null || { echo "FAIL: $NAME: $tool not found on PATH"; exit 1; }
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

yq -o=json '.jobs["auto-fix"].steps' "$WORKFLOW" > "$tmp/steps.json"
jq -r '.[] | select(.id == "context") | .run' "$tmp/steps.json" > "$tmp/context.sh"
[ -s "$tmp/context.sh" ] || { echo "FAIL: $NAME: no step with id 'context' (extraction broken)"; exit 1; }

mkdir -p "$tmp/bin" "$tmp/repo"
# Answers `gh pr list` by running the shipped --jq filter over $STUB_PRS.
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "STUB-GH-CALLED $*" >> "$STUB_GH_LOG"
[ "$1 $2" = "pr list" ] || exit 0
while [ $# -gt 0 ]; do
  if [ "$1" = --jq ]; then jq -r "$2" <<<"$STUB_PRS"; exit; fi
  shift
done
STUB
chmod +x "$tmp/bin/gh"
git -C "$tmp/repo" init -q
git -C "$tmp/repo" -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init

detect() { # <case> <gh pr list JSON>
  : > "$tmp/$1.out"
  (cd "$tmp/repo" && PATH="$tmp/bin:$PATH" STUB_PRS="$2" STUB_GH_LOG="$tmp/$1.log" \
    GITHUB_OUTPUT="$tmp/$1.out" CI_CONTEXT_DIR="$tmp/ctx" GH_TOKEN=stub \
    RUN_ID=1 BRANCH=feat/x PR_NUMBER_INPUT='' bash -e "$tmp/context.sh")
  grep -Fq STUB-GH-CALLED "$tmp/$1.log" || { echo "FAIL: $NAME: stub gh never ran ($1)"; exit 1; }
}
detect pr '[{"number":42}]'
detect nopr '[]'

python3 - "$tmp" "$NAME" <<'PY'
import json
import re
import sys

tmp, name = sys.argv[1:]
failures = []
assertions = 0


def check(ok, message):
    global assertions
    assertions += 1
    if not ok:
        failures.append(message)


steps = json.load(open(f"{tmp}/steps.json"))
claude = [s for s in steps if str(s.get("uses", "")).startswith("anthropics/claude-code-action")]
if len(claude) != 1:
    sys.exit(f"FAIL: {name}: expected one claude-code-action step, found {len(claude)}")
args, prompt = claude[0]["with"]["claude_args"], claude[0]["with"]["prompt"]

PR = "steps.context.outputs.pr_number"
TERNARY = re.compile(re.escape(PR) + r" != '' && '([^']*)' \|\| '([^']*)'")
DEFAULT = re.compile(re.escape(PR) + r" \|\| '([^']*)'")


def render(text, pr):
    """Evaluate the pr_number expressions; leave every other one in place."""
    def sub(m):
        expr = m.group(1)
        if expr == PR:
            return pr
        if t := TERNARY.fullmatch(expr):
            return t.group(1) if pr else t.group(2)
        if d := DEFAULT.fullmatch(expr):
            return pr or d.group(1)
        if PR in expr:
            sys.exit(f"FAIL: {name}: cannot evaluate expression {expr!r}; teach the test its form")
        return m.group(0)
    return re.sub(r"\$\{\{\s*(.*?)\s*\}\}", sub, text)


def pr_number(case):
    lines = open(f"{tmp}/{case}.out").read().splitlines()
    return [l.split("=", 1)[1] for l in lines if l.startswith("pr_number=")]


check(pr_number("pr") == ["42"], f"open PR: context step wrote pr_number {pr_number('pr')}, want ['42']")
check(pr_number("nopr") == [""], f"no PR: context step wrote pr_number {pr_number('nopr')}, want ['']")


def denied(text):
    return {t for m in re.findall(r'--disallowedTools "([^"]*)"', text) for t in m.split(",")}


with_pr, without = render(args, "42"), render(args, "")
for rule in ("Bash(gh issue create *)", "Bash(gh issue new *)"):
    check(rule in denied(with_pr), f"open PR: claude_args does not deny {rule}")
check("--disallowedTools" not in without, "no PR: claude_args still denies tools, so no issue can be opened")
check("--allowedTools" in with_pr and "--allowedTools" in without, "claude_args lost --allowedTools")

sections = dict(re.findall(r"^### (If NOT auto-fixable[^\n]*)\n(.*?)(?=^##|\Z)", prompt, re.M | re.S))
pr_sec = [b for h, b in sections.items() if "there is an associated PR" in h]
issue_sec = [b for h, b in sections.items() if "is `none`" in h]
check(len(pr_sec) == 1 and len(issue_sec) == 1, f"prompt report sections are {list(sections)}")
if len(pr_sec) == 1 and len(issue_sec) == 1:
    body = render(pr_sec[0], "42")
    view, comment = body.find("gh pr view 42 --comments"), body.find("gh pr comment 42 ")
    check(0 <= view < comment, "PR section must read the existing comments before posting one")
    check("already explains this root cause" in body, "PR section does not say to skip an explained cause")
    check("gh issue create" in issue_sec[0], "no-PR section does not open an issue")
check("**Associated PR:** none" in render(prompt, ""), "no PR: prompt does not say the associated PR is none")

if failures:
    for f in failures:
        print(f"FAIL: {name}: {f}")
    sys.exit(1)
print(f"PASS: {name} ({assertions} assertion(s))")
PY
