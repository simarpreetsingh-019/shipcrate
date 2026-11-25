#!/bin/sh
# shipcrate audit: a read-only report on how a project ships today, and what adopting shipcrate would add or change.
#   shipcrate audit [DIR]            the project in DIR (default: here); works with or without shipcrate
#   shipcrate audit [DIR] --md       the same report as Markdown (to keep, or to share with the maintainers)
# Reads the checkout and, through `gh`, the GitHub releases. Never writes, tags, pushes or publishes anything.
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
DIR=.; MD=0
for a in "$@"; do case "$a" in --md) MD=1 ;; -h|--help) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; -*) echo "audit: unknown option $a"; exit 2 ;; *) DIR=$a ;; esac; done
cd "$DIR" 2>/dev/null || { echo "audit: no folder $DIR"; exit 2; }
. "$KIT/templates/common/scripts/lib.sh"

GOOD=0; WARN=0; BAD=0
if [ $MD = 1 ]; then
  h()  { printf '\n### %s\n\n' "$1"; }
  ok() { printf -- '- ✅ %s\n' "$1"; GOOD=$((GOOD+1)); }
  wn() { printf -- '- ⚠️ %s\n' "$1"; WARN=$((WARN+1)); }
  no() { printf -- '- ❌ %s\n' "$1"; BAD=$((BAD+1)); }
  nt() { printf -- '- %s\n' "$1"; }
else
  h()  { printf '\n%s\n' "$1"; }
  ok() { printf '  ✔ %s\n' "$1"; GOOD=$((GOOD+1)); }
  wn() { printf '  • %s\n' "$1"; WARN=$((WARN+1)); }
  no() { printf '  ✗ %s\n' "$1"; BAD=$((BAD+1)); }
  nt() { printf '    %s\n' "$1"; }
fi

