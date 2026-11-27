#!/bin/sh
# shipcrate-installer: 1   (this marker lets shipcrate's tests know this is its installer; keep it if you edit)
# HelloShip installer for macOS and Linux (Windows: install.ps1). Reads the release manifest, downloads the file
# for this machine, checks it, installs it.
#
#   curl -fsSL https://raw.githubusercontent.com/you/HelloShip/main/install.sh -o install.sh
#   less install.sh      # read it first: it's short
#   sh install.sh
#
# Checks before anything is installed:
#   1. the SHA-256 of the download matches the checksum in the release manifest
#   2. if the GitHub CLI is installed: the build attestation proves you/HelloShip published it
#   3. app: the code signature is intact and the bundle ID is com.example.helloship
# Options (environment): INSTALL_DIR=…  VERSION=1.2.3 (default: latest)  MANIFEST_URL=… (a mirror you trust)
set -eu
REPO='you/HelloShip'; TYPE='app'; NAME='HelloShip'; BINARY='helloship'; BUNDLE_ID='com.example.helloship'
say() { printf '%s\n' "$*"; }
fail() { say "✗ $*"; say "  Nothing was installed."; exit 1; }
sha256() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -d' ' -f1; }
case "$(uname -s)" in Darwin) OS=macos ;; Linux) OS=linux ;; *) fail "unsupported system $(uname -s) (on Windows use install.ps1)" ;; esac
case "$(uname -m)" in arm64|aarch64) ARCH=arm64 ;; x86_64|amd64) ARCH=x64 ;; *) fail "unsupported CPU $(uname -m)" ;; esac

if [ -n "${VERSION:-}" ]; then DEFAULT="https://github.com/$REPO/releases/download/v${VERSION#v}/latest.json"
else DEFAULT="https://github.com/you/HelloShip/releases/latest/download/latest.json"; fi
MANIFEST_URL="${MANIFEST_URL:-$DEFAULT}"
TMP=$(mktemp -d); trap 'rm -rf "${TMP:?}"' EXIT
say "→ Reading the $NAME release manifest…"
curl -fsSL --proto '=https,file' "$MANIFEST_URL" -o "$TMP/latest.json" || fail "couldn't read $MANIFEST_URL"
TAG=$(sed -n 's/^ *"tag": *"\([^"]*\)".*/\1/p' "$TMP/latest.json" | head -1)
pick() { grep -E "^ *\"$1\": *\{" "$TMP/latest.json" | head -1; }
MUSL=""; [ "$OS" = linux ] && ls /lib/ld-musl-* >/dev/null 2>&1 && MUSL=1   # Alpine and other musl systems
LINE=""; [ -n "$MUSL" ] && LINE=$(pick "linux-musl-$ARCH")
[ -n "$LINE" ] || LINE=$(pick "$OS-$ARCH"); [ -n "$LINE" ] || LINE=$(pick "$OS"); [ -n "$LINE" ] || LINE=$(pick any)
# Apple silicon with only an Intel build (mcfly): it runs through Rosetta
if [ -z "$LINE" ] && [ "$OS-$ARCH" = macos-arm64 ] && LINE=$(pick macos-x64) && [ -n "$LINE" ]; then
  arch -x86_64 /usr/bin/true 2>/dev/null || fail "release $TAG has only an Intel Mac build, which needs Rosetta: softwareupdate --install-rosetta, then run this again."
  say "• no Apple silicon build in this release: installing the Intel one, which runs through Rosetta"
