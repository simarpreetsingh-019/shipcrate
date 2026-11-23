#!/bin/sh
# Turn on the git hooks for this clone (pre-commit: quick checks; pre-push: full checks).
# If the project already uses a hook manager (husky, lefthook, pre-commit) or another core.hooksPath, it's left alone:
# setting core.hooksPath would silently switch its hooks off. Add one line to your own pre-push hook instead.
cd "$(dirname "$0")/.." || exit 1
cur=$(git config core.hooksPath 2>/dev/null || true)
other=""
[ -n "$cur" ] && [ "$cur" != .githooks ] && other="core.hooksPath=$cur"
for m in .husky lefthook.yml lefthook.yaml .lefthook.yml .pre-commit-config.yaml; do [ -e "$m" ] && other="${other:+$other, }$m"; done
if [ -n "$other" ]; then
  echo "• This repo already has git hooks ($other): not touching them."
  echo "  To run shipcrate's checks there, add this line to your pre-push hook:"
  echo "    sh scripts/check.sh"
  exit 0
fi
chmod +x .githooks/* scripts/*.sh && git config core.hooksPath .githooks && echo "Hooks on: pre-commit and pre-push run scripts/check.sh."
