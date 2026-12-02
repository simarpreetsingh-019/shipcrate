#!/bin/sh
# Runs `shipcrate init` for every product type and language into scratch folders and checks the output:
# no unfilled placeholders, shell syntax, YAML, Ruby (formula/cask), and each updater snippet compiles/parses
# where its toolchain is installed. Also checks --dry-run writes nothing and existing files aren't overwritten.
set -u
cd "$(dirname "$0")/.."
KIT=$(pwd); FAIL=0
ok() { printf '  ✔ %s\n' "$1"; }
bad() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL+1)); }
check() { d="$1"; shift; if "$@" >/dev/null 2>"$WORK/err"; then ok "$d"; else bad "$d"; sed 's/^/      /' "$WORK/err" | head -8; fi; }
has() { command -v "$1" >/dev/null 2>&1; }
WORK=$(mktemp -d); trap 'rm -rf "${WORK:?}"' EXIT

for combo in "app swift Thermo" "cli rust msh" "cli python pytool" "cli node nodetool" "cli swift swiftcli" "cli rust wincli windows-x64_linux-x64"; do
  set -- $combo; TYPE=$1; L=$2; N=$3; TG=$(echo "${4:-}" | tr _ ' '); D="$WORK/$N"; mkdir -p "$D"
  echo "• init $N ($TYPE, $L${TG:+, $TG})"
  check "init runs" sh "$KIT/bin/shipcrate" init "$D" --yes --name "$N" --type "$TYPE" --lang "$L" --repo "example/$N" --desc "Test $N" ${TG:+--targets "$TG"}
  left=$(grep -rnoE '\{\{[A-Z_]+\}\}' "$D" || true); [ -z "$left" ] && ok "no unfilled placeholders" || bad "unfilled placeholders: $left"
  for f in $(find "$D" -name '*.sh') "$D"/.githooks/*; do check "sh -n ${f#$D/}" sh -n "$f"; done
  ( . "$D/release.conf" ) && ok "release.conf sources" || bad "release.conf doesn't source"
  for f in "$D"/.github/workflows/*.yml; do check "YAML ${f#$D/}" ruby -ryaml -e 'YAML.load_file(ARGV[0]) or exit 1' "$f"; done
  for f in "$D"/packaging/homebrew/*.rb; do check "ruby -c ${f#$D/}" ruby -c "$f"; done
  [ -f "$D/updater/update_check.py" ] && check "python compiles updater" python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$D/updater/update_check.py"
  [ -f "$D/updater/update-check.js" ] && has node && check "node --check updater" node --check "$D/updater/update-check.js"
  if [ -f "$D/updater/update.rs" ] && has rustc; then
    check "rustc: updater compiles + tests pass" sh -c "rustc --edition 2021 --test -o '$WORK/t-$N' '$D/updater/update.rs' && '$WORK/t-$N' -q"
  fi
  if [ -f "$D/updater/Updater.swift" ] && has swiftc; then
    if [ "$(uname)" = Darwin ]; then check "swiftc -typecheck updater" swiftc -typecheck "$D/updater/Updater.swift"
    else check "swiftc -parse updater" swiftc -parse "$D/updater/Updater.swift"; fi
  fi
  [ "$N" = wincli ] && { [ -f "$D/install.ps1" ] && ok "Windows target gets install.ps1" || bad "no install.ps1 for a Windows target"; }
  [ "$N" = msh ] && { grep -q 'shipcrate:linux-arm64' "$D/packaging/homebrew/msh.rb" && ok "formula has per-platform checksums" || bad "formula lacks per-platform checksums"; }
  if has pwsh && [ -f "$D/install.ps1" ]; then check "PowerShell parses install.ps1" pwsh -NoProfile -File "$KIT/tests/parse-ps1.ps1" "$D/install.ps1"; fi
  # The tests shipcrate ships into the project must pass in the fresh project.
  ( cd "$D" && git init -q && git add -A ) && check "shipped tests pass (tests/shipcrate/run.sh)" sh "$D/tests/shipcrate/run.sh"
  ( cd "$D" && mkdir -p dist && echo "abc  x" > "dist/$(. ./release.conf; echo "$ASSET").sha256" && printf '## [1.0.0]\n- thing\n' > CHANGELOG.md &&
    sh scripts/release-notes.sh 1.0.0 --security | grep -q '\[security\]' && sh scripts/release-notes.sh 1.0.0 | grep -q 'thing' ) \
    && ok "release notes: What's new + security marker" || bad "release notes"
done

echo "• safety"
grep -qx 'dist/' "$WORK/msh/.gitignore" && ok "dist/ is git-ignored" || bad "dist/ not in .gitignore"
D="$WORK/safe"; mkdir -p "$D"
sh bin/shipcrate init "$D" --dry-run --yes --name s --type cli --lang rust --repo e/s >/dev/null
[ -z "$(ls -A "$D")" ] && ok "--dry-run writes nothing" || bad "--dry-run wrote files"
echo keep > "$D/CHANGELOG.md"
sh bin/shipcrate init "$D" --yes --name s --type cli --lang rust --repo e/s >/dev/null
[ "$(cat "$D/CHANGELOG.md")" = keep ] && ok "existing files are not overwritten" || bad "overwrote an existing file"
sh bin/shipcrate init "$D" --yes --name s --type cli --lang ruby --repo e/s >/dev/null 2>&1 && bad "accepted bad --lang" || ok "rejects unknown language"

# Swift app without SwiftPM: a lower-case tests/ folder must not trigger `swift test` (macOS disks ignore case),
# and bash scripts (process substitution) are checked with bash -n, not sh -n
S="$WORK/swiftc"; mkdir -p "$S"
sh bin/shipcrate init "$S" --yes --name sw --type app --lang swift --repo e/sw >/dev/null
printf '#!/bin/bash\nmkdir -p build/sw.app\necho ok 2> >(cat >&2)\n' > "$S/build.sh"
( cd "$S" && git init -q && git add -A && OUT=$(CI= sh scripts/check.sh 2>&1); printf '%s' "$OUT" > "$WORK/swout" )
grep -q 'swift test' "$WORK/swout" && bad "ran swift test without Package.swift" || ok "no swift test without a SwiftPM package"
grep -q 'shell syntax (bash): build.sh *✔' "$WORK/swout" && ok "bash scripts checked with bash -n" || bad "bash script not checked with bash -n: $(grep 'build.sh' "$WORK/swout")"

# A project's own install.sh (kept by init) must never be run by the shipped tests (it once overwrote a real binary).
H="$WORK/hostile"; mkdir -p "$H"
sh bin/shipcrate init "$H" --yes --name hz --type cli --lang python --repo e/hz >/dev/null
printf '#!/bin/sh\ntouch "%s/RAN"\nmkdir -p "$HOME/.local/bin" && touch "$HOME/.local/bin/hz-overwritten"\n' "$WORK" > "$H/install.sh"
( cd "$H" && git init -q && sh tests/shipcrate/test-scripts.sh >/dev/null 2>&1 )
[ ! -e "$WORK/RAN" ] && [ ! -e "$HOME/.local/bin/hz-overwritten" ] && ok "a project's own install.sh is never run by the tests" || bad "the tests ran the project's own install.sh!"
rm -f "$HOME/.local/bin/hz-overwritten"

# One gzipped program per platform (tree-sitter-macos-arm64.gz): install.sh unpacks it, the shipped tests pass
GZ="$WORK/gz"; mkdir -p "$GZ"; printf '[package]\nname = "gz"\nversion = "1.0.0"\n' > "$GZ/Cargo.toml"
sh bin/shipcrate init "$GZ" --yes --type cli --lang rust --repo o/gz --tap none >/dev/null 2>&1
sed -i.bak "s/^ASSET=.*/ASSET='gz-{target}.gz'/" "$GZ/release.conf" && rm -f "$GZ/release.conf.bak"
( cd "$GZ" && git init -q && sh tests/shipcrate/test-scripts.sh > "$WORK/gzout" 2>&1 ) && ok "one gzipped program (tree-sitter .gz): installed unpacked, tests pass" || bad "gz asset: $(tail -3 "$WORK/gzout")"

# One bzip2-compressed program per platform (restic_0.20.0_darwin_arm64.bz2)
BZ="$WORK/bz"; mkdir -p "$BZ"; printf '[package]\nname = "bz"\nversion = "1.0.0"\n' > "$BZ/Cargo.toml"
sh bin/shipcrate init "$BZ" --yes --type cli --lang rust --repo o/bz --tap none >/dev/null 2>&1
sed -i.bak "s/^ASSET=.*/ASSET='bz_{target}.bz2'/" "$BZ/release.conf" && rm -f "$BZ/release.conf.bak"
( cd "$BZ" && git init -q && sh tests/shipcrate/test-scripts.sh > "$WORK/bzout" 2>&1 ) && ok "one bzip2 program (restic .bz2): installed unpacked, tests pass" || bad "bz2 asset: $(tail -3 "$WORK/bzout")"
grep -q 'mv "$TMP/x/$BINARY" "$TMP/x/$BINARY.d"' templates/common/install.sh && ok "install.sh: a folder named like the program (age/age) is looked inside" || bad "install.sh: age/age folder case missing"

# A Go library whose program lives in cmd/ (mvdan/sh: cmd/shfmt): build that, named after it
GL="$WORK/golib"; mkdir -p "$GL/cmd/fmtx"; printf 'module example.com/gl\n\ngo 1.21\n' > "$GL/go.mod"; printf 'package gl\n' > "$GL/gl.go"; printf 'package main\n\nfunc main() {}\n' > "$GL/cmd/fmtx/main.go"
sh bin/shipcrate init "$GL" --yes --name gl --type cli --lang go --repo o/gl --tap none >/dev/null 2>&1
grep -q "^BINARY='fmtx'" "$GL/release.conf" && grep -q '^BUILD_CMD=.*-o build/fmtx ./cmd/fmtx' "$GL/release.conf" && ok "Go library with its program in cmd/ (shfmt): builds ./cmd/NAME" || bad "go cmd/: $(grep -E '^(BINARY|BUILD_CMD)=' "$GL/release.conf")"

