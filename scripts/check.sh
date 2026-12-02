#!/bin/sh
# shipcrate's own quality gate: used by its git hooks and CI.
#   sh scripts/check.sh [--quick]
set -u
cd "$(dirname "$0")/.."
MODE="${1:-push}"; FAIL=0
step() { printf "• %-44s" "$1"; shift; OUT=$(sh -c "$*" 2>&1); if [ $? -eq 0 ]; then echo "✔"; else echo "✗"; FAIL=$((FAIL+1)); { echo "$OUT" | grep -A6 "✗" | head -60; echo "$OUT" | tail -10; } | awk '!seen[$0]++' | sed 's/^/    /'; fi; }
files() { if [ "$MODE" = "--quick" ]; then git diff --cached --name-only --diff-filter=ACM; else git ls-files; fi; }
echo "shipcrate check ($MODE)"
for f in bin/shipcrate skills/install.sh $(git ls-files '*.sh' 2>/dev/null) .githooks/*; do [ -f "$f" ] && step "sh -n $f" sh -n "$f"; done
step "no secrets in tracked files" 'files | while IFS= read -r f; do [ -f "$f" ] && grep -I -n -E "hf_[A-Za-z0-9]{30,}|sk-[A-Za-z0-9_-]{32,}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|xox[bp]-[A-Za-z0-9-]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----" "$f" | sed "s|^|$f:|"; done | { ! grep .; }'
step "no unexpected email addresses" 'files | grep -v -E "^LICENSE$" | while IFS= read -r f; do [ -f "$f" ] && grep -I -n -E "[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.(com|org|net|io|dev)" "$f" | grep -v -E "noreply|users\.noreply|simarpreetsingh\.019@gmail\.com" | sed "s|^|$f:|"; done | { ! grep .; }'
step "no files > 1 MB" 'files | while IFS= read -r f; do [ -f "$f" ] && [ "$(wc -c < "$f")" -gt 1048576 ] && echo "$f"; done | { ! grep .; }'
step "skill copies are identical" 'cmp -s skills/shipcrate/SKILL.md .agents/skills/shipcrate/SKILL.md'
# The same workflow guardrails shipcrate puts in every project, applied to its own workflows and templates.
step "workflow guardrails" 'for f in .github/workflows/*.yml templates/common/.github/workflows/*.yml; do
  grep -q "^permissions:" "$f" || echo "$f: no top-level permissions"
  grep -n "pull_request_target\|write-all" "$f" | sed "s|^|$f: |"
  grep -nE "echo .*\\$\\{\\{ *secrets\\." "$f" | sed "s|^|$f: echoes a secret: |"
  grep -nE "^\s*(-\s*)?uses:" "$f" | grep -vE "uses: *(actions/|github/|\./)|@[0-9a-f]{40}" | sed "s|^|$f: unpinned third-party action: |"
done | { ! grep .; }'
step "templates: no credentials in release.conf" '! grep -nE "(SECRET|PASSWORD|API_KEY|WEBHOOK_URL)=" templates/common/release.conf'
if command -v shellcheck >/dev/null 2>&1; then
  step "shellcheck (errors)" 'shellcheck -S error -s sh bin/shipcrate skills/install.sh $(git ls-files "*.sh") templates/common/.githooks/*'
else printf "• %-44s– optional: brew install shellcheck\n" "shellcheck"; fi
command -v node >/dev/null && step "demo notification receiver" node --test examples/notify-receiver/server.test.js
command -v node >/dev/null && step "MCP server (handshake, tools, dry runs, refusals)" node --test mcp/server.test.js
command -v node >/dev/null && step "shipcrate ui (token, local host, confirm, checked arguments)" node --test ui/server.test.js
step "llms.txt and agent files mention the rules" 'grep -q "Ask the user before" llms.txt && grep -q "star" skills/shipcrate/SKILL.md && grep -q "star" AGENTS.md'
[ "$MODE" = "--quick" ] || step "init: every type and language" sh tests/test-init.sh
[ "$MODE" = "--quick" ] || step "security: hostile names, manifests and archives" sh tests/test-security.sh
if [ "$MODE" != "--quick" ] && command -v npm >/dev/null && command -v cargo >/dev/null; then
  step "updater packages build and work (npm, PyPI, crate)" sh tools/build-packages.sh
fi
[ "$MODE" = "--quick" ] || step "examples: in sync, build, tests, offline demo" sh tests/test-examples.sh
[ "$MODE" = "--quick" ] || step "starter templates: setup.sh as a new user, build, tests" sh tests/test-templates.sh
step "Claude Code plugin manifests are valid JSON" 'python3 -I -c "import json; json.load(open(\".claude-plugin/plugin.json\")); json.load(open(\".claude-plugin/marketplace.json\"))"'
echo; [ $FAIL -eq 0 ] && echo "All checks passed." || echo "$FAIL check(s) failed."
exit $FAIL
