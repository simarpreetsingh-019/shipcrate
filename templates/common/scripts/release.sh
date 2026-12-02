#!/bin/sh
# Publish {{PRODUCT}} version $1:
#   guardrails → quality gate → set version → build → checksum → manifest → GitHub release → Homebrew tap → webhook
#   sh scripts/release.sh 1.2.0 ["extra notes"] [--security] [--rollout 10] [--yes] [--dry-run]
#   sh scripts/release.sh auto                  the version scripts/changelog.sh suggests from your commits
#   sh scripts/release.sh 1.3.0-beta.1          a pre-release: only the beta channel gets it, Homebrew stays put
# --rollout N offers it to N% of users first (widen with scripts/rollout.sh; Homebrew follows at 100%).
# --rollout-days D grows it from 0% (or --rollout N) to 100% over D days on its own: no follow-up commands.
# Safety rules when shipcrate's own code or the updater changed since the last stable release:
#   a beta of this version first (--skip-beta), scripts/update-path-test.sh passed for this commit (--skip-update-test),
#   and a timed rollout (SAFE_ROLLOUT_DAYS in release.conf, default 7; --full-rollout to skip).
# Every file name the last release had must still be there, so older copies can always update (--allow-renamed-assets).
# --min-version X: copies older than X must update (saved as MIN_VERSION in release.conf; see scripts/min-version.sh).
# --trust-ci: when CI passed on this exact commit, skip re-running the whole gate locally (saves a full build + tests).
# --plan: what the release would do (guardrails, files per platform, manifest, rollout, channels, tap, webhook) in
#   seconds, without running the gate or building anything (`shipcrate plan`). Exit 1 if something would stop it.
# --dry-run builds and prints the notes but changes nothing. Asks before publishing unless --yes.
# Needs git and gh (`gh auth login`). Tokens never go in files: webhook settings come from the environment.
set -eu
cd "$(dirname "$0")/.."
. ./release.conf; . scripts/lib.sh
V=""; NOTES=""; FLAGS=""; YES=0; DRY=0; ROLLOUT=100; ROLLOUT_DAYS=""; NEXT=""
PLAN=0; STOPS=0; SET_MIN=0; SKIP_BETA=0; SKIP_UPT=0; FULL=0; RENAMED=0; TRUST_CI=0
for a in "$@"; do
  if [ "$NEXT" = rollout ]; then ROLLOUT="$a"; NEXT=""; continue; fi
  if [ "$NEXT" = days ]; then ROLLOUT_DAYS="$a"; NEXT=""; continue; fi
  if [ "$NEXT" = minv ]; then MIN_VERSION="${a#v}"; SET_MIN=1; NEXT=""; continue; fi
  case "$a" in
  --skip-beta) SKIP_BETA=1 ;; --skip-update-test) SKIP_UPT=1 ;; --full-rollout) FULL=1 ;; --allow-renamed-assets) RENAMED=1 ;; --trust-ci) TRUST_CI=1 ;;
  --yes|-y) YES=1 ;; --dry-run|-n) DRY=1 ;; --plan) PLAN=1; DRY=1 ;; --security) FLAGS="--security" ;; --rollout) NEXT=rollout ;; --rollout-days) NEXT=days ;; --min-version) NEXT=minv ;;
  -*) echo "unknown flag $a"; exit 2 ;;
  *) if [ -z "$V" ]; then V="${a#v}"; else NOTES="$a"; fi ;;
esac; done
[ -n "$V" ] || { sed -n '2,10p' "$0"; exit 2; }
if [ "$V" = auto ]; then V=$(sh scripts/changelog.sh --version) || exit 1; echo "→ Version from your commits: $V"; fi
case "$ROLLOUT" in ''|*[!0-9]*) echo "✗ --rollout takes a percent (1-100)"; exit 2 ;; esac
case "$ROLLOUT_DAYS" in ""|[1-9]|[1-9][0-9]) ;; *) echo "✗ --rollout-days takes 1-99"; exit 2 ;; esac
if [ -n "$ROLLOUT_DAYS" ] && [ "$ROLLOUT" = 100 ]; then ROLLOUT=0; fi
export ROLLOUT_DAYS
TAG="${TAG_PREFIX-v}$V"   # this project's tag style: v1.2.0, 16.0.1 (ripgrep), srgn-v0.14.4
if [ $SET_MIN = 1 ]; then
  printf '%s' "$MIN_VERSION" | grep -Eq '^[0-9]+(\.[0-9]+(\.[0-9]+)?)?(-[0-9A-Za-z.]+)?$' || { echo "✗ --min-version takes a version like 1.4.0"; exit 2; }
  ! ver_gt "$MIN_VERSION" "$V" || { echo "✗ --min-version $MIN_VERSION is newer than $V"; exit 2; }
