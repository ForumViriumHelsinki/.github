#!/usr/bin/env bash
# Reject GitHub closing keywords that reference an issue in a commit message.
#
# GitHub closes an issue when a commit whose message says e.g. "Fixes #12"
# lands on the default branch, whatever the pull request body says. With
# squash_merge_commit_message = COMMIT_MESSAGES the branch commits' messages
# become the squash body, so one stray keyword in any commit closes the issue.
# Closing belongs in the PR body; commits use "Refs #N".
#
# Matched: close/closes/closed, fix/fixes/fixed, resolve/resolves/resolved, any
# case, an optional colon, whitespace, then #N, owner/repo#N, GH-N or a
# github.com issue/pull URL. Before #N the whitespace is optional ("Fixes#12"). A keyword inside a longer word ("prefixes #3") or
# not directly followed by a reference ("fixed in #3") is allowed, as GitHub
# does not close on those.
#
# Lines starting with "#" are skipped (git strips them as comments), and so is
# everything from git's scissors line down (`git commit --verbose`).
# --stored turns that skipping off, for messages read from commits that already
# exist: `git commit -m` and `-F` clean up whitespace only, so "#" lines survive
# into the stored message and into the squash body.
#
# Usage: check.sh [--stored] FILE...   (a commit-msg hook passes one file)
# Exit:  0 clean, 1 a closing keyword found, 2 usage error.
set -euo pipefail

strip=1
if [ "${1:-}" = "--stored" ]; then
  strip=0
  shift
fi

if [ "$#" -eq 0 ]; then
  echo "usage: $0 [--stored] COMMIT_MSG_FILE..." >&2
  exit 2
fi

PATTERN='(^|[^[:alnum:]_])(close[sd]?|fix(e[sd])?|resolve[sd]?):?([[:space:]]*#[0-9]+|[[:space:]]+([[:alnum:]_.-]+/[[:alnum:]_.-]+#[0-9]+|https?://github\.com/[^/[:space:]]+/[^/[:space:]]+/(issues|pull)/[0-9]+|gh-[0-9]+))'

found=0
for file in "$@"; do
  # Number the lines a commit keeps: unless --stored, stop at the scissors
  # line and skip comments.
  numbered=$(awk -v strip="$strip" '
    strip && /^# -+ >8 -+$/ { exit }
    strip && /^#/ { next }
    { print NR ":" $0 }
  ' "$file")
  [ -n "$numbered" ] || continue
  hits=$(grep -iE -- "$PATTERN" <<<"$numbered" || true)
  [ -n "$hits" ] || continue
  found=1
  while IFS= read -r hit; do
    echo "$file:$hit"
  done <<<"$hits"
done

if [ "$found" -eq 1 ]; then
  cat >&2 <<'EOF'

A closing keyword in a commit message closes the issue when the commit lands
on the default branch, whatever the PR body says. Use "Refs #N" in commits and
put "Fixes #N" / "Closes #N" in the pull request body only.
EOF
  exit 1
fi
