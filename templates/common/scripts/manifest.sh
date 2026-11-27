#!/bin/sh
# Write dist/latest.json: the update manifest that the installers, the in-app/CLI updaters and your own servers read.
# Published with every release, so its stable URL is https://github.com/OWNER/REPO/releases/latest/download/latest.json
#   [ROLLOUT=N] [ROLLOUT_DAYS=D] sh scripts/manifest.sh <version> [--security]      (reads dist/*.sha256 and dist/notes.md)
# Optional keys added later by other scripts: "rollout" (rollout.sh), "announcement" (announce.sh), "yanked" (yank.sh).
# "min_version" comes from MIN_VERSION in release.conf (min-version.sh): older copies must update.
set -eu
cd "$(dirname "$0")/.."
_MV="${MIN_VERSION:-}"; _IR="${IMMUTABLE_RELEASES:-}"   # the environment (release.sh, tests) wins over release.conf
. ./release.conf; . scripts/lib.sh
IMMUTABLE_RELEASES="${_IR:-${IMMUTABLE_RELEASES:-auto}}"
MIN_VERSION="${_MV:-${MIN_VERSION:-}}"
V="${1:?usage: manifest.sh <version> [--security]}"; SEC=false; [ "${2:-}" = --security ] && SEC=true
grep -qi '\[security\]' dist/notes.md 2>/dev/null && SEC=true
TG="${TAG_PREFIX-v}$V"   # the git tag (TAG_PREFIX: "v", or e.g. "srgn-v" for tools that prefix the package name)
BASE="https://github.com/$REPO/releases/download/$TG"
{
  printf '{\n  "schema": 1,\n  "name": %s,\n  "version": "%s",\n  "tag": "%s",\n' "$(printf '%s' "$PRODUCT" | json_string)" "$V" "$TG"
  printf '  "published": "%s",\n  "security": %s,\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SEC"
  # staged rollout: only N% of copies are offered the update (ROLLOUT=N); 100 = everyone
  case "${ROLLOUT:-100}" in 100|"") ;; *) printf '  "rollout": %s,\n' "$ROLLOUT" ;; esac
  # timed rollout: grows to 100% over N days on each client (ROLLOUT_DAYS=N), starting at ROLLOUT (default 0)
  case "${ROLLOUT_DAYS:-}" in ""|0) ;; *[!0-9]*) echo "ROLLOUT_DAYS must be a number" >&2; exit 2 ;; *) printf '  "rollout_days": %s,\n' "$ROLLOUT_DAYS" ;; esac
  MV="${MIN_VERSION:-}"; MV="${MV#v}"
  if [ -n "$MV" ]; then
    printf '%s' "$MV" | grep -Eq '^[0-9]+(\.[0-9]+(\.[0-9]+)?)?(-[0-9A-Za-z.]+)?$' || { echo "MIN_VERSION isn't a version: $MV" >&2; exit 2; }
    ! ver_gt "$MV" "$V" || { echo "MIN_VERSION $MV is newer than this release $V" >&2; exit 2; }
    printf '  "min_version": "%s",\n' "$MV"
  fi
  # immutable releases: this file can't change later, so point apps at the editable copy (shipcrate-channel branch)
  [ "$(live_mode)" = branch ] && printf '  "live": "%s",\n' "$(live_url latest.json)"
  printf '  "page": "https://github.com/%s/releases/tag/%s",\n' "$REPO" "$TG"
  printf '  "notes": %s,\n  "assets": {' "$( (cat dist/notes.md 2>/dev/null || true) | json_string)"
  sep=""
  for t in $TARGETS; do
    a=$(dist_asset "$t")   # a * name resolves to the one file there
    [ -n "$a" ] && [ -f "dist/$a.sha256" ] || continue
    printf '%s\n    "%s": { "name": "%s", "url": "%s/%s", "sha256": "%s" }' "$sep" "$t" "$a" "$BASE" "$a" "$(cut -d' ' -f1 "dist/$a.sha256")"
    sep=","
  done
  printf '\n  }\n}\n'
} > dist/latest.json
[ -n "$sep" ] || [ "$ASSET" = none ] || { echo "✗ no dist/<asset>.sha256 files for TARGETS='$TARGETS'"; exit 1; }
if ls dist/*.sha256 >/dev/null 2>&1; then (cd dist && cat ./*.sha256 > SHA256SUMS); else : > dist/SHA256SUMS; fi
sh scripts/sign.sh dist/latest.json >/dev/null   # signed updates (if PUBLIC_KEY is set): dist/latest.json.sig
echo "✓ dist/latest.json, dist/SHA256SUMS"