# The daily Stats workflow exists only while STATS_SNAPSHOTS is on (a do-nothing cron still uses Actions minutes).
SN="$WORK/stats"; mkdir -p "$SN"; sh bin/shipcrate init "$SN" --yes --name sn --type cli --lang python --repo e/sn >/dev/null
[ ! -e "$SN/.github/workflows/stats.yml" ] && ok "no Stats workflow while snapshots are off" || bad "init wrote stats.yml with snapshots off"
sed -i.bak "s/^STATS_SNAPSHOTS=.*/STATS_SNAPSHOTS='on'/" "$SN/release.conf" && rm -f "$SN/release.conf.bak"
( cd "$SN" && git init -q && sh "$OLDPWD/bin/shipcrate" sync --allow-dev --yes >/dev/null 2>&1 )
[ -f "$SN/.github/workflows/stats.yml" ] && ok "sync adds the Stats workflow when snapshots are turned on" || bad "sync didn't add stats.yml"

# sync --take FILE: shipcrate's version of an edited file, without questions; other edits stay; bad paths refused.
K="$PWD"
echo "# my edit" >> "$SN/scripts/release.sh"; echo "# my edit" >> "$SN/scripts/check.sh"; echo "# mine" >> "$SN/install.sh"
( cd "$SN" && sh "$K/bin/shipcrate" sync --allow-dev --yes --take scripts/release.sh --take install.sh > "$WORK/take.log" 2>&1 )
! grep -q '# my edit' "$SN/scripts/release.sh" && grep -q '# my edit' "$SN/scripts/check.sh" && ! grep -q '# mine' "$SN/install.sh" \
  && ok "sync --take replaces only the named edited files" || bad "sync --take: $(cat "$WORK/take.log" | tail -3)"
( cd "$SN" && sh "$K/bin/shipcrate" sync --allow-dev --yes >/dev/null 2>&1 ); grep -q '# my edit' "$SN/scripts/check.sh" \
  && ( cd "$SN" && sh "$K/bin/shipcrate" sync --allow-dev --yes --dry-run 2>&1 | grep -q '~ scripts/release.sh' ) && bad "a taken file isn't recorded as shipcrate's" || ok "a taken file is recorded as shipcrate's again"
for t in ../etc/passwd /etc/passwd scripts/nope.sh; do
  ( cd "$SN" && sh "$K/bin/shipcrate" sync --allow-dev --yes --take "$t" >/dev/null 2>&1 ) && bad "sync --take accepted $t"
done; ok "sync --take refuses paths outside the project and unknown files"

