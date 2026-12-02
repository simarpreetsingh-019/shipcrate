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
  # package.json (a scoped name @org/tool gives "tool"; manifest_meta package gives the full name)
  f=$1; [ "$f" = package ] && f=name
  [ -f package.json ] && v=$(sed -n "s/^[[:space:]]*\"$f\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" package.json | head -1) && [ -n "$v" ] && {
    [ "$1" = name ] && v=${v##*/}; printf '%s\n' "$v"; return 0; }
  # dynamic Python versions: [tool.hatch.version] path, or [tool.setuptools.dynamic] version = {attr = "pkg.__version__"}
  if [ "$1" = version ] && [ -f pyproject.toml ] && grep -q 'dynamic *= *\[[^]]*"version"' pyproject.toml; then
    vf=$(awk '/^\[tool\.hatch\.version\]/{h=1;next} /^\[/{h=0} h && /^path *=/{gsub(/.*= *"|".*/,""); print; exit}' pyproject.toml)
    [ -n "$vf" ] || { at=$(sed -n 's/^version *= *{ *attr *= *"\([^"]*\)".*/\1/p' pyproject.toml | head -1); [ -n "$at" ] && vf=$(for d in src/ ""; do f="$d$(printf '%s' "${at%.*}" | tr . /)/__init__.py"; [ -f "$f" ] && echo "$f" && break; f="$d$(printf '%s' "${at%.*}" | tr . /).py"; [ -f "$f" ] && echo "$f" && break; done); }
    [ -n "$vf" ] && [ -f "$vf" ] && v=$(sed -n 's/^__version__ *= *["'"'"']\([^"'"'"']*\)["'"'"'].*/\1/p' "$vf" | head -1) && [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  fi
  # Tauri apps: "version" in tauri.conf.json (src-tauri/ by default, anywhere two folders deep)
  if [ "$1" = version ] && tc=$(tauri_conf) && [ -n "$tc" ]; then
    v=$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$tc" | head -1)
    case "$v" in *package.json) v=$(cd "$(dirname "$tc")" && sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$v" 2>/dev/null | head -1) ;; esac
    case "$v" in [0-9]*) printf '%s\n' "$v"; return 0 ;; esac; fi
  # Xcode apps: MARKETING_VERSION in the project
  if [ "$1" = version ]; then for p in ./*.xcodeproj/project.pbxproj; do [ -f "$p" ] || continue
    v=$(sed -n 's/.*MARKETING_VERSION = \([0-9][0-9A-Za-z.]*\);.*/\1/p' "$p" | head -1); [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }; done; fi
  # go.mod: the name is the last part of the module path (github.com/dhth/omm → omm); Go has no version field
  # (a major-version suffix is skipped: github.com/mdp/qrterminal/v4 → qrterminal)
  [ "$1" = name ] && [ -f go.mod ] && v=$(sed -n 's#^module[ ]*\([^ ]*\).*#\1#p' go.mod | head -1 | sed 's#/v[0-9][0-9]*$##; s#.*/##') && [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
  return 1
}

# Write version $1 into the project's own manifest (VERSION_CMD='auto'). Fails when there's no manifest to update.
write_version() {
  done_any=1
  if [ -f Cargo.toml ]; then
    # Cargo and npm need three parts without leading zeros: calendar 26.07 → 26.7.0, 25.07.1 → 25.7.1 (as helix does)
    sv=$(printf '%s' "$1" | awk -F'[.-]' '{ n = split($0, x, "-"); split(x[1], p, "."); out = (p[1]+0) "." (p[2]+0) "." ((p[3] == "" ? 0 : p[3]) + 0); if (n > 1) out = out "-" substr($0, length(x[1]) + 2); print out }')
    awk -v v="$sv" '/^\[/ { in_s = ($0 == "[package]") } in_s && !d && /^version[ ]*=/ { print "version = \"" v "\""; d = 1; next } { print }' Cargo.toml > Cargo.toml.new && mv Cargo.toml.new Cargo.toml
    command -v cargo >/dev/null 2>&1 && [ -f Cargo.lock ] && cargo update -w -q 2>/dev/null || true; done_any=0
  fi
  if [ -f pyproject.toml ]; then
    awk -v v="$1" '/^\[/ { in_s = ($0 == "[project]") } in_s && !d && /^version[ ]*=/ { print "version = \"" v "\""; d = 1; next } { print }' pyproject.toml > pyproject.toml.new && mv pyproject.toml.new pyproject.toml; done_any=0
  fi
  if [ -f package.json ]; then
    sed -E "1,/^[[:space:]]*\"version\"/s/^([[:space:]]*)\"version\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\1\"version\": \"$1\"/" package.json > package.json.new && mv package.json.new package.json; done_any=0
  fi
  [ $done_any = 0 ] || { echo "✗ VERSION_CMD='auto' needs Cargo.toml, pyproject.toml or package.json (or set VERSION_CMD)" >&2; return 1; }
}

# Set version $V in the project: VERSION_CMD from release.conf, or 'auto' (shipcrate writes the manifest).
set_project_version() { if [ "${VERSION_CMD:-auto}" = auto ]; then write_version "$V"; else sh -c "$VERSION_CMD"; fi; }

# The command users type: Cargo [[bin]] name (also in workspace member crates), package.json "bin",
# pyproject [project.scripts]. Empty when the project doesn't say (then the package name is used).
manifest_binary() {
  # several programs (uv: uv and uv-dev; swc: swc and dbg-swc; workspace packages): the one named after the product ($1)
  if [ -n "${1:-}" ]; then
    cargo_programs | grep -qxF "$1" && { echo "$1"; return 0; }
    for f in $(find . -maxdepth 4 -name package.json -not -path '*/node_modules/*' 2>/dev/null); do
      grep -q '"bin"' "$f" && grep -qE "\"$1\"[[:space:]]*:" "$f" && { echo "$1"; return 0; }
    done
  fi
  for f in Cargo.toml crates/*/Cargo.toml */Cargo.toml; do [ -f "$f" ] || continue
    b=$(awk '/^\[\[bin\]\]/{b=1;next} /^\[/{b=0} b && /^name *=/{gsub(/^name *= *"|".*$/,""); print; exit}' "$f"); [ -n "$b" ] && { echo "$b"; return 0; }; done
  if [ -f package.json ]; then
    keys=$(awk '/^[[:space:]]*"bin"[[:space:]]*:/{ if ($0 ~ /\{/) {o=1; next} else { print "STRING"; exit } } o && /\}/{exit} o && /"/{sub(/^[[:space:]]*"/,""); sub(/".*/,""); print}' package.json)
    pn=$(manifest_meta name 2>/dev/null)
    if [ "$keys" = STRING ]; then b=$pn
    else b=$(printf '%s\n' "$keys" | grep -xF "$pn" || printf '%s\n' "$keys" | grep -xF "${pn%-cli}" || printf '%s\n' "$keys" | head -1); fi
    [ -n "$b" ] && { echo "$b"; return 0; }
  fi
  [ -f pyproject.toml ] && b=$(awk '/^\[project\.scripts\]/{s=1;next} /^\[/{s=0} s && /=/{sub(/[[:space:]]*=.*/,""); gsub(/"/,""); print; exit}' pyproject.toml) && [ -n "$b" ] && { echo "$b"; return 0; }
  return 1
}

# Every Cargo program: per crate its [[bin]] names, Cargo's automatic src/bin/NAME.rs (uv: crates/uv/src/bin/uv.rs),
# and the package name when the crate declares no programs or src/main.rs is one no [[bin]] claims
# (ripgrep's package is ripgrep, its program rg; bottom's program is btm; zellij has src/main.rs and zellij-terminal)
cargo_programs() {
  for f in Cargo.toml crates/*/Cargo.toml */Cargo.toml; do [ -f "$f" ] || continue
    awk '/^\[\[bin\]\]/{b=1;next} /^\[package\]/{p=1;b=0;next} /^\[/{b=0;p=0}
         b && /^name *=/{n=$0; gsub(/^name *= *"|".*$/,"",n); bins=bins n "\n"}
         p && /^name *=/ && pk=="" {pk=$0; gsub(/^name *= *"|".*$/,"",pk)}
         b && /^path *=/ && /"src\/main\.rs"/ {claimed=1}
         END {if (bins != "") printf "%s", bins; if (pk != "" && (bins == "" || (main && !claimed))) print pk}' main="$([ -f "$(dirname "$f")/src/main.rs" ] && echo 1)" "$f"
    for b in "$(dirname "$f")"/src/bin/*.rs; do [ -f "$b" ] && basename "$b" .rs; done
  done
}

# Release files that are never a program to install: checksums, signatures, patches, packages for other installers,
# the dist updater program and installer scripts (xleak-…-update). Also used by bin/shipcrate.
NOT_DOWNLOAD='\\.(sha256|sha512|sha256sum|sha512sum|sha256sums|bsdiff|xdelta|delta|patch|sig|pem|asc|minisig|b3|b2|md5|sha1|sigstore\\.json|intoto\\.jsonl|json|txt|deb|rpm|dmg|msi|whl|apk|appimage|AppImage|nupkg|sbom|spdx\\.json)$|-update(\\.exe)?$|-installer\\.(sh|ps1)$'

# infer_assets VERSION < file names: one "target name" line per platform found in a release's files, with the version
# replaced by {version}. Reads names like dust-v1.2.7-aarch64-apple-darwin.tar.gz, whiskers-x86_64-pc-windows-msvc.exe
# or undatum-macos-arm64; skips checksums, signatures, packages (.deb .rpm .dmg .msi .pkg .whl), source archives and
# 32-bit or musl/gnullvm builds when a regular one exists (musl builds are also listed as linux-musl-ARCH).
infer_assets() {
  # (optional $2: the program's name; when some platform files start with it, only those count; sad.spec alone doesn't)
  _in=$(cat); _p=$(printf '%s' "${2:-}" | tr 'A-Z' 'a-z')
  _np=$( [ -n "$_p" ] && printf '%s\n' "$_in" | tr 'A-Z' 'a-z' | grep -E '(darwin|macos|apple|linux|windows|win64|osx)' | grep -cE "^$(printf '%s' "$_p" | sed 's/[.]/\\./g')[-_.]" || true); _np=${_np:-0}
  printf '%s\n' "$_in" | awk -v skip="$NOT_DOWNLOAD" -v ver="$1" -v pref="$( [ "$_np" -gt 0 ] && printf '%s' "$_p")" -v npref="$_np" '
    function lc(s) { return tolower(s) }
    $0 ~ skip { next }
    pref != "" && index(tolower($0), pref) != 1 && npref > 0 { next }   # several programs (apify, actor): the one asked for
    { n = $0; l = lc(n)
      os = ""; if (l ~ /(apple-darwin|darwin|macos|[^a-z]mac[^a-z]|osx)/) os = "macos"; else if (l ~ /linux/) os = "linux"; else if (l ~ /(windows|[^a-z]win(64|32)?[^a-z]|pc-windows)/) os = "windows"
      if (os == "" || l ~ /(i686|i386|32-?bit|armv7|arm-unknown|gnueabi|android|riscv|powerpc|ppc64|s390x|loongarch|mips|sparc)/) next   # (android: bottom, zoxide ship linux-android)
      if (os == "linux" && l ~ /[-_]arm(v[0-9])?[-_.]/ && l !~ /arm[-_]64/) next   # old 32-bit ARM on Linux; on a Mac, arm is arm64 (bob-macos-arm.zip)
      score = 0; if (l ~ /(musl|alpine|gnullvm|-gnu\.zip|baseline)/) score += 10; score += length(n) / 100
      # another program that starts with the same name (croc-web_… next to croc_…): only when nothing else fits
      if (pref != "") { rest = substr(l, length(pref) + 1); if (rest !~ /^[-_.]v?[0-9]/ && rest !~ /^[-_.](linux|darwin|macos|mac|osx|windows|win|apple|x86|x64|aarch|arm|amd|universal|unknown|pc)/) score += 5 }
      if (l ~ /\.pkg$/) { if (os != "macos") next; score += 30 }   # a Mac .pkg only as the last choice (hugo)
      if (os == "windows" && l !~ /\.(zip|exe)$/) score += 20   # Windows: .zip or .exe over .tar.gz (supabase ships both)
      ar = ""; if (l ~ /(aarch64|arm[-_]?64)/ || (os == "macos" && l ~ /[-_]arm[-_.]/)) ar = "arm64"; else if (l ~ /(x86_64|amd64|x64|64bit|intel[-_]64)/) ar = "x64"   # (croc: Linux-64bit; git-town: linux_arm_64, linux_intel_64)
      if (ar == "" && os == "macos" && l ~ /universal/) { pick(os "-arm64", n, score + 3); pick(os "-x64", n, score + 3); next }
      # no CPU in the name (Mouser-macOS.zip, Mouser-Linux.zip): a guess that names stating the CPU always beat
      if (ar == "") { ar = (os == "macos" && l !~ /intel/) ? "arm64" : "x64"; score += 5 }
      pick(os "-" ar, n, score)
      # musl builds (Alpine; tilt names them linux-alpine) as their own platform too, so install.sh there gets one that runs
      if (os == "linux" && l ~ /(musl|alpine)/ && l !~ /gnullvm/) pick("linux-musl-" ar, n, score - 10)
    }
    function pick(t, n, sc) { if (!(t in best) || sc < bs[t]) { best[t] = n; bs[t] = sc } }
    END { for (t in best) { n = best[t]; gsub(ver, "{version}", n); print t, n } }' | sort
}

# The npm package that wraps a native program (biome: packages/@biomejs/biome, whose "bin" names biome), or nothing.
npm_wrapper() {
  for f in $(find . -maxdepth 4 -name package.json -not -path '*/node_modules/*' 2>/dev/null); do
    grep -q '"bin"' "$f" && grep -qE "\"$1\"[[:space:]]*:" "$f" || continue
    grep -q '"private"[[:space:]]*:[[:space:]]*true' "$f" && continue
    sed -n 's/^[[:space:]]*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -1; return 0
  done; return 1
}

# Every program name the project declares (Cargo [[bin]], src/bin, package names; package.json bin keys; pyproject scripts)
manifest_binaries() {
  cargo_programs
  for f in $(find . -maxdepth 4 -name package.json -not -path '*/node_modules/*' 2>/dev/null); do
    awk '/"bin"[[:space:]]*:[[:space:]]*\{/{o=1;next} o && /\}/{exit} o && /"/{sub(/^[[:space:]]*"/,""); sub(/".*/,""); print}' "$f"
  done
  [ -f pyproject.toml ] && awk '/^\[project\.scripts\]/{s=1;next} /^\[/{s=0} s && /=/{sub(/[[:space:]]*=.*/,""); gsub(/"/,""); print}' pyproject.toml
  return 0
}

