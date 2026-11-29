#!/bin/sh
# latest.json for a release that another pipeline published (dist, GoReleaser or your own workflow; RELEASE_BY in
# release.conf). Run by .github/workflows/shipcrate-manifest.yml when the release is published, or by hand:
#   sh scripts/adopt-manifest.sh v1.2.0 [--no-upload]
# Waits (up to WAIT_MINUTES, default 40) until every file in ASSET for TARGETS is on the release, downloads each one,
# checks it against the release's own .sha256 or checksum list (checksums.txt, SHA256SUMS) when there is one, writes dist/latest.json (signed if signed updates are
# on) and SHA256SUMS, and uploads them. Then the beta channel and your webhook, like a shipcrate release.
set -eu
cd "$(dirname "$0")/.."
. ./release.conf; . scripts/lib.sh
TAG="${1:?usage: adopt-manifest.sh <tag> [--no-upload]}"; UPLOAD=1; [ "${2:-}" = --no-upload ] && UPLOAD=0
V="${TAG#"${TAG_PREFIX-v}"}"; export V   # srgn-v0.14.4 with TAG_PREFIX=srgn-v → 0.14.4
die() { echo "✗ $*"; exit 1; }
PRE=0; case "$V" in *-*) PRE=1 ;; esac
# matching PATTERN: the release files that match (a * pattern), leaving out checksum and signature files
matching() { printf '%s\n' "$have" | while IFS= read -r h; do
  case "$h" in *.sha256|*.sig|*.pem|*.asc) continue ;; esac
  case "$h" in $1) echo "$h" ;; esac; done; }
set -f   # names may hold * (matched against the release's files, never against local files)
WANT=""; [ "$ASSET" = none ] || for t in $TARGETS; do WANT="$WANT $(asset_for "$t")"; done   # none: notices only (npm, PyPI…)
echo "→ $TAG: ${WANT:+waiting for$WANT}${WANT:-no downloads (ASSET=none): update notices only}"
i=0; max=$(( ${WAIT_MINUTES:-40} * 4 ))
while :; do
  have=$(gh release view "$TAG" --repo "$REPO" --json assets -q '.assets[].name' 2>/dev/null || true)
  missing=""; RES=""; [ -n "$WANT" ] || break
  for a in $WANT; do   # a name with * (music-rpc-*-aarch64-apple-darwin.zip) must match exactly one file
    m=$(matching "$a")
    [ "$(printf '%s\n' "$m" | grep -c .)" = 1 ] && RES="$RES $m" || missing="$missing $a"
  done
  [ -z "$missing" ] && { WANT=${RES# }; break; }
  i=$((i+1))
  [ $i -lt $max ] || [ -n "$(printf '%s' "$have" | tr -d '[:space:]')" ] || die "$TAG has no files at all: your pipeline didn't publish downloads for this release (nothing for latest.json to point at)"
  [ $i -lt $max ] || die "these files never appeared on $TAG:$missing (ASSET in release.conf must match the names your pipeline publishes: {target} {triple} {tag})"
  sleep 15
done
# only shipcrate's own files in dist/ (a project may keep its own build output there)
mkdir -p dist && rm -rf dist/dl && rm -f dist/*.sha256 dist/latest.json dist/latest.json.sig dist/SHA256SUMS dist/notes.md && mkdir -p dist/dl
# one checksum list for all files (GoReleaser's NAME_VERSION_checksums.txt, SHA256SUMS, dist's sha256.sum)
LIST=$(printf '%s\n' "$have" | grep -E '(checksums\.txt|^SHA256SUMS|^sha256\.sum)$' | head -1 || true)
[ -n "$LIST" ] && gh release download "$TAG" --repo "$REPO" --pattern "$LIST" --output dist/dl/sums.txt --clobber >/dev/null 2>&1 || LIST=""
for a in $WANT; do
  gh release download "$TAG" --repo "$REPO" --pattern "$a" --dir dist/dl --clobber >/dev/null
  sum=$( (shasum -a 256 "dist/dl/$a" 2>/dev/null || sha256sum "dist/dl/$a") | cut -d' ' -f1)
  if printf '%s\n' "$have" | grep -qxF "$a.sha256"; then   # the pipeline's own checksum must agree
    gh release download "$TAG" --repo "$REPO" --pattern "$a.sha256" --dir dist/dl --clobber >/dev/null
    # (the hash anywhere in the file: "HASH  name", or CertUtil's three lines with CRLF, as ripgrep's Windows builds)
    [ "$(tr -d '\r' < "dist/dl/$a.sha256" | grep -oiE '(^|[^0-9a-f])[0-9a-f]{64}([^0-9a-f]|$)' | grep -oiE '[0-9a-f]{64}' | head -1 | tr 'A-F' 'a-f')" = "$sum" ] || die "$a doesn't match the release's own $a.sha256: not publishing a manifest"
  fi
  if [ -n "$LIST" ] && grep -qE "[[:space:]]\*?$a\$" dist/dl/sums.txt; then
    want=$(grep -E "[[:space:]]\*?$a\$" dist/dl/sums.txt | head -1 | cut -d' ' -f1 | tr 'A-F' 'a-f')
    # (caddy's checksums.txt holds SHA-512: 128 hex digits)
    if [ ${#want} = 128 ]; then got=$( (shasum -a 512 "dist/dl/$a" 2>/dev/null || sha512sum "dist/dl/$a") | cut -d' ' -f1); else got=$sum; fi
    [ "$want" = "$got" ] || die "$a doesn't match the release's $LIST: not publishing a manifest"
  fi
  echo "$sum  $a" > "dist/$a.sha256"
done
gh release view "$TAG" --repo "$REPO" --json body -q .body > dist/notes.md 2>/dev/null || : > dist/notes.md
sh scripts/manifest.sh "$V"
rm -rf dist/dl
[ $UPLOAD = 1 ] || { echo "✓ dist/latest.json (not uploaded: --no-upload)"; exit 0; }
up="dist/latest.json"; [ -f dist/latest.json.sig ] && up="$up dist/latest.json.sig"
[ -s dist/SHA256SUMS ] && { printf '%s\n' "$have" | grep -qxF SHA256SUMS || up="$up dist/SHA256SUMS"; }
gh release upload "$TAG" $up --repo "$REPO" --clobber
[ $PRE = 0 ] && [ "$(live_mode)" = branch ] && live_put dist/latest.json latest.json
sh scripts/channel.sh dist/latest.json || true
sh scripts/notify.sh || true
echo "✓ $TAG: latest.json published for$WANT"