# The project's own manifest: init takes name + description from it, VERSION_CMD=auto writes only [package] version.
MF="$WORK/mf"; mkdir -p "$MF"
printf '[package]\nname = "hello-rs"\nversion = "0.3.1"\ndescription = "A tiny tool"\n\n[dependencies]\nversion_check = { version = "0.9" }\n' > "$MF/Cargo.toml"
sh bin/shipcrate init "$MF" --yes --type cli --lang rust --repo e/mf >/dev/null
grep -q "^PRODUCT='hello-rs'" "$MF/release.conf" && grep -q "^VERSION_CMD='auto'" "$MF/release.conf" && grep -q 'desc "A tiny tool"' "$MF"/packaging/homebrew/*.rb \
  && ok "init reads name and description from Cargo.toml; VERSION_CMD=auto" || bad "init didn't use Cargo.toml"
( cd "$MF" && . scripts/lib.sh && V=2.0.0 && VERSION_CMD=auto && set_project_version ) 2>/dev/null
grep -q '^version = "2.0.0"' "$MF/Cargo.toml" && grep -q 'version = "0.9"' "$MF/Cargo.toml" && ok "VERSION_CMD=auto sets [package] version only" || bad "auto version write wrong: $(cat "$MF/Cargo.toml")"
printf '{\n  "name": "j",\n  "version": "1.0.0",\n  "dependencies": { "x": "1.0.0" }\n}\n' > "$WORK/pkg.json"; mkdir -p "$WORK/pj" && cp "$WORK/pkg.json" "$WORK/pj/package.json"
( cd "$WORK/pj" && . "$K/templates/common/scripts/lib.sh" && write_version 3.0.0 ) >/dev/null 2>&1
grep -q '"version": "3.0.0"' "$WORK/pj/package.json" && grep -q '"x": "1.0.0"' "$WORK/pj/package.json" && ok "auto version write in package.json leaves dependencies alone" || bad "package.json write wrong"

# shipcrate workflows: --check passes when they match release.conf, fails on drift; --write regenerates.
WF="$WORK/wf"; mkdir -p "$WF"; sh bin/shipcrate init "$WF" --yes --name wf --type cli --lang rust --repo e/wf >/dev/null
( cd "$WF" && sh "$K/bin/shipcrate" workflows --check >/dev/null 2>&1 ) && ok "workflows --check passes right after init" || bad "workflows --check failed on a fresh project"
echo "# edit" >> "$WF/.github/workflows/ci.yml"
( cd "$WF" && sh "$K/bin/shipcrate" workflows --check >/dev/null 2>&1 ) && bad "workflows --check missed a drifted ci.yml" || ok "workflows --check fails on drift"
( cd "$WF" && sh "$K/bin/shipcrate" workflows --write >/dev/null 2>&1 && sh "$K/bin/shipcrate" workflows --check >/dev/null 2>&1 ) && ok "workflows --write regenerates them" || bad "workflows --write didn't fix the drift"
( cd "$SN" && sh "$K/bin/shipcrate" sync --allow-dev --yes --dry-run 2>&1 | grep -q 'Dry run' ) && ok "sync still generates (shared generate)" || bad "sync broke"

# doctor must not count shipcrate's own updater file as "wired into your code" (found on agourlay/dlm).
( cd "$WF" && git init -q 2>/dev/null; sh "$K/bin/shipcrate" doctor 2>&1 | grep -q 'update check not wired' ) && ok "doctor: a fresh project isn't 'wired' just because updater/ exists" || bad "doctor: false 'update check wired'"

# init next to an existing release pipeline: add, don't replace (found on xleak with dist, terrahour, dlm).
AD="$WORK/ad-dist"; mkdir -p "$AD"
printf '[package]\nname = "xl"\nversion = "0.2.6"\n' > "$AD/Cargo.toml"
printf '[dist]\ntap = "o/homebrew-tap"\ntargets = ["aarch64-apple-darwin", "x86_64-unknown-linux-gnu", "x86_64-pc-windows-msvc"]\n' > "$AD/dist-workspace.toml"
sh bin/shipcrate init "$AD" --yes --type cli --lang rust --repo o/xl >/dev/null
grep -q "^RELEASE_BY='dist'" "$AD/release.conf" && grep -q "^TAP_REPO='none'" "$AD/release.conf" && grep -q "^ASSET='xl-{triple}.tar.xz'" "$AD/release.conf" \
  && grep -q "^TARGETS='macos-arm64 linux-x64 windows-x64'" "$AD/release.conf" && [ ! -f "$AD/.github/workflows/release.yml" ] && [ -f "$AD/.github/workflows/shipcrate-manifest.yml" ] \
  && ok "init with dist: dist's names, targets and tap; no second release workflow" || bad "init with dist: $(grep -E '^(RELEASE_BY|TAP_REPO|ASSET|TARGETS)=' "$AD/release.conf" | tr '\n' ' ')"
( cd "$AD" && . ./release.conf && . scripts/lib.sh && [ "$(asset_for windows-x64)" = xl-x86_64-pc-windows-msvc.zip ] && [ "$(V=1.0.0; ASSET='a-{tag}-{triple}.tar.gz'; asset_for macos-arm64)" = a-v1.0.0-aarch64-apple-darwin.tar.gz ] ) \
  && ok "ASSET: {triple} and {tag}; Windows gets .zip" || bad "asset_for placeholders wrong"
( cd "$AD" && . scripts/lib.sh && V=1.2.0 && ASSET='t-{os}-{uarch}' && [ "$(asset_for macos-x64)" = t-macos-x86_64 ] && [ "$(asset_for windows-x64)" = t-windows-x86_64.exe ] \
  && ASSET='o_{version}_{goos}_{goarch}.tar.gz' && [ "$(asset_for linux-x64)" = o_1.2.0_linux_amd64.tar.gz ] && [ "$(asset_for windows-arm64)" = o_1.2.0_windows_arm64.zip ] \
  && ASSET='o_{Goos}_{uarch}.tar.gz' && [ "$(asset_for macos-arm64)" = o_Darwin_arm64.tar.gz ] && is_raw_asset t-macos-x86_64 && ! is_raw_asset a.tar.xz ) \
  && ok "ASSET: {os} {arch} {uarch} {goos} {Goos} {goarch} {version}; raw programs" || bad "name placeholders wrong"
AW="$WORK/ad-wf"; mkdir -p "$AW/.github/workflows"
printf 'name: publish\non:\n  release:\n    types: [published]\njobs: {}\n' > "$AW/.github/workflows/publish.yml"
printf 'name: tests\non:\n  pull_request:\njobs: {}\n' > "$AW/.github/workflows/tests.yml"
sh bin/shipcrate init "$AW" --yes --name aw --type cli --lang python --repo o/aw --tap none >/dev/null
grep -q "^RELEASE_BY='workflow:publish.yml'" "$AW/release.conf" && [ ! -f "$AW/.github/workflows/release.yml" ] && [ ! -f "$AW/.github/workflows/ci.yml" ] && [ -f "$AW/.github/workflows/shipcrate-manifest.yml" ] \
  && ok "init next to a release workflow: no second release or CI workflow" || bad "init duplicated workflows: $(ls "$AW/.github/workflows" | tr '\n' ' ')"
[ ! -d "$AW/packaging/homebrew" ] && ok "--tap none: no Homebrew formula written" || bad "formula written without a tap"
# GoReleaser: multi-line name_template (found on mdp/qrterminal), Windows kept .tar.gz without format_overrides
# (marwanhawari/stew), module name without its /vN suffix.
AG="$WORK/ad-go"; mkdir -p "$AG"; printf 'module github.com/o/qrt/v4\n\ngo 1.21\n' > "$AG/go.mod"
cat > "$AG/.goreleaser.yaml" <<'GR'
version: 2
builds:
  - goos:
      - linux
      - darwin
    goarch:
      - amd64
      - arm64
archives:
  - formats: [tar.gz]
    name_template: >-
      {{ .ProjectName }}_
      {{- title .Os }}_
      {{- if eq .Arch "amd64" }}x86_64
      {{- else if eq .Arch "386" }}i386
      {{- else }}{{ .Arch }}{{ end }}
      {{- if .Arm }}v{{ .Arm }}{{ end }}
brews:
  - name: qrt
GR
sh bin/shipcrate init "$AG" --yes --type cli --lang go --repo o/qrt >/dev/null
grep -q "^PRODUCT='qrt'" "$AG/release.conf" && grep -q "^ASSET='qrt_{Goos}_{uarch}.tar.gz'" "$AG/release.conf" && grep -q "^RELEASE_BY='goreleaser'" "$AG/release.conf" \
  && grep -q "^TAP_REPO='none'" "$AG/release.conf" && grep -q "^TARGETS='macos-x64 macos-arm64 linux-x64 linux-arm64'" "$AG/release.conf" \
  && ok "init with GoReleaser: multi-line names, targets, tap, go.mod name" || bad "GoReleaser adoption: $(grep -E '^(PRODUCT|ASSET|TARGETS|TAP_REPO)=' "$AG/release.conf" | tr '\n' ' ')"
( cd "$AG" && . ./release.conf && . scripts/lib.sh && [ "$(asset_for macos-x64)" = qrt_Darwin_x86_64.tar.gz ] && [ "$(asset_for windows-x64)" = qrt_Windows_x86_64.tar.gz ] ) \
  && ok "GoReleaser names: Darwin_x86_64; Windows stays .tar.gz without format_overrides" || bad "GoReleaser names wrong"
[ -f "$AG/updater/update.go" ] && [ -f "$AG/tests/shipcrate/_update_test.go" ] && ok "Go updater shipped; its test is named so 'go test ./...' ignores it" || bad "Go updater files"
# npm-only release (githits-com/githits-cli) in an ES-module package
AN="$WORK/ad-npm"; mkdir -p "$AN/.github/workflows"; printf '{\n  "name": "nt",\n  "version": "1.0.0",\n  "type": "module"\n}\n' > "$AN/package.json"
printf 'on:\n  push:\n    tags: ["v*"]\njobs: {}\n' > "$AN/.github/workflows/release.yml"; printf 'on:\n  workflow_dispatch:\njobs:\n  p:\n    steps:\n      - run: npm publish\n' > "$AN/.github/workflows/publish.yml"
sh bin/shipcrate init "$AN" --yes --type cli --lang node --repo o/nt --tap none >/dev/null
grep -q "^ASSET='none'" "$AN/release.conf" && [ -f "$AN/updater/update-check.cjs" ] && [ ! -f "$AN/updater/update-check.js" ] && ( cd "$AN" && git init -q && sh tests/shipcrate/run.sh >/dev/null 2>&1 ) \
  && ok "npm-only ES-module package: notices only (ASSET=none), updater as .cjs, shipped tests pass" || bad "npm-only / ESM package"
( cd "$AN" && sh "$K/bin/shipcrate" sync --allow-dev --yes --dry-run 2>&1 | grep -qE '^\s+[+~✎] ' ) && bad "sync wants to change a fresh ESM project" || ok "sync keeps the .cjs updater"
# Sitting next to other tools must not change how they work (non-interference)
grep -q 'raw.githubusercontent.com/o/xl/shipcrate-channel/beta.json' "$AD/updater/update.rs" && ! grep -rq 'releases/download/channel/beta.json' "$AD/updater" \
  && ok "adopted: beta channel on a branch, no 'channel' git tag (it can win git describe --tags)" || bad "adopted project still uses the channel release"
AH="$WORK/ad-husky"; mkdir -p "$AH/.husky"; ( cd "$AH" && git init -q && git config core.hooksPath .husky/_ )
sh bin/shipcrate init "$AH" --yes --name ah --type cli --lang node --repo o/ah --tap none >/dev/null
( cd "$AH" && sh scripts/install-hooks.sh >/dev/null ) ; [ "$(git -C "$AH" config core.hooksPath)" = .husky/_ ] && ok "install-hooks leaves husky (core.hooksPath) alone" || bad "install-hooks took over husky's hooks"
AT="$WORK/ad-dist-tracked"; mkdir -p "$AT/dist"; echo x > "$AT/dist/app.js"; ( cd "$AT" && git init -q && git add dist && git -c user.email=t@x -c user.name=t commit -qm d )
sh bin/shipcrate init "$AT" --yes --name at --type cli --lang node --repo o/at --tap none >/dev/null
! grep -qxE '/?dist/?' "$AT/.gitignore" 2>/dev/null && ok "a tracked dist/ isn't added to .gitignore" || bad "dist/ ignored although it's tracked"
AB="$WORK/ad-bot"; mkdir -p "$AB/.github/workflows"; printf '{}\n' > "$AB/release-please-config.json"; printf '{\n  "name": "ab",\n  "version": "1.2.0"\n}\n' > "$AB/package.json"
sh bin/shipcrate init "$AB" --yes --type cli --lang node --repo o/ab --tap none >/dev/null
grep -q "^RELEASE_BY='release-please'" "$AB/release.conf" && ( cd "$AB" && git init -q && sh scripts/release.sh 1.3.0 --yes 2>&1 | grep -q "creates this project's releases" ) \
  && ok "release bot (release-please): shipcrate never tags or publishes" || bad "release bot not respected"
# A project's own scripts/check.sh (kept by init) must never be claimed by shipcrate and replaced by sync (found on msh)
AO="$WORK/own-scripts"; mkdir -p "$AO/scripts"; printf '#!/bin/sh\necho mine\n' > "$AO/scripts/check.sh"
sh bin/shipcrate init "$AO" --yes --name ao --type cli --lang python --repo o/ao --tap none >/dev/null
! grep -q ' scripts/check.sh$' "$AO/.shipcrate/files.sha256" && ( cd "$AO" && git init -q && sh "$K/bin/shipcrate" sync --allow-dev --yes >/dev/null 2>&1 ) && grep -q 'echo mine' "$AO/scripts/check.sh" \
  && ok "init doesn't claim a project's own files; sync keeps them" || bad "sync replaced the project's own scripts/check.sh"
# Prefixed release tags (release-please: srgn-v0.14.4), scoped npm packages, semantic-release publishing to npm
AP="$WORK/ad-prefix"; mkdir -p "$AP"; printf '[package]\nname = "srgn"\nversion = "0.14.4"\n' > "$AP/Cargo.toml"; printf '{}\n' > "$AP/release-please-config.json"
( cd "$AP" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m a && git tag srgn-v0.14.3 && git tag srgn-v0.14.4 )
sh bin/shipcrate init "$AP" --yes --type cli --lang rust --repo o/srgn --tap none >/dev/null
( cd "$AP" && . ./release.conf && . scripts/lib.sh && [ "$TAG_PREFIX" = srgn-v ] && V=0.14.4 && ASSET='s-{tag}.tgz' && [ "$(asset_for linux-x64)" = s-srgn-v0.14.4.tgz ] ) \
  && ok "tag prefix from the project's tags (srgn-v0.14.4 → TAG_PREFIX=srgn-v)" || bad "TAG_PREFIX not detected"
AS="$WORK/ad-scoped"; mkdir -p "$AS"; printf '{\n  "name": "@org/tool",\n  "version": "1.0.0",\n  "release": { "plugins": ["@semantic-release/npm"] }\n}\n' > "$AS/package.json"
sh bin/shipcrate init "$AS" --yes --type cli --lang node --repo o/tool --tap none >/dev/null
grep -q "^PRODUCT='tool'" "$AS/release.conf" && grep -q "^ASSET='none'" "$AS/release.conf" && grep -q "^RELEASE_BY='semantic-release'" "$AS/release.conf" && grep -q 'PACKAGE = "@org/tool"' "$AS/updater/update-check.js" \
  && ok "scoped npm package + semantic-release: name 'tool', npm install -g @org/tool, notices only" || bad "scoped npm / semantic-release: $(grep -E '^(PRODUCT|ASSET|RELEASE_BY)=' "$AS/release.conf" | tr '\n' ' ')"
# shipcrate audit: read-only report on any repo
AU="$WORK/audit"; mkdir -p "$AU/.github/workflows"; printf '[package]\nname = "au"\nversion = "1.0.0"\n' > "$AU/Cargo.toml"
printf 'on:\n  push:\n    tags: ["v*"]\njobs:\n  r:\n    steps:\n      - uses: someone/action@v1\n' > "$AU/.github/workflows/release.yml"
( cd "$AU" && git init -q && git add -A && git -c user.email=t@x -c user.name=t commit -qm a )
out=$(cd "$AU" && sh "$K/bin/shipcrate" audit 2>&1); md=$(cd "$AU" && sh "$K/bin/shipcrate" audit --md 2>&1)
printf '%s' "$out" | grep -q 'not pinned to a commit' && printf '%s' "$out" | grep -q 'no top-level permissions' && printf '%s' "$out" | grep -q 'changes none of yours' \
  && printf '%s' "$md" | grep -q '^## shipcrate audit: au' && [ -z "$(git -C "$AU" status --porcelain)" ] \
  && ok "audit: finds workflow gaps, says adopting changes none of their files, Markdown, read-only" || bad "audit: $(printf '%s' "$out" | tail -3)"
# First-time user (found by typing through romaintb/terminalist): setup commits stay out of release notes, and notes
# don't promise `NAME upgrade` before the update check is wired into the code.
FT="$WORK/first"; mkdir -p "$FT"; printf '[package]\nname = "ft"\nversion = "0.6.1"\n' > "$FT/Cargo.toml"
( cd "$FT" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: a bug" && git tag v0.6.1 )
sh bin/shipcrate init "$FT" --yes --type cli --lang rust --repo o/ft >/dev/null
( cd "$FT" && git add -A && git -c user.email=t@x -c user.name=t commit -qm "Set up shipcrate" --no-verify )
( cd "$FT" && sh scripts/changelog.sh --version >/dev/null 2>&1 ) && bad "the shipcrate setup commit became a release" || ok "changelog: setting up shipcrate isn't news for users"
( cd "$FT" && printf '## [0.6.2]\n- x\n' >> CHANGELOG.md && sh scripts/release-notes.sh 0.6.2 | grep -q 'ft upgrade' ) && bad "notes promise 'ft upgrade' before it's wired" || ok "release notes don't promise an upgrade command before it's wired"
# A Mac app that already uses Sparkle (Renset/macai): no second updater; version from MARKETING_VERSION
SP="$WORK/sparkle"; mkdir -p "$SP/App/App" "$SP/App.xcodeproj"; printf '<dict>\n\t<key>SUFeedURL</key>\n\t<string>https://example.com/appcast.xml</string>\n</dict>\n' > "$SP/App/App/Info.plist"
printf 'MARKETING_VERSION = 2.4.3;\nPRODUCT_BUNDLE_IDENTIFIER = com.example.app;\n' > "$SP/App.xcodeproj/project.pbxproj"
out=$(sh bin/shipcrate init "$SP" --yes --name App --type app --lang swift --repo o/app --bundle-id com.example.app --tap none 2>&1)
[ ! -e "$SP/updater/Updater.swift" ] && printf '%s' "$out" | grep -q 'Sparkle: your app keeps updating through Sparkle' && ( cd "$SP" && . scripts/lib.sh && [ "$(manifest_meta version)" = 2.4.3 ] ) \
  && ok "Sparkle app: no second updater, version from MARKETING_VERSION" || bad "Sparkle app got a second updater (or no version)"
# An Xcode project that builds a Mac app (exelban/stats), no --type or --bundle-id: an app, its own bundle id
XA="$WORK/xcode-app"; mkdir -p "$XA/Stats.xcodeproj"
printf 'productType = "com.apple.product-type.application";\nSDKROOT = macosx;\nPRODUCT_BUNDLE_IDENTIFIER = eu.example.Stats;\nPRODUCT_BUNDLE_IDENTIFIER = eu.example.Stats.Widgets;\n' > "$XA/Stats.xcodeproj/project.pbxproj"
sh bin/shipcrate init "$XA" --yes --name Stats --repo o/stats --tap none >/dev/null 2>&1
grep -q "^TYPE='app'" "$XA/release.conf" && grep -q "^BUNDLE_ID='eu.example.Stats'" "$XA/release.conf" \
  && ok "Xcode Mac app detected as an app, bundle id from the project" || bad "Xcode Mac app: $(grep -E '^(TYPE|BUNDLE_ID)=' "$XA/release.conf" 2>/dev/null | tr '\n' ' ')"
# alt-tab-macos: no SDKROOT in the project, the bundle id lives in an .xcconfig and the project only names its tests
XB="$WORK/xcode-app2"; mkdir -p "$XB/AltTab.xcodeproj" "$XB/config"
printf 'productType = "com.apple.product-type.application";\nPRODUCT_BUNDLE_IDENTIFIER = "com.example.alttab.unit-tests";\n' > "$XB/AltTab.xcodeproj/project.pbxproj"
printf 'PRODUCT_BUNDLE_IDENTIFIER = com.example.alttab\n' > "$XB/config/base.xcconfig"
sh bin/shipcrate init "$XB" --yes --name AltTab --repo o/alttab --tap none >/dev/null 2>&1
grep -q "^TYPE='app'" "$XB/release.conf" && grep -q "^BUNDLE_ID='com.example.alttab'" "$XB/release.conf" \
  && ok "Xcode app without SDKROOT, bundle id from .xcconfig (not its tests)" || bad "alt-tab-like app: $(grep -E '^(TYPE|BUNDLE_ID)=' "$XB/release.conf" 2>/dev/null | tr '\n' ' ')"
# A Gradle project (pinterest/ktlint): its own build, not a Rust guess
KG="$WORK/gradle"; mkdir -p "$KG"; echo 'plugins { kotlin("jvm") }' > "$KG/build.gradle.kts"
sh bin/shipcrate init "$KG" --yes --name kg --type cli --repo o/kg --tap none >/dev/null 2>&1
grep -q 'cargo' "$KG/release.conf" && bad "Gradle project got a Rust build" || ok "Gradle project: its own build, not Rust (ktlint)"
# notify-test: a pretend newer release on 127.0.0.1 reaches the program, the real cache isn't used
NT=$(cd examples/node-cli && sh ../../bin/shipcrate notify-test --kind security -- sh -c 'curl -s "$HELLO_NODE_UPDATE_MANIFEST"; echo " cache=$XDG_CACHE_HOME"' 2>&1)
printf '%s' "$NT" | grep -q '"version":"1.0.1"' && printf '%s' "$NT" | grep -q '"security":true' && printf '%s' "$NT" | grep -q 'cache=.*shipcrate-notify-test' \
  && ok "notify-test serves a pretend release locally" || bad "notify-test: $NT"
# A project's own scripts/release.sh (kalfasyan/desto): shipcrate must never run it
# A hand-released app keeps the file name it ships today (Rectangle2.0.5.zip), read from its last release (gh faked)
FG="$WORK/fakegh"; mkdir -p "$FG"; printf '#!/bin/sh\ncase "$*" in *tagName*) echo v2.0.5 ;; *assets*) printf "Rectangle2.0.5.dmg\\nRectangle2.0.5.zip\\nRectangle112-111.delta\\n" ;; esac\n' > "$FG/gh"; chmod +x "$FG/gh"
XR="$WORK/xcode-rect"; mkdir -p "$XR"; cp -R "$XA/Stats.xcodeproj" "$XR/Rectangle.xcodeproj"; git -C "$XR" init -q
PATH="$FG:$PATH" sh bin/shipcrate init "$XR" --yes --name Rectangle --repo o/rect --tap none >/dev/null 2>&1
grep -q "^ASSET='Rectangle{version}.zip'" "$XR/release.conf" && ok "hand-released app keeps its own file name (Rectangle{version}.zip)" || bad "app file name: $(grep '^ASSET=' "$XR/release.conf" 2>/dev/null)"
XS="$WORK/xcode-pkg"; mkdir -p "$XS/T.xcodeproj"; cp "$XA/Stats.xcodeproj/project.pbxproj" "$XS/T.xcodeproj/"
printf '// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: "t", products: [.executable(name: "t", targets: ["T"])], targets: [.executableTarget(name: "T")])\n' > "$XS/Package.swift"
sh bin/shipcrate init "$XS" --yes --name t --repo o/t --tap none >/dev/null 2>&1
grep -q "^TYPE='cli'" "$XS/release.conf" && ok "a Swift package program with a companion app stays a cli (SwiftFormat)" || bad "SwiftFormat-like: $(grep '^TYPE=' "$XS/release.conf" 2>/dev/null)"
OR="$WORK/own-release"; mkdir -p "$OR/scripts"; printf '#!/bin/sh\ntouch "%s/OWN-RELEASE-RAN"\n' "$WORK" > "$OR/scripts/release.sh"
sh bin/shipcrate init "$OR" --yes --name orr --type cli --lang python --repo o/orr --tap none >/dev/null
( cd "$OR" && git init -q && sh "$K/bin/shipcrate" plan 1.0.0 >/dev/null 2>&1 ); [ ! -e "$WORK/OWN-RELEASE-RAN" ] && ok "shipcrate never runs a project's own scripts/release.sh" || bad "shipcrate ran the project's own release.sh!"
# …and shipcrate's goes beside it (ruff, uv): scripts/shipcrate-release.sh, called by every file shipcrate writes
grep -q 'OWN-RELEASE-RAN' "$OR/scripts/release.sh" && [ -f "$OR/scripts/shipcrate-release.sh" ] && grep -q ' scripts/shipcrate-release.sh$' "$OR/.shipcrate/files.sha256" \
  && ! grep -rqs 'scripts/release\.sh' "$OR/scripts/shipcrate-release.sh" "$OR/.github" "$OR/.githooks" "$OR/tests/shipcrate" \
  && ok "own scripts/release.sh kept; shipcrate's is scripts/shipcrate-release.sh and its files call that one" || bad "clash layout: $(ls "$OR/scripts" | tr '\n' ' ')"
sh bin/shipcrate init "$OR" --yes --name orr --type cli --lang python --repo o/orr --tap none >/dev/null
[ ! -e "$OR/scripts/shipcrate-shipcrate-release.sh" ] && grep -q 'OWN-RELEASE-RAN' "$OR/scripts/release.sh" \
  && ok "a second init (as sync does) keeps the same layout" || bad "second init changed the clash layout"
( cd "$OR" && sh "$K/bin/shipcrate" plan 1.0.0 2>&1 | grep -q "isn't shipcrate's\|your project's own script" ) && bad "plan still refuses with shipcrate's copy beside theirs" || ok "plan runs shipcrate's copy (scripts/shipcrate-release.sh)"
# Calendar versions (jdx/mise: 2026.11.14): an old month moves to this month's .0, even after a breaking change
CV="$WORK/calver-month"; mkdir -p "$CV"; printf '[package]\nname = "cv"\nversion = "2001.3.4"\n' > "$CV/Cargo.toml"
( cd "$CV" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: a" && git tag v2001.3.4 && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "feat!: b" )
sh bin/shipcrate init "$CV" --yes --type cli --lang rust --repo o/cv --tap none >/dev/null
CVW="$(date -u +%Y).$(date -u +%m | sed 's/^0//').0"
( cd "$CV" && [ "$(sh scripts/changelog.sh --version 2>/dev/null)" = "$CVW" ] ) \
  && ok "calendar versions: the next is this month's ($CVW), not 2002.0.0" || bad "calver next=$(cd "$CV" && sh scripts/changelog.sh --version 2>&1 | tail -1), wanted $CVW"
# Two-digit-year calendar versions (helix: 25.07, 25.07.1): this month as YY.MM, never 26.0.0
HX="$WORK/calver-yy"; mkdir -p "$HX"; printf '[package]\nname = "hx"\nversion = "1.0.0"\n' > "$HX/Cargo.toml"
YY=$(date -u +%y); ( cd "$HX" && git init -q && for t in $((YY-1)).07 $((YY-1)).07.1; do git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: $t" && git tag "$t"; sleep 1; done && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "feat!: big" )
sh bin/shipcrate init "$HX" --yes --type cli --lang rust --repo o/hx --tap none >/dev/null 2>&1
HXW="$YY.$(date -u +%m)"
( cd "$HX" && [ "$(sh scripts/changelog.sh --version 2>/dev/null)" = "$HXW" ] ) && ok "two-digit calendar versions (helix): next is $HXW" || bad "helix-like next=$(cd "$HX" && sh scripts/changelog.sh --version 2>&1 | tail -1), wanted $HXW"
# Day calendar versions (yazi: v26.8.15, v26.9.1): the next is today's date
YZ="$WORK/calver-day"; mkdir -p "$YZ"; printf '[package]\nname = "yz"\nversion = "1.0.0"\n' > "$YZ/Cargo.toml"
( cd "$YZ" && git init -q && for t in v$YY.8.15 v$YY.9.1; do git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: $t" && git tag "$t"; sleep 1; done && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "feat!: big" ) 2>/dev/null
sh bin/shipcrate init "$YZ" --yes --type cli --lang rust --repo o/yz --tap none >/dev/null 2>&1
YZW="$YY.$(date -u +%m | sed 's/^0//').$(date -u +%d | sed 's/^0//')"
( cd "$YZ" && [ "$(sh scripts/changelog.sh --version 2>/dev/null)" = "$YZW" ] ) && ok "day calendar versions (yazi): next is $YZW" || bad "yazi-like next=$(cd "$YZ" && sh scripts/changelog.sh --version 2>&1 | tail -1), wanted $YZW"
# Padded four-digit day versions (bat-extras: v2024.06.01, v2024.08.24): today's date, zero-padded
BX="$WORK/calver-pad"; mkdir -p "$BX"; printf '[package]\nname = "bx"\nversion = "1.0.0"\n' > "$BX/Cargo.toml"
( cd "$BX" && git init -q && for t in v2024.06.01 v2024.08.24; do git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: $t" && git tag "$t"; sleep 1; done && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: x" ) 2>/dev/null
sh bin/shipcrate init "$BX" --yes --type cli --lang rust --repo o/bx --tap none >/dev/null 2>&1
BXW="$(date -u +%Y.%m.%d)"
( cd "$BX" && [ "$(sh scripts/changelog.sh --version 2>/dev/null)" = "$BXW" ] ) && ok "padded day versions (bat-extras): next is $BXW" || bad "bat-extras-like next=$(cd "$BX" && sh scripts/changelog.sh --version 2>&1 | tail -1), wanted $BXW"
# Release files all named after another word (neovim ships nvim-…): that word is the program
NV="$WORK/neovim"; NB="$WORK/nvim-gh"; mkdir -p "$NV/.github/workflows" "$NB"; printf 'on:\n  push:\n    tags: ["v*"]\njobs:\n  r:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: softprops/action-gh-release@v2\n' > "$NV/.github/workflows/release.yml"; printf 'cmake_minimum_required(VERSION 3.16)\nproject(neovim C)\n' > "$NV/CMakeLists.txt"
printf '#!/bin/sh\ncase "$*" in\n  "release list"*) echo v0.12.6 ;;\n  "release view"*) printf "nvim-linux-x86_64.tar.gz\\nnvim-macos-arm64.tar.gz\\nnvim-win64.zip\\n" ;;\n  *) exit 1 ;;\nesac\n' > "$NB/gh"; chmod +x "$NB/gh"
( cd "$NV" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m init && git tag v0.12.6 ) 2>/dev/null
PATH="$NB:$PATH" sh bin/shipcrate init "$NV" --yes --type cli --repo o/neovim --tap none >/dev/null 2>&1
grep -q "^BINARY='nvim'" "$NV/release.conf" && ok "program named by its release files (neovim: nvim-…)" || bad "neovim: $(grep '^BINARY' "$NV/release.conf" 2>&1)"
# a release with no platform files (desto: Python wheels only) still sets up
printf '#!/bin/sh\ncase "$*" in\n  "release list"*) echo v0.12.6 ;;\n  "release view"*) echo editor.whl ;;\n  *) exit 1 ;;\nesac\n' > "$NB/gh"; rm -f "$NV/release.conf"
PATH="$NB:$PATH" sh bin/shipcrate init "$NV" --yes --type cli --repo o/neovim --tap none >/dev/null 2>&1 && [ -f "$NV/release.conf" ] && ok "a release with no platform files still sets up (desto)" || bad "no platform files: init failed"
# Go programs in cmd/ with variants (redpanda connect: cmd/redpanda-connect and cmd/redpanda-connect-cloud, files for both): the plain one
GV="$WORK/gocmds"; mkdir -p "$GV/.github/workflows" "$GV/cmd/stream" "$GV/cmd/stream-cloud" "$GV/cmd/stream-ai"; cp "$NV/.github/workflows/release.yml" "$GV/.github/workflows/"
printf 'module example.com/gocmds\n\ngo 1.22\n' > "$GV/go.mod"; printf 'package lib\n' > "$GV/lib.go"
for c in stream stream-cloud stream-ai; do printf 'package main\n\nfunc main() {}\n' > "$GV/cmd/$c/main.go"; done
printf '#!/bin/sh\ncase "$*" in\n  "release list"*) echo v4.120.0 ;;\n  "release view"*) printf "stream-cloud_4.120.0_darwin_arm64.tar.gz\\nstream-cloud_4.120.0_linux_amd64.tar.gz\\nstream_4.120.0_darwin_arm64.tar.gz\\nstream_4.120.0_linux_amd64.tar.gz\\n" ;;\n  *) exit 1 ;;\nesac\n' > "$NB/gh"; chmod +x "$NB/gh"
( cd "$GV" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m init && git tag v4.120.0 ) 2>/dev/null
PATH="$NB:$PATH" sh bin/shipcrate init "$GV" --yes --type cli --lang go --repo o/gocmds --tap none >/dev/null 2>&1
grep -q "^BINARY='stream'" "$GV/release.conf" && grep -q "^ASSET_linux_x64='stream_{version}_linux_amd64.tar.gz'" "$GV/release.conf" && ok "Go cmd/ variants with release files for several: the plain program (redpanda-connect, not -cloud)" || bad "go cmd variants: $(grep -E '^(BINARY|ASSET_linux_x64)=' "$GV/release.conf" 2>&1)"
# A project that changed its numbering (flyctl: v2023.11.0 three years ago, now v0.5.22, plus v2026.10.28-pr5332.1 build tags)
FT="$WORK/renumbered"; mkdir -p "$FT"; ( cd "$FT" && git init -q &&
  GIT_COMMITTER_DATE='2023-11-01T00:00:00' git -c user.email=t@x -c user.name=t commit -q --allow-empty -m old && git tag v2023.11.0 &&
  git -c user.email=t@x -c user.name=t commit -q --allow-empty -m new && git tag v0.5.22 && git tag v2026.10.28-pr5332.1 ) 2>/dev/null
r=$(cd "$FT" && sh -c '. "$1"; TAG_PREFIX=v; echo "$(release_tags stable | head -1) $(release_tags | head -1) $(release_tags recent | tr "\n" " ")"' sh "$OLDPWD/templates/common/scripts/lib.sh")
[ "$r" = "v0.5.22 v0.5.22 v0.5.22 " ] && ok "a changed numbering: the newest scheme is the latest release, far-off build tags aren't betas (flyctl)" || bad "renumbered tags: $r"
# GoReleaser with one build per platform (cosign: binary: cosign-linux-{{ .Arch }}, then cosign-linux-pivkey-…): cosign
CS="$WORK/signer"; mkdir -p "$CS"; printf 'module github.com/o/signer\n\ngo 1.21\n' > "$CS/go.mod"
printf 'version: 2\nbuilds:\n  - id: linux\n    binary: cosign-linux-{{ .Arch }}\n  - id: pivkey\n    binary: cosign-linux-pivkey-pkcs11key-amd64\n  - id: darwin-arm64\n    binary: cosign-darwin-arm64\n' > "$CS/.goreleaser.yaml"
sh bin/shipcrate init "$CS" --yes --type cli --lang go --repo o/signer --tap none >/dev/null 2>&1
grep -q "^BINARY='cosign'" "$CS/release.conf" && ok "GoReleaser builds per platform: the name before the platform (cosign)" || bad "cosign: $(grep '^BINARY' "$CS/release.conf" 2>&1)"
# A checksum list with SHA-512 (caddy_2.11.9_checksums.txt): the file is checked with SHA-512; a wrong one is still refused
CD="$WORK/caddy"; CG="$WORK/caddy-gh"; CF="$WORK/caddy-files"; mkdir -p "$CD" "$CG" "$CF"; printf 'module github.com/o/caddy\n\ngo 1.21\n' > "$CD/go.mod"
sh bin/shipcrate init "$CD" --yes --type cli --lang go --repo o/caddy --tap none >/dev/null 2>&1
sed -i.bak "s/^ASSET=.*/ASSET='caddy_{version}_{target}.tar.gz'/; s/^TARGETS=.*/TARGETS='linux-x64'/; s/^RELEASE_BY=.*/RELEASE_BY='goreleaser'/" "$CD/release.conf"
printf 'program' > "$CF/caddy_1.0.0_linux-x64.tar.gz"
( cd "$CF" && (shasum -a 512 caddy_1.0.0_linux-x64.tar.gz 2>/dev/null || sha512sum caddy_1.0.0_linux-x64.tar.gz) > caddy_1.0.0_checksums.txt )
cat > "$CG/gh" <<GH
#!/bin/sh
case "\$*" in
  "release view"*body*) echo notes ;;
  "release view"*) ls "$CF" ;;
  "release download"*) p=\$(printf '%s\\n' "\$@" | sed -n '/--pattern/{n;p;}'); o=\$(printf '%s\\n' "\$@" | sed -n '/--output/{n;p;}'); d=\$(printf '%s\\n' "\$@" | sed -n '/--dir/{n;p;}')
    if [ -n "\$o" ]; then cp "$CF/\$p" "\$o"; else cp "$CF/\$p" "\$d/"; fi ;;
  *) exit 1 ;;