# A Tauri app's config file (src-tauri/tauri.conf.json by default; authme keeps it in core/)
tauri_conf() { find "${1:-.}" -maxdepth 3 -name 'tauri.conf.json' -not -path '*/node_modules/*' 2>/dev/null | head -1; }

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
# Placeholders, so ASSET can match the names any pipeline already publishes (shipcrate plan checks them):
#   {target}  macos-arm64      {triple} aarch64-apple-darwin (dist, Rust tools)     {tag} v1.2.3   {version} 1.2.3
#   {os}      macos|linux|windows        {arch}   x64|arm64          {uarch}  x86_64|arm64 (uname style)
#   {goos}    darwin|linux|windows       {Goos}   Darwin|Linux|Windows   {goarch} amd64|arm64 (GoReleaser)
# An archive (.tar.gz, .tgz, .tar.xz, .zip) or the program itself ("raw": no archive extension; Windows adds .exe).
asset_for() {
  os=${1%%-*}; ar=${1#*-}; [ "$1" = any ] && { os=any; ar=any; }
  case "$os" in macos) goos=darwin; Goos=Darwin ;; linux) goos=linux; Goos=Linux ;; windows) goos=windows; Goos=Windows ;; *) goos=$os; Goos=$os ;; esac
  case "$ar" in x64) uarch=x86_64; goarch=amd64 ;; *) uarch=$ar; goarch=$ar ;; esac
  src=$ASSET; case "$1" in windows-*) [ -n "${ASSET_WINDOWS:-}" ] && src=$ASSET_WINDOWS ;; esac
  # a name for one platform (hand-named releases: ASSET_macos_x64='Mouser-macOS-intel.zip') wins, used as written
  eval "one=\${ASSET_$(printf '%s' "$1" | tr '-' '_'):-}"
  sv=$(printf '%s' "${V:-}" | sed 's/[\/&|]/\\&/g'); st=$(printf '%s' "${TAG_PREFIX-v}${V:-}" | sed 's/[\/&|]/\\&/g')   # @biomejs/biome@2.6.9 has a /
  [ -n "$one" ] && { printf '%s' "$one" | sed "s/{version}/$sv/g; s/{tag}/$st/g"; echo; return 0; }
  a=$(printf '%s' "$src" | sed "s/{target}/$1/g; s/{triple}/$(target_triple "$1")/g; s/{tag}/$st/g; s/{version}/$sv/g; s/{os}/$os/g; s/{arch}/$ar/g; s/{uarch}/$uarch/g; s/{goos}/$goos/g; s/{Goos}/$Goos/g; s/{goarch}/$goarch/g")
  case "$1" in windows-*) [ -n "${ASSET_WINDOWS:-}" ] || \
    case "$a" in *.tar.gz|*.tgz|*.tar.xz) a=$(printf '%s' "$a" | sed 's/\.tar\.gz$/.zip/; s/\.tgz$/.zip/; s/\.tar\.xz$/.zip/') ;;
      *.zip|*.exe) ;; *) a="$a.exe" ;; esac ;;
  esac
  echo "$a"
}
# timed SECONDS CMD…: run CMD, but give up after SECONDS (macOS has no `timeout`). A check that hangs (gh waiting on
# the keychain or the network) must fail with a message, never freeze a plan or a release.
timed() {
  _s=$1; shift; "$@" & _p=$!
  ( sleep "$_s"; kill "$_p" 2>/dev/null ) >/dev/null 2>&1 & _w=$!
  wait "$_p" 2>/dev/null; _rc=$?; kill "$_w" 2>/dev/null; wait "$_w" 2>/dev/null; return $_rc
}

