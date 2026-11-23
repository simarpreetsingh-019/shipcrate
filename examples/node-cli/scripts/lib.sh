# Shared helpers for shipcrate scripts (sourced, not run). POSIX sh.
# Targets are "<os>-<arch>" (macos-arm64, macos-x64, linux-x64, linux-arm64, windows-x64, windows-arm64),
# "macos" for a macOS app, or "any" for platform-independent builds (Python zipapp, JS bundle).

# A field from the project's own manifest: Cargo.toml [package], pyproject.toml [project] or package.json.
#   manifest_meta name|description|version     (prints nothing when there's no such file or field)
manifest_meta() {
  for f in Cargo.toml pyproject.toml; do
    [ -f "$f" ] || continue
    sec=package; [ "$f" = pyproject.toml ] && sec=project
    v=$(awk -v sec="[$sec]" -v k="$1" '
      /^\[/ { in_s = ($0 == sec) ; next }
      in_s && $0 ~ "^" k "[ ]*=" { sub(/^[^=]*=[ ]*"/, ""); sub(/".*$/, ""); print; exit }' "$f")
    [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  done
  [ -f package.json ] && v=$(sed -n "s/^  \"$1\"[ ]*:[ ]*\"\([^\"]*\)\".*/\1/p" package.json | head -1) && [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  return 1
}

# Write version $1 into the project's own manifest (VERSION_CMD='auto'). Fails when there's no manifest to update.
write_version() {
  done_any=1
  if [ -f Cargo.toml ]; then
    awk -v v="$1" '/^\[/ { in_s = ($0 == "[package]") } in_s && !d && /^version[ ]*=/ { print "version = \"" v "\""; d = 1; next } { print }' Cargo.toml > Cargo.toml.new && mv Cargo.toml.new Cargo.toml
    command -v cargo >/dev/null 2>&1 && [ -f Cargo.lock ] && cargo update -w -q 2>/dev/null || true; done_any=0
  fi
  if [ -f pyproject.toml ]; then
    awk -v v="$1" '/^\[/ { in_s = ($0 == "[project]") } in_s && !d && /^version[ ]*=/ { print "version = \"" v "\""; d = 1; next } { print }' pyproject.toml > pyproject.toml.new && mv pyproject.toml.new pyproject.toml; done_any=0
  fi
  if [ -f package.json ]; then
    sed "1,/^  \"version\"/s/^  \"version\"[ ]*:[ ]*\"[^\"]*\"/  \"version\": \"$1\"/" package.json > package.json.new && mv package.json.new package.json; done_any=0
  fi
  [ $done_any = 0 ] || { echo "✗ VERSION_CMD='auto' needs Cargo.toml, pyproject.toml or package.json (or set VERSION_CMD)" >&2; return 1; }
}

# Set version $V in the project: VERSION_CMD from release.conf, or 'auto' (shipcrate writes the manifest).
set_project_version() { if [ "${VERSION_CMD:-auto}" = auto ]; then write_version "$V"; else sh -c "$VERSION_CMD"; fi; }

# The version the project itself declares (Cargo.toml, pyproject.toml or package.json), or nothing.
# Used when there's no release tag yet, so the first release never goes backwards (0.0.1 after 0.7.0).
declared_version() {
  for f in Cargo.toml pyproject.toml; do
    [ -f "$f" ] || continue
    v=$(sed -n 's/^version[ ]*=[ ]*"\([0-9][0-9A-Za-z.+-]*\)".*/\1/p' "$f" | head -1); [ -n "$v" ] && { echo "$v"; return 0; }
  done
  [ -f package.json ] && v=$(sed -n 's/^  "version"[ ]*:[ ]*"\([0-9][0-9A-Za-z.+-]*\)".*/\1/p' package.json | head -1) && [ -n "$v" ] && { echo "$v"; return 0; }
  return 1
}

# This machine's target, e.g. macos-arm64.
host_target() {
  case "$(uname -s)" in Darwin) os=macos ;; Linux) os=linux ;; MINGW*|MSYS*|CYGWIN*|Windows_NT) os=windows ;; *) os=unknown ;; esac
  case "$(uname -m)" in arm64|aarch64) arch=arm64 ;; x86_64|amd64) arch=x64 ;; *) arch=unknown ;; esac
  echo "$os-$arch"
}