esac
GH
chmod +x "$CG/gh"
( cd "$CD" && PATH="$CG:$PATH" WAIT_MINUTES=0 sh scripts/adopt-manifest.sh v1.0.0 --no-upload >/dev/null 2>&1 ) && ok "SHA-512 checksum list accepted (caddy)" || bad "caddy: SHA-512 list refused: $(cd "$CD" && PATH="$CG:$PATH" sh scripts/adopt-manifest.sh v1.0.0 --no-upload 2>&1 | tail -1)"
printf 'tampered' > "$CF/caddy_1.0.0_linux-x64.tar.gz"
( cd "$CD" && PATH="$CG:$PATH" WAIT_MINUTES=0 sh scripts/adopt-manifest.sh v1.0.0 --no-upload 2>&1 | grep -q "doesn't match" ) && ok "a file that doesn't match a SHA-512 list is refused" || bad "tampered file passed a SHA-512 list"
# ES modules only under tests/ (arcane: tests/package.json "type": "module"): the Node updater and its test are .cjs
AR="$WORK/arcane"; mkdir -p "$AR/tests"; printf '{\n  "name": "ar",\n  "version": "1.0.0",\n  "private": true\n}\n' > "$AR/package.json"; printf '{\n  "type": "module"\n}\n' > "$AR/tests/package.json"
sh bin/shipcrate init "$AR" --yes --type cli --lang node --repo o/ar --tap none >/dev/null 2>&1
[ -f "$AR/tests/shipcrate/update-check.test.cjs" ] && ( cd "$AR" && git init -q && sh tests/shipcrate/run.sh >/dev/null 2>&1 ) && ok "ES modules under tests/ (arcane): Node updater tests pass as .cjs" || bad "arcane: $(ls "$AR/tests/shipcrate" 2>&1 | tr '\n' ' ')"
# A product's own manifest folder (monorepo, LIVE_DIR): sync keeps it (an empty copy has no tags to find it from)
LD="$WORK/livedir"; mkdir -p "$LD"; printf '{\n  "name": "mono",\n  "version": "1.0.0"\n}\n' > "$LD/package.json"
sh bin/shipcrate init "$LD" --yes --type cli --lang node --repo o/mono --tap none --live-dir mono >/dev/null 2>&1
grep -q "shipcrate-channel/mono/latest.json" "$LD/updater/update-check.js" && ( cd "$LD" && git init -q && ! sh "$K/bin/shipcrate" sync --allow-dev --yes --dry-run 2>&1 | grep -qE '^\s+[+~✎] ' ) \
  && ok "sync keeps a product's own manifest folder (LIVE_DIR, arcane)" || bad "LIVE_DIR lost on sync: $(cd "$LD" && sh "$K/bin/shipcrate" sync --allow-dev --yes --dry-run 2>&1 | grep -E '^\s+[+~✎] ' | head -2)"