# Every gh call has a time limit: with the macOS keychain locked (a sleeping or locked Mac), gh can wait forever.
# Lookups get 60 s; uploads, downloads and clones 15 minutes. A hang then fails with a message instead of freezing.
gh() {
  case "${1:-} ${2:-}" in "release upload"|"release download"|"release create"|"repo clone") _t=900 ;; *) _t=60 ;; esac
  timed "$_t" command gh "$@" || { _r=$?; [ $_r -ge 128 ] && echo "✗ gh $1 ${2:-} didn't answer in ${_t}s (is the Mac locked? gh auth status)" >&2; return $_r; }
}

# Release tags: TAG_PREFIX + version ("v1.2.0", or "srgn-v0.14.4" when a tool prefixes the package name).
#   release_tags [stable|recent]   this project's release tags, newest first (stable: no pre-releases;
#                                  recent: only tags from the last year of releases)
release_tags() {
  tp="${TAG_PREFIX-v}"; tre=$(printf '%s' "$tp" | sed 's/[.[\*^$/]/\\&/g')
  case "$tp" in ""|v|*[!A-Za-z]*) one='' ;; *) one='|[0-9]+' ;; esac   # lf: r42 (never v2, which is often a moving major tag)
  # A project that changed its numbering (flyctl: v2023.11.0, then v0.5.22): tags more than a year older than the
  # newest come after the rest, so the old scheme's higher numbers never count as the latest release
  git for-each-ref --sort=-v:refname --format='%(refname:short) %(creatordate:unix)' "refs/tags/${tp}[0-9]*" 2>/dev/null |
    grep -E "^${tre}([0-9]+\.[0-9]+(\.[0-9]+)?$one)$([ "${1:-}" = stable ] || echo '(-[0-9A-Za-z.-]+)?') " |
    awk -v r="${1:-}" '{ t[NR] = $1; d[NR] = $2; if ($2 > m) m = $2 }
      END { for (i = 1; i <= NR; i++) if (d[i] >= m - 31536000) print t[i]; if (r != "recent") for (i = 1; i <= NR; i++) if (d[i] < m - 31536000) print t[i] }' |
    # pre-releases far above the latest stable one (flyctl's v2026.10.28-pr5332.1 build tags next to v0.5.22) aren't betas of the next version
    awk -v tp="$tp" -v s="$([ "${1:-}" = stable ] || release_tags stable | head -1)" '
      function major(x) { x = substr(x, length(tp) + 1); sub(/\..*/, "", x); return x + 0 }
      s == "" || $0 !~ /-/ || major($0) <= major(s) + 1' || true
}
tag_version() { printf '%s' "${1#"${TAG_PREFIX-v}"}"; }   # srgn-v0.14.4 → 0.14.4