fi
export MIN_VERSION="${MIN_VERSION:-}"
PRE=0; case "$V" in *-*) PRE=1 ;; esac
say() { printf '%s\n' "$*"; }
die() { say "✗ $*"; exit 1; }
# In a dry run, guardrail failures are reported but don't stop the preview.
guard() { if [ $DRY = 1 ]; then STOPS=$((STOPS+1)); say "• ($([ $PLAN = 1 ] && echo plan || echo dry run)) would stop: $*"; else die "$*"; fi; }

# A release bot (release-please, semantic-release, changesets) owns tagging and publishing here: plan only.
case "${RELEASE_BY:-shipcrate}" in release-please|semantic-release|changesets|release-plz)
  if [ $PLAN = 0 ] && [ $DRY = 0 ]; then
    die "$RELEASE_BY creates this project's releases: shipcrate doesn't tag or publish here. Merge its release PR (or let it run); .github/workflows/shipcrate-manifest.yml adds latest.json when the release is published. Rollout, yank, min-version and announce work as usual."
  fi ;;
esac
# One release at a time from this folder (two terminals or agents releasing at once would race).
if [ $DRY = 0 ]; then
  LOCK="$(git rev-parse --git-dir 2>/dev/null || echo .)/shipcrate-release.lock"; HOST=$(hostname 2>/dev/null || echo here)
  if [ -f "$LOCK" ]; then
    read -r OPID OHOST OVER < "$LOCK" || true
    if [ "$OHOST" = "$HOST" ] && kill -0 "$OPID" 2>/dev/null; then die "another release ($OVER, pid $OPID) is running from this folder"; fi
    say "• removing a stale release lock ($OVER, pid $OPID on $OHOST)"
  fi
  printf '%s %s %s\n' "$$" "$HOST" "$V" > "$LOCK"; trap 'rm -f "$LOCK"' EXIT; trap 'rm -f "$LOCK"; exit 130' INT TERM
fi

say "→ Guardrails"
echo "$V" | grep -Eq '^[0-9]+(\.[0-9]+(\.[0-9]+)?)?(-[0-9A-Za-z.-]+)?$' || die "version must look like 1.2.3, 1.2.3-beta.1 or (calendar) 26.11"
command -v gh >/dev/null || guard "install the GitHub CLI (brew install gh / winget install GitHub.cli) and run gh auth login"
timed 20 gh auth status >/dev/null 2>&1 || guard "gh isn't signed in (or didn't answer in 20 s): run gh auth status"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists"
LAST=$(release_tags recent | while read -r t; do echo "$t"; done | {
  best=""; while read -r t; do if [ -z "$best" ] || ver_gt "$t" "$best"; then best=$t; fi; done; echo "$best"; })   # skips moving tags like v1, and an old numbering (flyctl)
if [ -n "$LAST" ] && ! ver_gt "$V" "$(tag_version "$LAST")"; then die "$V isn't newer than the last release ($LAST)"; fi
DECL=$(declared_version || true)
[ -n "$DECL" ] && ver_gt "$DECL" "$V" && guard "$V is older than the version the project declares ($DECL): users would be offered a downgrade"
[ -z "$(git status --porcelain)" ] || guard "commit or stash your changes first"
BRANCH=$(git rev-parse --abbrev-ref HEAD)
DEFAULT=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##'); DEFAULT=${DEFAULT:-main}
[ "$BRANCH" = "$DEFAULT" ] || guard "release from $DEFAULT (you're on $BRANCH)"
timed 30 git fetch -q origin "$BRANCH" 2>/dev/null && [ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/$BRANCH" 2>/dev/null)" ] && guard "$BRANCH differs from origin/$BRANCH: pull or push first"
grep -Eq "^## \[?v?$V\]?([ ]|$)" CHANGELOG.md 2>/dev/null || guard "CHANGELOG.md has no '## [$V]' section (it becomes \"What's new\"). Write one from your commits: sh scripts/changelog.sh --write"
if [ "${ALLOW_NO_CI:-}" != 1 ]; then
  CI=$(timed 30 gh run list --commit "$(git rev-parse HEAD)" --workflow ci.yml --json conclusion -q '.[0].conclusion' 2>/dev/null || true)
  [ "$CI" = success ] || guard "CI hasn't passed for this commit (status: ${CI:-none}). Push and wait, or ALLOW_NO_CI=1 for a first release"