# Release file name for a target: ASSET with {target} filled in; Windows gets .zip instead of .tar.gz.
asset_for() {
  a=$(printf '%s' "$ASSET" | sed "s/{target}/$1/g")
  case "$1" in windows-*) a=$(printf '%s' "$a" | sed 's/\.tar\.gz$/.zip/; s/\.tgz$/.zip/') ;; esac
  echo "$a"
}

# GitHub Actions runner that builds a target natively.
runner_for() {
  case "$1" in
    macos|macos-arm64) echo macos-latest ;;   macos-x64) echo macos-15-intel ;;
    linux-x64|any) echo ubuntu-latest ;;      linux-arm64) echo ubuntu-24.04-arm ;;
    windows-x64) echo windows-latest ;;       windows-arm64) echo windows-11-arm ;;
    *) echo "unknown target $1" >&2; return 1 ;;
  esac
}

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"
  else openssl dgst -sha256 -r "$1"; fi | cut -d' ' -f1 | tr -d '*'
}

# JSON string literal of stdin (escapes \ " control characters, joins lines with \n).
json_string() {
  # sed for the escaping (awk implementations disagree about backslashes in gsub; mawk on Debian/Ubuntu differs)
  TAB=$(printf '\t'); CR=$(printf '\r')
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/$TAB/\\\\t/g" -e "s/$CR//g" | awk 'BEGIN{ORS=""; print "\""} { if (NR>1) print "\\n"; print } END{print "\""}'
}

# Set (or with an empty value, remove) a top-level key in a manifest written by manifest.sh.
#   manifest_set FILE KEY 'raw-json-value'
manifest_set() {
  KEY="$2" VAL="$3" awk '
    BEGIN { key = ENVIRON["KEY"]; val = ENVIRON["VAL"]; pat = "^  \"" key "\":" }
    $0 ~ pat { next }
    { lines[++n] = $0 }
    END {
      last = n; while (last > 0 && lines[last] !~ /^}/) last--
      for (i = 1; i < last; i++) {
        l = lines[i]
        if (i == last - 1) { if (val != "") sub(/,?[ ]*$/, ",", l); else sub(/,[ ]*$/, "", l) }
        print l
      }
      if (val != "") print "  \"" key "\": " val
      for (i = last; i <= n; i++) print lines[i]
    }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}

# Download a release's latest.json into DIR (prints the path).
fetch_manifest() { gh release download "$1" --repo "$REPO" --pattern latest.json --dir "$2" --clobber >/dev/null && echo "$2/latest.json"; }

# ver_gt A B: true if version A is newer than B (semantic versioning: 1.10.0 > 1.10.0-rc.1 > 1.10.0-beta.2 > 1.10.0-beta.1).
ver_gt() {
  awk -v a="${1#v}" -v b="${2#v}" 'function isnum(s) { return s ~ /^[0-9]+$/ }
  BEGIN {
    sub(/\+.*/, "", a); sub(/\+.*/, "", b)
    ca = a; pa = ""; if ((i = index(a, "-")) > 0) { ca = substr(a, 1, i - 1); pa = substr(a, i + 1) }
    cb = b; pb = ""; if ((i = index(b, "-")) > 0) { cb = substr(b, 1, i - 1); pb = substr(b, i + 1) }
    n = split(ca, x, "."); m = split(cb, y, "."); k = n > m ? n : m
    for (i = 1; i <= k; i++) { p = (i <= n ? x[i] + 0 : 0); q = (i <= m ? y[i] + 0 : 0); if (p != q) exit !(p > q) }
    if (pa == "" || pb == "") exit !(pa == "" && pb != "")
    n = split(pa, x, "."); m = split(pb, y, "."); k = n < m ? n : m
    for (i = 1; i <= k; i++) {
      if (x[i] == y[i]) continue
      if (isnum(x[i]) && isnum(y[i])) exit !(x[i] + 0 > y[i] + 0)
      if (isnum(x[i]) != isnum(y[i])) exit !(!isnum(x[i]))
      exit !(x[i] > y[i])
    }
    exit !(n > m)
  }'
}