# The file in dist/ for a target: asset_for, with a * name resolved to the one file built or downloaded there.
dist_asset() { a=$(asset_for "$1"); case "$a" in *"*"*) a=$(cd dist 2>/dev/null && for f in $a.sha256; do [ -f "$f" ] && echo "${f%.sha256}"; done | head -1) ;; esac; printf '%s' "$a"; }

# Is this release file the program itself (no archive)?
is_raw_asset() { case "$1" in *.tar.gz|*.tgz|*.tar.xz|*.zip) return 1 ;; *) return 0 ;; esac; }
target_triple() {
  case "$1" in
    macos-arm64) echo aarch64-apple-darwin ;; macos-x64) echo x86_64-apple-darwin ;;
    linux-x64) echo x86_64-unknown-linux-gnu ;; linux-arm64) echo aarch64-unknown-linux-gnu ;;
    linux-musl-x64) echo x86_64-unknown-linux-musl ;; linux-musl-arm64) echo aarch64-unknown-linux-musl ;;
    windows-x64) echo x86_64-pc-windows-msvc ;; windows-arm64) echo aarch64-pc-windows-msvc ;; *) echo "$1" ;;
  esac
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

# Download a release's latest.json into DIR (prints the path). With live manifests (immutable releases) the editable
# copy on the shipcrate-channel branch is used: it's what apps and CLIs actually read.
fetch_manifest() {
  if [ "$(live_mode)" = branch ] && live_get latest.json "$2/latest.json"; then echo "$2/latest.json"; return 0; fi
  gh release download "$1" --repo "$REPO" --pattern latest.json --dir "$2" --clobber >/dev/null && echo "$2/latest.json"
}