fi

# --- Safety rules for releases that change shipcrate's code or the updater
LAST_STABLE=$(release_tags stable | head -1)
SC=""
if [ -n "$LAST_STABLE" ]; then
  MARKED=$(grep -rls 'shipcrate:public-key' --include='*.rs' --include='*.py' --include='*.js' --include='*.ts' --include='*.swift' . 2>/dev/null | grep -v node_modules | sed 's#^\./##' || true)
  SC=$(git diff --name-only "$LAST_STABLE"..HEAD -- updater scripts tests/shipcrate $MARKED 2>/dev/null | tr '\n' ' ')
  [ "$(git show "$LAST_STABLE:release.conf" 2>/dev/null | grep '^SHIPCRATE_VERSION=')" != "$(grep '^SHIPCRATE_VERSION=' release.conf)" ] && SC="$SC release.conf(SHIPCRATE_VERSION)"
fi
# Do installed copies update themselves? Yes if the last stable release was made with shipcrate (release.conf at that
# tag) or its code already had an updater of its own (source reading latest.json or GitHub's latest release, as
# Thermo's did before shipcrate). A project adopting shipcrate without one has no update path to protect yet.
HAS_COPIES=0
if [ -n "$LAST_STABLE" ]; then
  if git cat-file -e "$LAST_STABLE:release.conf" 2>/dev/null \
     || git grep -qE 'latest\.json|releases/latest' "$LAST_STABLE" -- '*.swift' '*.rs' '*.py' '*.js' '*.ts' '*.go' ':!updater/' ':!scripts/' ':!tests/' 2>/dev/null
  then HAS_COPIES=1
  else say "• $LAST_STABLE has no updater: this is the first release with update checks (no installed copies to protect yet)"; fi
fi
if [ -n "$SC" ] && [ $PRE = 0 ] && [ $HAS_COPIES = 1 ]; then
  say "• shipcrate's code or the updater changed since $LAST_STABLE: $SC"
  if [ $SKIP_BETA = 0 ] && [ -z "$(git tag -l "$TAG-*")" ]; then
    guard "release a beta of this version to testers first: sh scripts/release.sh $V-beta.1   (or --skip-beta)"
  fi
  OK=$(cat "$(git rev-parse --git-dir)/shipcrate-update-path-ok" 2>/dev/null || true)
  if [ $SKIP_UPT = 0 ] && [ "${OK%% *}" != "$(git rev-parse HEAD)" ]; then
    guard "prove old copies update to this one first: sh scripts/update-path-test.sh $V   (or --skip-update-test)"
  fi
  if [ $FULL = 0 ] && [ "$ROLLOUT" = 100 ] && [ -z "$ROLLOUT_DAYS" ]; then
    ROLLOUT_DAYS="${SAFE_ROLLOUT_DAYS:-7}"; ROLLOUT=0; export ROLLOUT_DAYS
    say "• safe rollout: 0% → 100% over $ROLLOUT_DAYS days (--full-rollout to send it to everyone now)"
  fi
fi
# Every download name the last release had must still exist (older updaters and installers look for them).
# (Only when shipcrate builds the release: with your own pipeline it decides the files, and plan checks ours exist.)
if [ -n "$LAST_STABLE" ] && [ $RENAMED = 0 ] && [ "${RELEASE_BY:-shipcrate}" = shipcrate ] && command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
  WANT=""; for t in $TARGETS; do a=$(asset_for "$t"); WANT="$WANT $a $a.sha256"; done
  for n in $(gh release view "$LAST_STABLE" --repo "$REPO" --json assets -q '.assets[].name' 2>/dev/null); do
    case "$n" in *"$(tag_version "$LAST_STABLE")"*) continue ;; esac   # a name with the version in it changes every release: nothing depends on it
    case "$n" in *.tar.gz|*.tgz|*.zip|*.tar.gz.sha256|*.zip.sha256|*.tgz.sha256) case " $WANT " in *" $n "*) ;; *) guard "$LAST_STABLE had $n, but this release won't: older copies would break (--allow-renamed-assets if you really mean it)" ;; esac ;; esac
  done