fi
[ -n "$LINE" ] || fail "release $TAG has no build for $OS-$ARCH."
field() { printf '%s' "$LINE" | sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p"; }
ASSET=$(field name); URL=$(field url); EXPECTED=$(field sha256)
printf '%s' "$EXPECTED" | grep -Eq '^[0-9a-f]{64}$' || fail "the manifest has no valid checksum."
case "$ASSET" in */*|..*|"") fail "bad file name in the manifest." ;; esac
# Downloads come from this project's GitHub releases, unless you chose a MANIFEST_URL yourself.
[ "$MANIFEST_URL" = "$DEFAULT" ] && case "$URL" in "https://github.com/$REPO/releases/download/"*) ;; *) fail "unexpected download location: $URL" ;; esac

say "→ Downloading $NAME $TAG ($ASSET)…"
curl -fsSL --proto '=https,file' "$URL" -o "$TMP/$ASSET" || fail "download failed."
ACTUAL=$(sha256 "$TMP/$ASSET")
[ "$EXPECTED" = "$ACTUAL" ] || fail "checksum mismatch: the download doesn't match the release."
say "✓ Checksum matches the release ($ACTUAL)"
if command -v gh >/dev/null 2>&1 && [ "$MANIFEST_URL" = "$DEFAULT" ]; then
  if gh attestation verify "$TMP/$ASSET" --repo "$REPO" >/dev/null 2>&1; then say "✓ GitHub attestation: published by $REPO"
  else say "• GitHub attestation not checked (none for this release, or gh isn't signed in)"; fi
fi

if [ "$TYPE" = app ]; then
  [ "$OS" = macos ] || fail "$NAME is a macOS app."
  ditto -x -k "$TMP/$ASSET" "$TMP/x" || fail "couldn't unzip."
  APP=$(find "$TMP/x" -maxdepth 1 -name '*.app' | head -1); [ -n "$APP" ] || fail "no app inside the zip."
  [ "$(defaults read "$APP/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "$BUNDLE_ID" ] || fail "unexpected app inside the zip."
  codesign --verify --deep --strict "$APP" 2>/dev/null || fail "the app's signature is broken."
  say "✓ App signature intact"
  DEST="${INSTALL_DIR:-/Applications}"; [ -w "$DEST" ] || DEST="$HOME/Applications"; mkdir -p "$DEST"
  N=$(basename "$APP"); pkill -x "${N%.app}" 2>/dev/null && sleep 1 || true
  rm -rf "${DEST:?}/${N:?}"; ditto "$APP" "$DEST/$N"
  # Not notarized? The checks above did the verifying, so clear the download flag (as Homebrew does).
  xattr -dr com.apple.quarantine "$DEST/$N" 2>/dev/null || true
  say "✓ Installed to $DEST/$N"; [ -n "${NO_OPEN:-}" ] || open "$DEST/$N"
else
  mkdir -p "$TMP/x"
  case "$ASSET" in
    *.tar.gz|*.tgz) tar -xf "$TMP/$ASSET" -C "$TMP/x" || fail "couldn't unpack." ;;
    *.tar.xz) tar -xf "$TMP/$ASSET" -C "$TMP/x" 2>/dev/null || fail "couldn't unpack the .tar.xz$(command -v xz >/dev/null 2>&1 || echo ': install xz (xz-utils) and try again')." ;;
    *.gz) gzip -dc "$TMP/$ASSET" > "$TMP/x/$BINARY" || fail "couldn't unpack the .gz." ;;   # one compressed program (tree-sitter)
    *.bz2) { bzip2 -dc "$TMP/$ASSET" 2>/dev/null || python3 -c 'import bz2,sys; sys.stdout.buffer.write(bz2.open(sys.argv[1]).read())' "$TMP/$ASSET" 2>/dev/null; } > "$TMP/x/$BINARY" || fail "couldn't unpack the .bz2$(command -v bzip2 >/dev/null 2>&1 || echo ': install bzip2 and try again')." ;;   # (restic)
    *.pkg) [ "$OS" = macos ] || fail "$ASSET is a macOS package."
           pkgutil --expand-full "$TMP/$ASSET" "$TMP/x/pkg" >/dev/null || fail "couldn't open the .pkg." ;;   # no admin rights, nothing run
    *.zip) if command -v unzip >/dev/null 2>&1; then unzip -qo "$TMP/$ASSET" -d "$TMP/x" >/dev/null || fail "couldn't unzip."   # GNU tar can't read zip
           else tar -xf "$TMP/$ASSET" -C "$TMP/x" 2>/dev/null || fail "couldn't unpack the .zip: install unzip and try again."; fi ;;
    *) cp "$TMP/$ASSET" "$TMP/x/$BINARY" ;;                                                       # the program itself, no archive
  esac
  # the program at the top, or one folder down (dist and others pack NAME-TARGET/NAME); exactly one, never a link
  if [ ! -f "$TMP/x/$BINARY" ]; then
    [ -d "$TMP/x/$BINARY" ] && mv "$TMP/x/$BINARY" "$TMP/x/$BINARY.d"   # a folder named like the program (age/age)
    set -- "$TMP"/x/*/"$BINARY"; [ $# = 1 ] && [ -f "$1" ] && [ ! -L "$1" ] && mv "$1" "$TMP/x/$BINARY"
  fi
  if [ ! -f "$TMP/x/$BINARY" ]; then   # in a bin/ folder (GoReleaser's cli/cli: gh_2.6.0_macOS_arm64/bin/gh)
    set -- "$TMP"/x/bin/"$BINARY" "$TMP"/x/*/bin/"$BINARY" "$TMP"/x/usr/bin/"$BINARY" "$TMP"/x/*/usr/bin/"$BINARY"; for c; do [ -f "$c" ] && [ ! -L "$c" ] && { mv "$c" "$TMP/x/$BINARY"; break; }; done
  fi
  if [ ! -f "$TMP/x/$BINARY" ] && [ ! -d "$TMP/x/pkg" ]; then   # an archive holding exactly one file (named by version or commit): that's the program
    ONE=$(find "$TMP/x" -maxdepth 2 -type f | grep -vE '/(README|LICENSE|CHANGELOG)[^/]*$' || true)
    [ "$(printf '%s\n' "$ONE" | grep -c .)" = 1 ] && [ ! -L "$ONE" ] && mv "$ONE" "$TMP/x/$BINARY"
  fi
  if [ ! -f "$TMP/x/$BINARY" ] && [ -d "$TMP/x/pkg" ]; then   # a .pkg: the program in its Payload (hugo: Payload/hugo)
    ONE=$(find "$TMP/x/pkg" -path '*Payload*' -type f -name "$BINARY" 2>/dev/null)
    [ "$(printf '%s\n' "$ONE" | grep -c .)" = 1 ] && [ ! -L "$ONE" ] && mv "$ONE" "$TMP/x/$BINARY"
  fi
  [ -f "$TMP/x/$BINARY" ] && [ ! -L "$TMP/x/$BINARY" ] || fail "no $BINARY inside the archive."
  # Alpine and other musl systems can't run a program built for glibc ("not found" when you run it); a compressed
  # (UPX) program hides that, so its file name counts too (navi-…-aarch64-unknown-linux-gnu.tar.gz)
  if [ -n "$MUSL" ] && { head -c 8192 "$TMP/x/$BINARY" | grep -aq 'ld-linux' || case "$ASSET" in *linux-gnu*) true ;; *) false ;; esac; }; then
    fail "this release's Linux build needs glibc, and this system uses musl (Alpine). Ask $REPO for a musl or static build."
  fi
  DEST="${INSTALL_DIR:-}"; if [ -z "$DEST" ]; then if [ -w /usr/local/bin ]; then DEST=/usr/local/bin; else DEST="$HOME/.local/bin"; fi; fi
  mkdir -p "$DEST"
  [ -f "$DEST/$BINARY" ] && cp -p "$DEST/$BINARY" "$DEST/.$BINARY.old"   # previous version kept for rollback
  cp "$TMP/x/$BINARY" "$DEST/.$BINARY.new" && chmod 755 "$DEST/.$BINARY.new" && mv -f "$DEST/.$BINARY.new" "$DEST/$BINARY"
  xattr -d com.apple.quarantine "$DEST/$BINARY" 2>/dev/null || true
  say "✓ Installed $DEST/$BINARY ($TAG)"
  case ":$PATH:" in *":$DEST:"*) ;; *) say "  Add it to your PATH: export PATH=\"$DEST:\$PATH\"";; esac
fi