# ---- Live manifests (GitHub immutable releases)
# With immutable releases, files in a published release can't change, so rollout, announcements, yank, required
# updates and the beta channel live on the `shipcrate-channel` branch instead. Every release's own latest.json then
# carries "live": <raw URL of that branch's file>, and the updaters follow it (one hop, this repo only, signature checked).
#   IMMUTABLE_RELEASES in release.conf: auto (ask GitHub) | on | off
LIVE_BRANCH=shipcrate-channel
live_url() { echo "https://raw.githubusercontent.com/$REPO/$LIVE_BRANCH/${LIVE_DIR:+$LIVE_DIR/}$1"; }
live_mode() {
  [ -n "${_LIVE_MODE:-}" ] && { echo "$_LIVE_MODE"; return; }
  [ -n "${LIVE_DIR:-}" ] && { _LIVE_MODE=branch; echo branch; return; }   # a monorepo product reads its own folder
  case "${IMMUTABLE_RELEASES:-auto}" in
    on) _LIVE_MODE=branch ;; off) _LIVE_MODE=release ;;
    *) if [ "$(gh api "repos/$REPO/immutable-releases" -q .enabled 2>/dev/null)" = true ]; then _LIVE_MODE=branch; else _LIVE_MODE=release; fi ;;
  esac
  echo "$_LIVE_MODE"
}
# live_get NAME OUT: the branch copy of NAME (latest.json or beta.json) into OUT.
live_get() { gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/${LIVE_DIR:+$LIVE_DIR/}$1?ref=$LIVE_BRANCH" > "$2" 2>/dev/null && [ -s "$2" ]; }
# live_put FILE NAME: write FILE (and FILE.sig) to the branch as NAME. Creates the branch (no history, just these files).
live_put() {
  if ! gh api "repos/$REPO/git/ref/heads/$LIVE_BRANCH" >/dev/null 2>&1; then
    t=$(printf '{"tree":[{"path":"README.md","mode":"100644","type":"blob","content":%s}]}' \
      "$(printf 'Live update manifests for %s, written by shipcrate (immutable releases cannot change). Do not edit by hand.\n' "$PRODUCT" | json_string)" \
      | gh api -X POST "repos/$REPO/git/trees" --input - -q .sha) &&
    c=$(gh api -X POST "repos/$REPO/git/commits" -f "message=shipcrate: live manifests" -f "tree=$t" -q .sha) &&
    gh api -X POST "repos/$REPO/git/refs" -f "ref=refs/heads/$LIVE_BRANCH" -f "sha=$c" >/dev/null || { echo "✗ couldn't create the $LIVE_BRANCH branch" >&2; return 1; }
  fi
  for pair in "$1:${LIVE_DIR:+$LIVE_DIR/}$2" "$1.sig:${LIVE_DIR:+$LIVE_DIR/}$2.sig"; do
    src=${pair%%:*}; dst=${pair#*:}; [ -f "$src" ] || continue
    old=$(gh api "repos/$REPO/contents/$dst?ref=$LIVE_BRANCH" -q .sha 2>/dev/null || true)
    gh api -X PUT "repos/$REPO/contents/$dst" -f "message=shipcrate: $dst" -f "branch=$LIVE_BRANCH" \
      -f "content=$(base64 < "$src" | tr -d '\n')" ${old:+-f "sha=$old"} >/dev/null || { echo "✗ couldn't write $dst to $LIVE_BRANCH" >&2; return 1; }
  done
}
# publish_live FILE TAG: make FILE the manifest users see: the branch (immutable releases) or TAG's latest.json.
publish_live() {
  if [ "$(live_mode)" = branch ]; then live_put "$1" latest.json && echo "✓ live manifest updated ($LIVE_BRANCH branch)"
  else
    d=$(mktemp -d); cp "$1" "$d/latest.json"; [ -f "$1.sig" ] && cp "$1.sig" "$d/latest.json.sig"
    gh release upload "$2" "$d"/latest.json* --repo "$REPO" --clobber; rc=$?; rm -rf "$d"; return $rc
  fi
}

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