fi

if [ $PLAN = 1 ]; then
  row() { printf '  %-13s %s\n' "$1" "$2"; }
  say ""; say "──── Plan: $PRODUCT $V ($([ $PRE = 1 ] && echo pre-release || echo stable)) ────"
  row Version "$V${LAST:+ (last release $LAST)}${NOTES:+ · extra notes given}"
  if [ $TRUST_CI = 1 ] && [ "${CI:-}" = success ]; then row Gate "skipped: CI passed on $(git rev-parse --short HEAD) (--trust-ci)"
  else row Gate "sh scripts/check.sh --release$([ "${CI:-}" = success ] && echo '  (CI passed: --trust-ci would skip it)')"; fi
  row "Set ver" "$(case "${VERSION_CMD:-auto}" in (:) echo "from the tag at build time (nothing to write)" ;; (auto) echo "auto: $V into $(ls Cargo.toml pyproject.toml package.json 2>/dev/null | tr '\n' ' ')" ;; (*) echo "$VERSION_CMD" ;; esac)"
  [ "$ASSET" = none ] && row Downloads "none on the release (installs come from your package registry): latest.json carries update notices only"
  [ "$ASSET" = none ] || for t in $TARGETS; do a=$(asset_for "$t")
    if [ "$BUILD_WHERE" = local ]; then case "$t" in any|macos|"$(host_target)") w="built here: $BUILD_CMD" ;; *) w="skipped here (not this machine's platform)" ;; esac
    elif [ "${RELEASE_BY:-shipcrate}" != shipcrate ]; then w="built by $RELEASE_BY"
    else w="built in CI (.github/workflows/release.yml)"; fi
    if [ "${RELEASE_BY:-shipcrate}" = shipcrate ]; then row "$t" "$a + $a.sha256 · $w"; else row "$t" "$a · $w"; fi
  done
  F="SHA256SUMS, latest.json"; grep -q "^PUBLIC_KEY='[A-Za-z0-9+/=]\{40,\}'" release.conf && F="$F + latest.json.sig (signed updates)"
  if [ "${RELEASE_BY:-shipcrate}" != shipcrate ] && [ -n "$LAST_STABLE" ] && [ "$ASSET" != none ]; then   # ASSET must match what their pipeline publishes
    have=$(gh release view "$LAST_STABLE" --repo "$REPO" --json assets -q '.assets[].name' 2>/dev/null || true)
    if [ -n "$have" ]; then
      for t in $TARGETS; do n=$(V="$(tag_version "$LAST_STABLE")" asset_for "$t")
        printf '%s\n' "$have" | while IFS= read -r h; do case "$h" in $n) echo y ;; esac; done | grep -q y || guard "ASSET doesn't match $RELEASE_BY's file names: $LAST_STABLE has no $n (see its files: gh release view $LAST_STABLE)"; done
    fi
  fi
  [ "${RELEASE_BY:-shipcrate}" = shipcrate ] || row "Built by" "$RELEASE_BY (your pipeline); shipcrate-manifest writes latest.json from its files"
  row Release "github.com/$REPO/releases/tag/$TAG$([ $PRE = 1 ] && echo ' (marked pre-release)')"
  if [ "${RELEASE_BY:-shipcrate}" = shipcrate ]; then row Files "$F; CI adds an SBOM, Sigstore signatures and a provenance attestation"
  else row Files "your pipeline's files as they are; shipcrate-manifest adds latest.json$(grep -q "^PUBLIC_KEY='[A-Za-z0-9+/=]\{40,\}'" release.conf && echo ' (+ .sig)') and SHA256SUMS if there's no checksum list"; fi
  row Notes "CHANGELOG.md '## [$V]'$( [ -n "$CREDIT" ] && echo " + credit line")"
  if [ $PRE = 1 ]; then RO="beta channel only (stable users and Homebrew stay put)"
  elif [ -n "$ROLLOUT_DAYS" ]; then RO="$ROLLOUT% → 100% over $ROLLOUT_DAYS days, on each client by itself"
  elif [ "$ROLLOUT" -lt 100 ]; then RO="$ROLLOUT% of copies; widen with scripts/rollout.sh"
  else RO="everyone, now"; fi
  row Rollout "$RO"
  row Security "$([ -n "$FLAGS" ] && echo 'yes: every copy is told, whatever the rollout' || echo no)"
  row Required "$([ -n "$MIN_VERSION" ] && echo "copies before $MIN_VERSION must update$([ $SET_MIN = 1 ] && echo ' (new: saved to release.conf)')" || echo none)"
  row Beta "$([ "${RELEASE_BY:-shipcrate}" = shipcrate ] && echo 'channel/beta.json updated (beta users get every release)' || echo "beta.json on the $LIVE_BRANCH branch (no extra git tag)")"
  row "Live data" "$([ "$(live_mode)" = branch ] && echo "immutable releases: rollout, announcements, yank and beta live on the $LIVE_BRANCH branch" || echo "latest.json in the release (rollout, announce and yank re-upload it)")"
  if [ "$TAP_REPO" = none ]; then TP="none (TAP_REPO=none)"
  elif [ $PRE = 1 ]; then TP="$TAP_REPO unchanged (pre-release)"
  elif [ -z "$ROLLOUT_DAYS" ] && [ "$ROLLOUT" -lt 100 ]; then TP="$TAP_REPO bumped when the rollout reaches 100%"
  else TP="$TAP_REPO bumped to $V"
    # a handwritten multi-platform formula is left alone by tap.sh (see there): say so now
    set -- $TARGETS
    if [ $# -gt 1 ] && command -v gh >/dev/null; then
      FB=$(gh api -H "Accept: application/vnd.github.raw" "repos/$TAP_REPO/contents/$TAP_FILE" 2>/dev/null || true)
      [ -n "$FB" ] && ! printf '%s' "$FB" | grep -q '# shipcrate:' && TP="$TAP_REPO/$TAP_FILE is your own formula: left alone (update it yourself, or let shipcrate own it)"
    fi
  fi
  row Homebrew "$TP"
  row Webhook "$([ -n "${RELEASE_WEBHOOK_URL:-}" ] && echo "POST release event to $(printf '%s' "$RELEASE_WEBHOOK_URL" | sed 's#^\(https*://[^/]*\).*#\1#')/…" || echo 'none (RELEASE_WEBHOOK_URL not set here)')"
  say ""
  if [ $STOPS = 0 ]; then say "✓ Ready. Next: sh scripts/release.sh $V --dry-run (full build), then without --dry-run."
  else say "✗ $STOPS thing(s) above would stop this release."; exit 1; fi
  exit 0
fi

if [ $TRUST_CI = 1 ] && [ "${CI:-}" = success ]; then
  # CI already ran the gate on this exact commit: don't build and test it all again here.
  say "→ Quality gate: CI passed on $(git rev-parse --short HEAD), not re-running it here (--trust-ci)"
  [ -z "$(git status --porcelain)" ] || guard "commit or stash your changes first"
  [ -f SECURITY.md ] || guard "SECURITY.md is missing"
else
  [ $TRUST_CI = 1 ] && say "• --trust-ci: CI hasn't passed on this commit, so the gate runs here"
  say "→ Quality gate (release mode: security checks are required, not optional)"
  [ "${CI:-}" = success ] && say "  (CI already passed on this commit: --trust-ci skips this local re-run)"
  sh scripts/check.sh --release || guard "the gate failed: fix it before releasing"
fi

[ -n "$MIN_VERSION" ] && say "• required update: copies older than $MIN_VERSION must update (MIN_VERSION)"
say "→ Setting version $V"
export V; [ $DRY = 1 ] || set_project_version

if [ "$BUILD_WHERE" = local ]; then
  say "→ Building"
  rm -f dist/*.sha256
  for t in $TARGETS; do
    case "$t" in any|macos|"$(host_target)") sh scripts/build-release.sh "$t" ;; *) say "• $t: built only in CI (BUILD_WHERE=ci); skipped here" ;; esac
  done
fi
mkdir -p dist
sh scripts/release-notes.sh "$V" "$NOTES" $FLAGS > dist/notes.md
say ""; say "──── Release notes for $TAG ────"; cat dist/notes.md; say "───────────────────────────────"
if [ $DRY = 1 ]; then
  [ "$BUILD_WHERE" = local ] && ROLLOUT=$ROLLOUT sh scripts/manifest.sh "$V" $FLAGS >/dev/null && say "Manifest preview: dist/latest.json"
  say "Dry run: nothing was committed, tagged, pushed or published."; exit 0
fi
if [ $YES = 0 ]; then
  printf 'Publish %s %s to github.com/%s%s? [y/N] ' "$PRODUCT" "$V" "$REPO" "$([ "$TAP_REPO" = none ] || echo " and bump $TAP_REPO")"
  read -r ok; case "$ok" in y|Y|yes) ;; *) die "cancelled, nothing published (version files were edited: git checkout . to undo)";; esac
fi

if [ $SET_MIN = 1 ]; then   # keep the minimum for later releases (and for CI, which builds from this commit)
  if grep -q '^MIN_VERSION=' release.conf; then sed "s/^MIN_VERSION=.*/MIN_VERSION='$MIN_VERSION'/" release.conf > release.conf.tmp && mv release.conf.tmp release.conf
  else printf "# Required update: copies older than this must update (scripts/min-version.sh). Empty = none.\nMIN_VERSION='%s'\n" "$MIN_VERSION" >> release.conf; fi
fi
git add -A && (git commit -qm "Release $V" || true)
git tag -a "$TAG" -m "$PRODUCT $V"
git push -q && git push -q origin "$TAG"

if [ "$BUILD_WHERE" = local ]; then
  ROLLOUT=$ROLLOUT sh scripts/manifest.sh "$V" $FLAGS
  set --; for f in dist/*; do case "$f" in dist/notes.md) ;; *) set -- "$@" "$f" ;; esac; done
  if [ $PRE = 1 ]; then set -- "$@" --prerelease; fi
  gh release create "$TAG" "$@" --repo "$REPO" --title "$PRODUCT $V" --notes-file dist/notes.md
  [ $PRE = 0 ] && [ "$(live_mode)" = branch ] && { live_put dist/latest.json latest.json && say "✓ live manifest on the $LIVE_BRANCH branch (immutable releases)"; }
  sh scripts/channel.sh dist/latest.json || true
  sh scripts/notify.sh || true
else
  WAITF=SHA256SUMS; BY="CI is building $TAG on every target (.github/workflows/release.yml)"
  case "${RELEASE_BY:-shipcrate}" in shipcrate) ;; *) WAITF=latest.json; BY="${RELEASE_BY} is building and publishing $TAG; shipcrate-manifest adds latest.json" ;; esac
  say "→ $BY; waiting for the release…"
  i=0; rm -f "dist/$WAITF"
  until gh release download "$TAG" --repo "$REPO" --pattern "$WAITF" --dir dist --clobber >/dev/null 2>&1; do
    i=$((i+1)); [ $i -lt 120 ] || die "the release workflow didn't publish in 30 min: check the Actions tab, then bump the tap by hand"
    sleep 15
  done
fi

if [ "$BUILD_WHERE" != local ] && { [ "$ROLLOUT" -lt 100 ] || [ -n "$ROLLOUT_DAYS" ]; }; then sh scripts/rollout.sh "$ROLLOUT" --yes ${ROLLOUT_DAYS:+--days "$ROLLOUT_DAYS"}; fi
if [ $PRE = 1 ]; then say "• pre-release: beta channel only; Homebrew and stable users stay on the current version"
elif [ -n "$ROLLOUT_DAYS" ]; then say "• timed rollout: $ROLLOUT% → 100% over $ROLLOUT_DAYS days, on its own. Homebrew is updated now (its users choose when to upgrade)."; sh scripts/tap.sh "$V"
elif [ "$ROLLOUT" -lt 100 ]; then say "• staged rollout at $ROLLOUT%: Homebrew follows when you run scripts/rollout.sh 100"
else sh scripts/tap.sh "$V"; fi
say "✓ Released $PRODUCT $V: https://github.com/$REPO/releases/tag/$TAG"
say "  Verify: gh attestation verify <file> --repo $REPO"