# ---------- the project
REPO=$(git remote get-url origin 2>/dev/null | sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##' || true)
LANGS=""; [ -f Cargo.toml ] && LANGS="$LANGS rust"; [ -f go.mod ] && LANGS="$LANGS go"
{ [ -f pyproject.toml ] || [ -f setup.py ] || [ -f requirements.txt ] || ls ./*.spec >/dev/null 2>&1; } && LANGS="$LANGS python"
TC=$(tauri_conf); [ -n "$TC" ] && LANGS="$LANGS tauri"
[ -z "$LANGS" ] && { [ -f Makefile ] || [ -f CMakeLists.txt ] || [ -f meson.build ] || [ -f build.zig ]; } && LANGS=" other"
[ -f package.json ] && LANGS="$LANGS node"; { [ -f Package.swift ] || ls ./*.xcodeproj >/dev/null 2>&1; } && LANGS="$LANGS swift"
NAME=$(manifest_meta name 2>/dev/null || basename "$PWD"); DECL=$(manifest_meta version 2>/dev/null || true)
[ $MD = 1 ] && printf '## shipcrate audit: %s\n\n' "$NAME" || printf 'shipcrate audit: %s\n' "$NAME"
[ -z "$DECL" ] && git tag -l | grep -qE '[0-9]+\.[0-9]+\.[0-9]+' && DECL="none in files (from git tags)"
nt "repository: ${REPO:-none (no GitHub remote)} · language:${LANGS:- unknown} · declared version: ${DECL:-none}"
GH=0; [ -n "$REPO" ] && command -v gh >/dev/null && gh auth status >/dev/null 2>&1 && GH=1

# ---------- how it releases today
h "How it releases today"
PIPE=""
{ [ -f dist-workspace.toml ] || grep -qsE '^\[(workspace|package)\.metadata\.dist\]' Cargo.toml; } && PIPE="dist (cargo-dist)"
ls .goreleaser.y*ml >/dev/null 2>&1 && PIPE="GoReleaser"
{ [ -f release-please-config.json ] || grep -qsE 'release-please' .github/workflows/*.y*ml; } && PIPE="${PIPE:+$PIPE + }release-please"
{ ls .releaserc* >/dev/null 2>&1 || grep -qs '"semantic-release"' package.json; } && PIPE="${PIPE:+$PIPE + }semantic-release"
[ -d .changeset ] && PIPE="${PIPE:+$PIPE + }changesets"
{ [ -f release-plz.toml ] || [ -f .release-plz.toml ] || grep -qsE 'release-plz/action' .github/workflows/*.y*ml; } && PIPE="${PIPE:+$PIPE + }release-plz"
[ -f release.conf ] && grep -q '^SHIPCRATE_VERSION=' release.conf && PIPE="${PIPE:+$PIPE + }shipcrate"
WF=""; for w in .github/workflows/*.y*ml; do [ -f "$w" ] && grep -qE '^[[:space:]]*(release:|tags:)' "$w" && WF="$WF ${w##*/}"; done
[ -n "$PIPE$WF" ] && nt "pipeline: ${PIPE:-own workflow}${WF:+ (workflows:$WF)}" || wn "no release pipeline found (no tag- or release-triggered workflow)"
if [ $GH = 1 ]; then
  REL=$(gh release list --repo "$REPO" --exclude-pre-releases --limit 100 --json tagName,publishedAt -q '.[] | "\(.tagName) \(.publishedAt[0:10])"' 2>/dev/null | grep -v '^channel ' || true)
  LAST=$(printf '%s\n' "$REL" | head -1 | cut -d' ' -f1); N=$(printf '%s\n' "$REL" | grep -c . || true)
  if [ -n "$LAST" ]; then
    nt "releases: $N stable on GitHub; latest $LAST ($(printf '%s\n' "$REL" | head -1 | cut -d' ' -f2))"
    ASSETS=$(gh release view "$LAST" --repo "$REPO" --json assets -q '.assets[].name' 2>/dev/null || true)
    NA=$(printf '%s\n' "$ASSETS" | grep -c . || true)
    nt "files on $LAST: $NA$( [ "$NA" -gt 0 ] && printf ' (e.g. %s)' "$(printf '%s\n' "$ASSETS" | grep -vE '\.(sha256|sig|pem|sigstore\.json|intoto\.jsonl)$|checksums|SHA256SUMS|sha256\.sum' | head -2 | tr '\n' ' ' | sed 's/ $//')")"
  else wn "no stable GitHub release yet"; fi
else wn "GitHub not checked (needs a GitHub remote and gh signed in: gh auth login)"; fi

# ---------- safety of what users download
h "What users download"
if [ $GH = 1 ] && [ -n "${LAST:-}" ]; then
  if [ "${NA:-0}" = 0 ]; then nt "no files on the release (installed from a package registry)"
  else
    printf '%s\n' "$ASSETS" | grep -qE '\.sha256$|checksums|SHA256SUMS|sha256\.sum' && ok "checksums published with each release" || no "no checksums: users can't tell a corrupted or swapped download"
    printf '%s\n' "$ASSETS" | grep -qE '\.(sig|pem|sigstore\.json|minisig)$|\.intoto\.jsonl$' && ok "signatures published" || wn "no signatures (Sigstore/cosign or Ed25519)"
    grep -qsE 'attest-build-provenance|slsa-github-generator|attestations: *write' .github/workflows/*.y*ml && ok "build provenance attested (gh attestation verify)" || wn "no build provenance: nobody can prove a file came from this repo's CI"
    printf '%s\n' "$ASSETS" | grep -qiE 'sbom|\.spdx|cyclonedx' && ok "SBOM published" || wn "no SBOM (list of what's inside)"
  fi
  if printf '%s\n' "$ASSETS" | grep -qx latest.json; then ok "update manifest (latest.json) published"
  elif printf '%s\n' "$ASSETS" | grep -qx dist-manifest.json; then nt "dist-manifest.json published (dist's own manifest, read by dist's updater)"
  else nt "no update manifest: installed copies can't learn about new versions"; fi
fi

# ---------- after the release: do installed copies hear about it?
h "After the release"
if [ -n "$TC" ] && grep -qs 'updater' "$TC" "$(dirname "$TC")/Cargo.toml"; then
  ok "Tauri's updater updates the app (signed: Ed25519, required by Tauri)"
elif grep -rqs 'SUFeedURL' --include=Info.plist . 2>/dev/null || grep -qs '"sparkle"\|Sparkle' ./*.xcodeproj/project.pbxproj Package.resolved 2>/dev/null; then
  ok "Sparkle updates the app (feed: $(grep -rhs -A1 SUFeedURL --include=Info.plist . | sed -n 's/.*<string>\(.*\)<\/string>.*/\1/p' | head -1))"
  grep -rqs SUPublicEDKey --include=Info.plist . && ok "Sparkle updates are signed (EdDSA)" || no "Sparkle updates aren't signed (SUPublicEDKey missing)"
elif grep -qsE '^[[:space:]]*install-updater[[:space:]]*=[[:space:]]*true' dist-workspace.toml Cargo.toml; then
  ok "dist installs an updater ($NAME-update): users can update, when they think to run it"
  wn "nothing tells users a new version exists (dist's updater only runs when asked)"
elif grep -rqsE 'releases/latest|latest\.json|update_check|update-check|axoupdater|self_update|selfupdate|Sparkle|SUFeedURL' --include='*.rs' --include='*.go' --include='*.py' --include='*.js' --include='*.ts' --include='*.swift' --include='*.plist' . 2>/dev/null; then
  ok "some update check or self-update in the code"
else no "no update check: users stay on old versions (and miss security fixes) unless they look"; fi
for f in "staged or timed rollout" "pull a bad release for everyone (yank)" "require an update from old versions" "message every user without a release" "beta channel users opt into"; do
  [ -f release.conf ] && grep -q '^SHIPCRATE_VERSION=' release.conf && { ok "$f"; continue; }
  wn "no $f"
done

# ---------- release pipeline hardening
h "Release pipeline hardening"
WFN=0; for f in .github/workflows/*.y*ml; do [ -f "$f" ] && WFN=$((WFN+1)); done
if [ $WFN = 0 ]; then nt "no GitHub workflows"
else
  NOPERM=$(for f in .github/workflows/*.y*ml; do [ -f "$f" ] && ! grep -q '^permissions:' "$f" && printf '%s ' "${f##*/}"; done)
  [ -z "$NOPERM" ] && ok "every workflow sets least-privilege permissions" || no "no top-level permissions: block in: $NOPERM"
  UNP=$(grep -hE '^\s*(-\s*)?uses:' .github/workflows/*.y*ml 2>/dev/null | grep -vE "uses: *(actions/|github/|\./)|@[0-9a-f]{40}" | sed -E 's/.*uses: *//; s/["'"'"']//g' | sort -u)
  [ -z "$UNP" ] && ok "third-party actions pinned to a commit" || no "$(printf '%s\n' "$UNP" | grep -c .) third-party action(s) not pinned to a commit: $(printf '%s\n' "$UNP" | head -3 | tr '\n' ' ')"
  grep -qs 'pull_request_target' .github/workflows/*.y*ml && no "pull_request_target in a workflow (runs untrusted code with secrets)"
  grep -qsE 'run:.*\$\{\{ *github\.event\.(issue|pull_request|comment|head_commit)' .github/workflows/*.y*ml && no "untrusted event text used inside run: (script injection)"
fi

# ---------- dependency advisories (if the tool is installed; read-only)
h "Dependency advisories"
adv() { # adv TOOL... : run it, report
  if out=$("$@" 2>&1); then ok "no known advisories ($1)"; else
    n=$(printf '%s\n' "$out" | grep -cE '^(ID|Crate|Vulnerability|│ *Package|Name) ' || true)
    no "advisories found by $1: $(printf '%s\n' "$out" | grep -E '^(ID:|Crate:|Title:)|GO-[0-9]{4}-|GHSA-|RUSTSEC-' | head -3 | tr -s ' ' | tr '\n' ' ')"; fi; }
case "$LANGS" in
  *rust*) if cargo audit --version >/dev/null 2>&1 && [ -f Cargo.lock ]; then adv cargo audit -q; else nt "rust: install cargo-audit to check (cargo install cargo-audit)"; fi ;;
esac
case "$LANGS" in *go*) if command -v govulncheck >/dev/null; then adv govulncheck ./...; else nt "go: install govulncheck to check"; fi ;; esac
case "$LANGS" in *node*) if [ -f package-lock.json ] && command -v npm >/dev/null; then adv npm audit --audit-level=high --omit=dev; else nt "node: needs package-lock.json and npm"; fi ;; esac
case "$LANGS" in *swift*) nt "swift: no standard advisory tool for SwiftPM/Xcode dependencies yet (check GitHub's Dependabot alerts)" ;; esac
case "$LANGS" in *python*) if command -v pip-audit >/dev/null && [ -f requirements.txt ]; then adv pip-audit -q -r requirements.txt; else nt "python: install pip-audit to check"; fi ;; esac

# ---------- what adopting shipcrate would do here
h "Adopting shipcrate here"
if [ -f release.conf ] && grep -q '^SHIPCRATE_VERSION=' release.conf; then nt "already uses shipcrate $(sed -n "s/^SHIPCRATE_VERSION='\(.*\)'.*/\1/p" release.conf): see shipcrate doctor"
else
  T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
  ( tar -cf - --exclude ./.git --exclude ./node_modules --exclude ./target . 2>/dev/null | (cd "$T" && tar -xf -) ) 2>/dev/null
  ( cd "$T" && git init -q 2>/dev/null; git -C "$T" remote add origin "https://github.com/${REPO:-owner/repo}" 2>/dev/null )
  ATYPE=cli; ls ./*.xcodeproj >/dev/null 2>&1 && ATYPE=app   # a Mac app (Xcode project), not a command-line tool
  L=$(sh "$KIT/bin/shipcrate" init "$T" --dry-run --yes --type "$ATYPE" --lang "$(printf '%s' "$LANGS" | awk '{print $1}')" --repo "${REPO:-owner/repo}" ${ATYPE:+$( [ "$ATYPE" = app ] && echo --bundle-id "$(sed -n 's/.*PRODUCT_BUNDLE_IDENTIFIER = \([^;]*\);.*/\1/p' ./*.xcodeproj/project.pbxproj 2>/dev/null | grep -v '\$' | head -1 | tr -d '"')" )} 2>&1 || true)
  NEW=$(printf '%s\n' "$L" | grep -c 'would write' || true); KEEP=$(printf '%s\n' "$L" | grep -c 'exists (would ask)' || true)
  BY=$(printf '%s\n' "$L" | sed -n 's/^  adopting: //p')
  [ -n "$BY" ] && nt "$BY"
  if [ "$NEW" = 0 ]; then
    no "couldn't simulate adopting: $(printf '%s\n' "$L" | grep -m1 -E '✗|shipcrate:|missing|must be' | sed 's/^ *//' | cut -c1-120)"
  else ok "adds $NEW file(s); changes none of yours ($KEEP existing file(s) kept as they are)"; fi
  CL=$(printf '%s\n' "$L" | sed -n 's/^  exists (would ask)  \(scripts\/[a-z-]*\.sh\)$/\1/p' | tr '\n' ' ')
  [ -n "$CL" ] && wn "your own ${CL% } share names with shipcrate's scripts: they stay yours, untouched; shipcrate's go beside them as scripts/shipcrate-NAME.sh and shipcrate's commands run those"
  [ -n "$PIPE$WF" ] && nt "your builds, file names, tags, Homebrew tap and changelog stay with ${PIPE:-your workflow}; no extra git tags"
  if [ -n "$TC" ]; then
    nt "Tauri's updater stays (no second one is added); shipcrate adds checksums, provenance, latest.json for your servers and webhook, audit and plan"
  elif grep -rqs SUFeedURL --include=Info.plist . 2>/dev/null; then
    nt "Sparkle stays your updater (no second one is added); shipcrate adds checksums, provenance, latest.json for your servers and webhook, and maps rollout / required updates onto your appcast"
  else nt "users get: update notices with the right upgrade command, checksums checked before install, rollout, yank, required updates, announcements, beta"; fi
  nt "try it without changing anything: shipcrate init --dry-run"
fi

h "Summary"
nt "$GOOD good · $WARN to consider · $BAD to fix"
exit 0