# A Mac app whose Xcode project is one folder down (osaurus: App/osaurus.xcodeproj): an app; a demo app there is not
NA="$WORK/nested-app"; mkdir -p "$NA/App/Nest.xcodeproj"; printf 'productType = "com.apple.product-type.application";\nSDKROOT = macosx;\n' > "$NA/App/Nest.xcodeproj/project.pbxproj"
sh bin/shipcrate init "$NA" --yes --lang swift --repo o/nest --tap none >/dev/null 2>&1
ND="$WORK/nested-demo"; mkdir -p "$ND/Examples/Demo.xcodeproj"; printf 'productType = "com.apple.product-type.application";\nSDKROOT = macosx;\n' > "$ND/Examples/Demo.xcodeproj/project.pbxproj"; printf '// swift-tools-version:5.9\n' > "$ND/Package.swift"
sh bin/shipcrate init "$ND" --yes --lang swift --repo o/demo --tap none >/dev/null 2>&1
grep -q "^TYPE='app'" "$NA/release.conf" && grep -q "^TYPE='cli'" "$ND/release.conf" && ok "Xcode app one folder down is an app; an Examples/ demo app is not" || bad "nested app: $(grep -h '^TYPE' "$NA/release.conf" "$ND/release.conf" | tr '\n' ' ')"
# Platform-only file names plus a stray file named after the program (sad: aarch64-apple-darwin.zip, sad.spec)
SD=$(sh -c '. templates/common/scripts/lib.sh; printf "%s\n" aarch64-apple-darwin.zip x86_64-unknown-linux-gnu.zip sad.spec | infer_assets 0.4.33 sad')
printf '%s\n' "$SD" | grep -q '^macos-arm64 aarch64-apple-darwin.zip$' && ok "platform-only file names (sad) are read, sad.spec doesn't hide them" || bad "sad-like names: $SD"
# Single-number releases with a letter prefix (gokcehan/lf: r41, r42): TAG_PREFIX r, next is 43
LF="$WORK/lfnum"; mkdir -p "$LF"; printf 'module example.com/lf\n\ngo 1.21\n' > "$LF/go.mod"; printf 'package main\n\nfunc main() {}\n' > "$LF/main.go"
( cd "$LF" && git init -q && for t in r40 r41 r42; do git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: $t" && git tag "$t"; sleep 1; done && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "feat: new" ) 2>/dev/null
sh bin/shipcrate init "$LF" --yes --name lf --type cli --lang go --repo o/lf --tap none >/dev/null 2>&1
grep -q "^TAG_PREFIX='r'" "$LF/release.conf" && ( cd "$LF" && [ "$(sh scripts/changelog.sh --version 2>/dev/null)" = 43 ] ) \
  && ok "single-number releases (lf: r42): TAG_PREFIX='r', next is 43" || bad "lf-like: $(grep '^TAG_PREFIX' "$LF/release.conf") next=$(cd "$LF" && sh scripts/changelog.sh --version 2>&1 | tail -1)"
grep -q 'in (:) echo' templates/common/scripts/release.sh && ok "release plan: Set ver shows one line (Go: from the tag)" || bad "release plan Set ver row"
# Tags without any prefix (blacknon/hwatch: 0.4.2)
NP="$WORK/noprefix"; mkdir -p "$NP"; printf '[package]\nname = "np"\nversion = "0.4.2"\n' > "$NP/Cargo.toml"
( cd "$NP" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: a" && git tag 0.4.2 && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: b" )
sh bin/shipcrate init "$NP" --yes --type cli --lang rust --repo o/np --tap none >/dev/null
grep -q "^TAG_PREFIX=''" "$NP/release.conf" && ( cd "$NP" && [ "$(sh scripts/changelog.sh --version 2>/dev/null)" = 0.4.3 ] ) \
  && ok "tags without a prefix (0.4.2): TAG_PREFIX='' and the next version is 0.4.3" || bad "no-prefix tags: $(grep '^TAG_PREFIX' "$NP/release.conf") next=$(cd "$NP" && sh scripts/changelog.sh --version 2>&1 | tail -1)"
grep -q 'tags: \["\[0-9\]\*"\]' "$NP/.github/workflows/release.yml" && grep -q 'TAG="${TAG_PREFIX-v}$V"' "$NP/scripts/release.sh" && ! grep -q '"v$V"' "$NP/scripts/release.sh" \
  && ok "no-prefix tags: the release workflow starts on [0-9]* tags and release.sh tags 0.4.3, not v0.4.3" || bad "no-prefix tags: workflow trigger or release tag still assumes v"
# Calendar versions after old v tags (helix: v0.6.0 … then 25.07, 25.07.1): the newest style wins
CP="$WORK/calver"; mkdir -p "$CP"; printf '[package]\nname = "cv"\nversion = "0.1.0"\n' > "$CP/Cargo.toml"
( cd "$CP" && git init -q && for t in v0.1.0 v0.2.0 v0.3.0 v0.4.0 v0.5.0 v0.6.0 22.03 22.05 23.10 25.07 25.07.1; do git -c user.email=t@x -c user.name=t commit -q --allow-empty -m "fix: $t" && git tag "$t"; sleep 1; done ) 2>/dev/null
sh bin/shipcrate init "$CP" --yes --type cli --lang rust --repo o/cv --tap none >/dev/null
grep -q "^TAG_PREFIX=''" "$CP/release.conf" && ok "calendar tags (25.07, 25.07.1) after old v tags: TAG_PREFIX=''" || bad "calendar tags: $(grep '^TAG_PREFIX' "$CP/release.conf")"
# A release workflow started by hand (hwatch, apify-cli): found by what it does, not by its trigger
MD="$WORK/manual"; mkdir -p "$MD/.github/workflows"; printf '[package]\nname = "md"\nversion = "1.0.0"\n' > "$MD/Cargo.toml"
printf 'on:\n  workflow_dispatch:\njobs:\n  r:\n    steps:\n      - run: cargo publish\n' > "$MD/.github/workflows/publish-crates.yml"
printf 'on:\n  workflow_dispatch:\njobs:\n  r:\n    steps:\n      - uses: softprops/action-gh-release@0000000000000000000000000000000000000000\n' > "$MD/.github/workflows/release.yml"
sh bin/shipcrate init "$MD" --yes --type cli --lang rust --repo o/md --tap none >/dev/null
grep -q "^RELEASE_BY='workflow:release.yml'" "$MD/.github/../release.conf" 2>/dev/null || grep -q "^RELEASE_BY='workflow:release.yml'" "$MD/release.conf" \
  && ok "hand-started release workflow detected (the one making GitHub releases wins over a package publisher)" || bad "manual release workflow: $(grep '^RELEASE_BY' "$MD/release.conf")"
# The command users type, not the package name: Cargo [[bin]] in a workspace member (ast-grep), package.json bin
BN="$WORK/binname"; mkdir -p "$BN/crates/cli"; printf '[workspace]\nmembers = ["crates/*"]\n' > "$BN/Cargo.toml"
printf '[package]\nname = "ast-grep-cli"\nversion = "0.51.3"\n\n[[bin]]\nname = "ast-grep"\npath = "src/main.rs"\n' > "$BN/crates/cli/Cargo.toml"
sh bin/shipcrate init "$BN" --yes --name ast-grep --type cli --lang rust --repo o/ag --tap none >/dev/null
BJ="$WORK/binjs"; mkdir -p "$BJ"; printf '{\n\t"name": "apify-cli",\n\t"version": "1.0.0",\n\t"bin": {\n\t\t"actor": "a.js",\n\t\t"apify": "b.js"\n\t}\n}\n' > "$BJ/package.json"
sh bin/shipcrate init "$BJ" --yes --type cli --lang node --repo o/apify-cli --tap none >/dev/null
grep -q "^BINARY='ast-grep'" "$BN/release.conf" && grep -q "^BINARY='apify'" "$BJ/release.conf" \
  && ok "binary = the command users type (Cargo [[bin]] in a workspace; package.json bin matching the package)" || bad "binary names: $(grep -h '^BINARY' "$BN/release.conf" "$BJ/release.conf" | tr '\n' ' ')"
# Hand-named releases (TomBadash/Mouser): one name per platform; and audit says when it can't simulate adopting
( cd "$AD" && . scripts/lib.sh && ASSET='x-{target}.zip' ASSET_macos_x64='Mouser-macOS-intel.zip' && V=1.0.0 && export ASSET_macos_x64 \
  && [ "$(asset_for macos-x64)" = Mouser-macOS-intel.zip ] && [ "$(asset_for macos-arm64)" = x-macos-arm64.zip ] ) \
  && ok "ASSET_<target>: a name for one platform wins over the pattern" || bad "per-platform ASSET names"
NL="$WORK/nolang"; mkdir -p "$NL"; echo "readme" > "$NL/README.md"; ( cd "$NL" && git init -q )
( cd "$NL" && sh "$K/bin/shipcrate" audit 2>&1 | grep -q "couldn't simulate adopting" ) && ok "audit says when it can't simulate adopting (no false 'adds 0 files')" || bad "audit hid a failed simulation"
# Any language (a C project with a Makefile: hax): --lang other, no updater; and * in names (music-rpc's commit hash)
OT="$WORK/other"; mkdir -p "$OT"; printf 'all:\n\tcc -o ot main.c\n' > "$OT/Makefile"
sh bin/shipcrate init "$OT" --yes --name ot --type cli --repo o/ot --tap none >/dev/null 2>&1
grep -q "^KIT_LANG='other'" "$OT/release.conf" && [ ! -d "$OT/updater" ] && ( cd "$OT" && git init -q && sh tests/shipcrate/run.sh >/dev/null 2>&1 ) \
  && ok "any language (Makefile): --lang other, no updater, shipped tests pass" || bad "--lang other"
( cd "$AD" && . scripts/lib.sh && ASSET='m-*-{triple}.zip' && V=1.0.0 && [ "$(asset_for macos-arm64)" = 'm-*-aarch64-apple-darwin.zip' ] ) && ok "names may hold * (resolved against the release, exactly one match)" || bad "wildcard names"
# Several products in one repo (githits: v0.41.0 for the CLI, mcp-v0.41.0 for the MCP server, "latest" = the MCP's)
MR="$WORK/mono"; mkdir -p "$MR/.github/workflows"; printf '{\n  "name": "gh",\n  "version": "0.41.0"\n}\n' > "$MR/package.json"
for w in release mcp-release; do printf 'on:\n  push:\n    tags: ["v*"]\njobs:\n  r:\n    steps:\n      - run: gh release create x\n' > "$MR/.github/workflows/$w.yml"; done
( cd "$MR" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m a && for t in v0.40.0 mcp-v0.40.0 v0.41.0 mcp-v0.41.0; do git -c user.email=t@x -c user.name=t tag -a $t -m $t; sleep 1; done )   # released alternately, as githits does
sh bin/shipcrate init "$MR" --yes --name gh --type cli --lang node --repo o/gh --tap none >/dev/null
grep -q "^TAG_PREFIX='v'" "$MR/release.conf" && grep -q "^LIVE_DIR='gh'" "$MR/release.conf" && grep -q "^RELEASE_BY='workflow:release.yml'" "$MR/release.conf" \
  && grep -q 'shipcrate-channel/gh/latest.json' "$MR/updater/update-check.js" \
  && ok "monorepo: this product's tags, its own manifest folder (not GitHub's 'latest'), its own workflow" || bad "monorepo: $(grep -E '^(TAG_PREFIX|LIVE_DIR|RELEASE_BY)=' "$MR/release.conf" | tr '\n' ' ')"
# A project that changed its tag style once (pyEzvizApi: 1.0.4.9 → v2.8.0) is not a monorepo
TS="$WORK/tagstyle"; mkdir -p "$TS"; printf '[project]\nname = "ts"\nversion = "2.8.0"\n' > "$TS/pyproject.toml"
( cd "$TS" && git init -q && git -c user.email=t@x -c user.name=t commit -q --allow-empty -m a && for t in 1.0.3 1.0.4 1.0.5; do git tag $t; sleep 1; done && for t in v2.0.0 v2.1.0 v2.2.0; do git tag -a $t -m $t; sleep 1; done ) 2>/dev/null
sh bin/shipcrate init "$TS" --yes --type cli --lang python --repo o/ts --tap none >/dev/null
grep -q "^LIVE_DIR=''" "$TS/release.conf" && grep -q "^TAG_PREFIX='v'" "$TS/release.conf" && ok "a changed tag style (1.0.4 → v2.0.0) isn't taken for a monorepo" || bad "tag style change: $(grep -E '^(LIVE_DIR|TAG_PREFIX)=' "$TS/release.conf" | tr '\n' ' ')"
ANO="$WORK/ad-no"; mkdir -p "$ANO"; cp "$AD/Cargo.toml" "$AD/dist-workspace.toml" "$ANO/"
sh bin/shipcrate init "$ANO" --yes --no-adopt --type cli --lang rust --repo o/xl >/dev/null
grep -q "^RELEASE_BY='shipcrate'" "$ANO/release.conf" && [ -f "$ANO/.github/workflows/release.yml" ] && ok "--no-adopt keeps shipcrate's own release workflow" || bad "--no-adopt ignored"

# webhook-test.sh: valid sample bodies, a valid Postman collection, and a full run against the demo receiver.
WH="$WORK/wh"; mkdir -p "$WH"; sh bin/shipcrate init "$WH" --yes --name wh --type cli --lang python --repo e/wh >/dev/null
okj=1; for e in release security announcement yank; do (cd "$WH" && sh scripts/webhook-test.sh --print $e) | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null || okj=0; done
[ $okj = 1 ] && ok "webhook samples are valid JSON" || bad "a webhook sample isn't valid JSON"
(cd "$WH" && sh scripts/webhook-test.sh --postman c.json >/dev/null) && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert len(d["item"])==5' "$WH/c.json" 2>/dev/null && ok "Postman collection is valid" || bad "Postman collection is invalid"
if command -v node >/dev/null && command -v openssl >/dev/null; then
  PORTW=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  RELEASE_WEBHOOK_SECRET=t PORT=$PORTW node examples/notify-receiver/server.js >/dev/null 2>&1 & RP=$!
  i=0; until curl -s "http://127.0.0.1:$PORTW" >/dev/null 2>&1 || [ $i -ge 50 ]; do i=$((i+1)); sleep 0.1; done
  (cd "$WH" && RELEASE_WEBHOOK_SECRET=t sh scripts/webhook-test.sh --url "http://127.0.0.1:$PORTW" >/dev/null) && ok "webhook test passes against the demo receiver" || bad "webhook test failed against the demo receiver"
  OUTW=$(cd "$WH" && RELEASE_WEBHOOK_SECRET=wrong sh scripts/webhook-test.sh --url "http://127.0.0.1:$PORTW" --event yank 2>&1 || true)
  printf '%s' "$OUTW" | grep -q 'yank: signed (accepted) *401' && ok "webhook test catches a wrong secret" || bad "webhook test missed a wrong secret: $OUTW"
  # a receiver that accepts anything must fail the test, with a warning
  PORTL=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  python3 -I -c 'import http.server,sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def do_POST(self): self.rfile.read(int(self.headers.get("Content-Length",0))); self.send_response(200); self.end_headers()
http.server.HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()' "$PORTL" & LP=$!
  sleep 0.5; OUTL=$(cd "$WH" && RELEASE_WEBHOOK_SECRET=t sh scripts/webhook-test.sh --url "http://127.0.0.1:$PORTL" --event release 2>&1); rcl=$?
  [ $rcl != 0 ] && printf '%s' "$OUTL" | grep -q 'fake a release' && ok "webhook test flags a receiver that skips the signature check" || bad "lax receiver not flagged: $OUTL"
  kill $LP 2>/dev/null; wait $LP 2>/dev/null
  OUTD=$(cd "$WH" && RELEASE_WEBHOOK_SECRET=t sh scripts/webhook-test.sh --url "http://127.0.0.1:1" --event yank 2>&1 || true)
  printf '%s' "$OUTD" | grep -q 'no answer' && ok "webhook test explains a receiver that isn't running" || bad "receiver down: $OUTD"
  kill $RP 2>/dev/null; wait $RP 2>/dev/null || true
fi

# zellij: [[bin]] zellij-terminal plus src/main.rs (the program zellij); tms: [[bin]] whose path is src/main.rs
ZB="$WORK/zellijlike"; mkdir -p "$ZB/src"; touch "$ZB/src/main.rs"; printf '[package]\nname = "zellij"\n[[bin]]\nname = "zellij-terminal"\npath = "src/bin/t.rs"\n' > "$ZB/Cargo.toml"
TB="$WORK/tmslike"; mkdir -p "$TB/src"; touch "$TB/src/main.rs"; printf '[package]\nname = "tmux-sessionizer"\n[[bin]]\nname = "tms"\npath = "src/main.rs"\n' > "$TB/Cargo.toml"
z=$(cd "$ZB" && sh -c '. "$1"/templates/common/scripts/lib.sh; manifest_binary zellij' sh "$K"); t=$(cd "$TB" && sh -c '. "$1"/templates/common/scripts/lib.sh; manifest_binary tmux-sessionizer' sh "$K")
[ "$z" = zellij ] && [ "$t" = tms ] && ok "src/main.rs is the package's program unless a [[bin]] claims it (zellij, tms)" || bad "main.rs programs: zellij→$z tms→$t"
# Release file names → platforms (infer_assets), from real releases
echo "• release file names"
IA() { sh -c '. ./templates/common/scripts/lib.sh; infer_assets "$@"' sh "$@"; }
r=$(printf 'bottom_aarch64-linux-android.tar.gz\nbottom_aarch64-unknown-linux-gnu.tar.gz\n' | IA 0.15.0)
[ "$r" = "linux-arm64 bottom_aarch64-unknown-linux-gnu.tar.gz" ] && ok "Android builds aren't Linux (bottom)" || bad "android: $r"
r=$(printf 'w-2.8.0-x86_64-unknown-linux-gnu.deb.b3\nw-2.8.0-x86_64-unknown-linux-gnu.tar.xz.b3\nw-2.8.0-x86_64-unknown-linux-gnu.tar.xz\n' | IA 2.8.0)
[ "$r" = "linux-x64 w-{version}-x86_64-unknown-linux-gnu.tar.xz" ] && ok "BLAKE3 .b3 files are checksums (watchexec)" || bad "b3: $r"
r=$(printf 'deno-x86_64-unknown-linux-gnu.sha256sum\ndeno-x86_64-unknown-linux-gnu.from-2.9.7.bsdiff\ndeno-x86_64-unknown-linux-gnu.zip\n' | IA 2.9.8)
[ "$r" = "linux-x64 deno-x86_64-unknown-linux-gnu.zip" ] && ok ".sha256sum checksums and .bsdiff patches are skipped (deno)" || bad "deno files: $r"
r=$(printf 'fd-v10.5.2-x86_64-unknown-linux-gnu.tar.gz\nfd-v10.5.2-x86_64-unknown-linux-musl.tar.gz\n' | IA 10.5.2 | tr '\n' ' ')
[ "$r" = "linux-musl-x64 fd-v{version}-x86_64-unknown-linux-musl.tar.gz linux-x64 fd-v{version}-x86_64-unknown-linux-gnu.tar.gz " ] && ok "musl builds are listed as linux-musl-x64, glibc stays linux-x64 (fd)" || bad "musl: $r"
r=$(printf 'croc-web_v11.6.7_Linux-amd64.tar.gz\ncroc_v11.6.7_Linux-32bit.tar.gz\ncroc_v11.6.7_Linux-64bit.tar.gz\ncroc_v11.6.7_Linux-ARM.tar.gz\ncroc_v11.6.7_Windows-32bit.zip\ncroc_v11.6.7_Windows-64bit.zip\n' | IA 11.6.7 croc | tr '\n' ' ')
[ "$r" = "linux-x64 croc_v{version}_Linux-64bit.tar.gz windows-x64 croc_v{version}_Windows-64bit.zip " ] && ok "64bit is x64, 32bit and ARM are skipped, croc-web isn't croc (croc)" || bad "croc: $r"
r=$(printf 'horcrux_0.2_Darwin_32-bit.tar.gz\nhorcrux_0.2_Darwin_x86_64.tar.gz\nhorcrux_0.2_Linux_32-bit.tar.gz\nhorcrux_0.2_Linux_x86_64.tar.gz\n' | IA 0.2 horcrux | tr '\n' ' ')
[ "$r" = "linux-x64 horcrux_{version}_Linux_x86_64.tar.gz macos-x64 horcrux_{version}_Darwin_x86_64.tar.gz " ] && ok "32-bit builds are skipped (horcrux Darwin_32-bit)" || bad "horcrux: $r"
r=$(printf 'bob-linux-x86_64.zip\nbob-linux-arm.zip\nbob-macos-arm.zip\nbob-macos-x86_64.zip\n' | IA 1.0 bob | tr '\n' ' ')
[ "$r" = "linux-x64 bob-linux-x86_64.zip macos-arm64 bob-macos-arm.zip macos-x64 bob-macos-x86_64.zip " ] && ok "macOS arm is arm64, Linux arm is old ARM (bob)" || bad "bob: $r"
r=$(printf 'typst-riscv64gc-unknown-linux-gnu.tar.xz\ntypst-powerpc64le-unknown-linux-gnu.tar.xz\ntypst-x86_64-unknown-linux-musl.tar.xz\n' | IA 0.15.1 | tr '\n' ' ')
[ "$r" = "linux-musl-x64 typst-x86_64-unknown-linux-musl.tar.xz linux-x64 typst-x86_64-unknown-linux-musl.tar.xz " ] && ok "RISC-V and PowerPC builds are never taken for x64 (typst)" || bad "typst: $r"
r=$(printf 'tilt.0.37.9.linux-alpine.x86_64.tar.gz\ntilt.0.37.9.linux.x86_64.tar.gz\ntilt.0.37.9.linux.arm.tar.gz\n' | IA 0.37.9 | tr '\n' ' ')
[ "$r" = "linux-musl-x64 tilt.{version}.linux-alpine.x86_64.tar.gz linux-x64 tilt.{version}.linux.x86_64.tar.gz " ] && ok "Alpine builds (tilt linux-alpine) are the musl build, glibc stays linux-x64" || bad "tilt alpine: $r"
r=$(printf 'git-town_linux_arm_64.tar.gz\ngit-town_linux_intel_64.tar.gz\ngit-town_macos_arm_64.tar.gz\ngit-town_macos_intel_64.tar.gz\n' | IA 24.2.0 | tr '\n' ' ')
[ "$r" = "linux-arm64 git-town_linux_arm_64.tar.gz linux-x64 git-town_linux_intel_64.tar.gz macos-arm64 git-town_macos_arm_64.tar.gz macos-x64 git-town_macos_intel_64.tar.gz " ] && ok "arm_64 and intel_64 in file names (git-town)" || bad "git-town: $r"
r=$(printf 'hugo_0.170.1_darwin-universal.pkg\nhugo_0.170.1_linux-amd64.tar.gz\nhugo_0.170.1_linux-amd64.pkg\n' | IA 0.170.1 | tr '\n' ' ')
[ "$r" = "linux-x64 hugo_{version}_linux-amd64.tar.gz macos-arm64 hugo_{version}_darwin-universal.pkg macos-x64 hugo_{version}_darwin-universal.pkg " ] && ok "a Mac .pkg is used when it's the only Mac download (hugo)" || bad "hugo: $r"
grep -q 'pick macos-x64' templates/common/install.sh && grep -q 'install-rosetta' templates/common/install.sh && ok "Apple silicon falls back to an Intel-only build, and says when Rosetta is missing (mcfly)" || bad "install.sh: no Intel fallback on Apple silicon"
grep -q '\*linux-gnu\*) true' templates/common/install.sh && ok "install.sh on musl also refuses a build named linux-gnu (navi's compressed program hides its glibc marker)" || bad "install.sh: linux-gnu name check missing"
grep -q 'unzip -qo' templates/common/install.sh && grep -q 'ld-musl' templates/common/install.sh && ok "install.sh unzips on Linux and refuses glibc builds on musl" || bad "install.sh: Linux zip or musl check missing"
r=$(printf 'xleak-aarch64-apple-darwin-update\nxleak-aarch64-apple-darwin.tar.xz\nxleak-installer.sh\n' | IA 0)
[ "$r" = "macos-arm64 xleak-aarch64-apple-darwin.tar.xz" ] && ok "dist's NAME-update program and installer scripts skipped (xleak)" || bad "update: $r"
r=$(printf 'actor-1.0.0-darwin-arm64\napify-1.0.0-darwin-arm64\n' | IA 1.0.0 apify)
[ "$r" = "macos-arm64 apify-{version}-darwin-arm64" ] && ok "several programs: the files of the one asked for (apify, not actor)" || bad "pref: $r"
r=$(printf 'eza.exe_x86_64-pc-windows-gnu.tar.gz\neza.exe_x86_64-pc-windows-gnu.zip\n' | IA 0.23.5)
[ "$r" = "windows-x64 eza.exe_x86_64-pc-windows-gnu.zip" ] && ok "Windows: .zip over .tar.gz (eza, supabase)" || bad "zip: $r"
CB="$WORK/cratebins"; mkdir -p "$CB/crates/uv/src/bin" "$CB/crates/app"; printf '[package]\nname = "bottom"\n[[bin]]\nname = "btm"\n' > "$CB/Cargo.toml"; touch "$CB/crates/uv/src/bin/uv.rs"
printf '[package]\nname = "uv"\n' > "$CB/crates/uv/Cargo.toml"
r=$(cd "$CB" && sh -c '. "$1"/templates/common/scripts/lib.sh; manifest_binaries' sh "$K" | sort | tr '\n' ' ')
[ "$r" = "btm uv uv " ] || [ "$r" = "btm uv " ] && ok "program names: [[bin]] (btm, not package bottom) and src/bin/uv.rs" || bad "manifest_binaries: $r"

echo; [ $FAIL -eq 0 ] && echo "All init tests passed." || echo "$FAIL init test(s) failed."
exit $FAIL
