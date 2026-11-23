#!/bin/sh
# Publish a manifest to the beta channel: https://github.com/OWNER/REPO/releases/download/channel/beta.json
# Beta users (<NAME>_CHANNEL=beta, or the app's beta setting) read this instead of the stable latest.json.
# Every release, stable or beta, updates it, so beta users always get the newest of both.
#   sh scripts/channel.sh dist/latest.json
set -eu
cd "$(dirname "$0")/.."
. ./release.conf; . scripts/lib.sh
M="${1:?usage: channel.sh <latest.json>}"
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
cp "$M" "$W/beta.json"
[ -f "$M.sig" ] && cp "$M.sig" "$W/beta.json.sig"   # same bytes, same signature
if ! gh release view channel --repo "$REPO" >/dev/null 2>&1; then
  gh release create channel --repo "$REPO" --prerelease --title "Update channels" \
    --notes "Pointers for the beta update channel (beta.json). Not a release: download from the real releases." >/dev/null
fi
if [ "${RELEASE_BY:-shipcrate}" != shipcrate ]; then
  # adopted pipelines: beta.json lives on the shipcrate-channel branch only (no "channel" release, so no git tag that
  # could become `git describe --tags` for their builds)
  live_put "$W/beta.json" beta.json && echo "✓ beta channel updated ($LIVE_BRANCH branch)"
elif [ "$(live_mode)" = branch ]; then
  # immutable releases: beta.json in the channel release is a fixed pointer to the editable copy on the branch
  live_put "$W/beta.json" beta.json || exit 1
  if ! gh release download channel --repo "$REPO" --pattern beta.json --output - 2>/dev/null | grep -q '"live"'; then
    mkdir -p "$W/stub"
    printf '{\n  "schema": 1,\n  "name": %s,\n  "live": "%s"\n}\n' "$(printf '%s' "$PRODUCT" | json_string)" "$(live_url beta.json)" > "$W/stub/beta.json"
    sh scripts/sign.sh "$W/stub/beta.json" >/dev/null 2>&1 || true
    gh release upload channel "$W"/stub/beta.json* --repo "$REPO" --clobber >/dev/null 2>&1 \
      || echo "• couldn't point channel/beta.json at the branch (the channel release is immutable too?): beta testers keep the old beta.json"
  fi
  echo "✓ beta channel updated ($LIVE_BRANCH branch)"
else
  gh release upload channel "$W"/beta.json* --repo "$REPO" --clobber && echo "✓ beta channel updated"
fi
