#!/bin/sh
# Attacks on shipcrate's own pieces, run by the gate: hostile project names, hostile release files and manifests.
# A pass means the attack was refused or stayed inside its temporary folder. sh tests/test-security.sh
set -u
K=$(cd "$(dirname "$0")/.." && pwd); FAIL=0
ok() { printf '  ✔ %s\n' "$1"; }
bad() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL+1)); }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT; cd "$W" || exit 1

echo "init: values written into release.conf and install.sh"
for v in "x'\$(touch $W/PWN)'" 'a`touch '"$W"'/PWN`' "a;touch $W/PWN" "a
b"; do
  d=$(mktemp -d "$W/p.XXXX"); sh "$K/bin/shipcrate" init "$d" --yes --type cli --lang rust --repo o/x --tap none --name "$v" >/dev/null 2>&1
  [ -f "$d/release.conf" ] && ( cd "$d" && . ./release.conf ) >/dev/null 2>&1
  [ ! -e "$W/PWN" ] && ok "hostile --name refused: $(printf '%s' "$v" | tr '\n' ' ' | cut -c1-14)…" || { bad "--name ran code: $v"; rm -f "$W/PWN"; }
done
d=$W/cargo; mkdir -p "$d"; printf '[package]\nname = "x'"'"'$(touch %s/PWN)'"'"'"\nversion = "1.0.0"\n' "$W" > "$d/Cargo.toml"
sh "$K/bin/shipcrate" init "$d" --yes --type cli --lang rust --repo o/x --tap none >/dev/null 2>&1; [ -f "$d/release.conf" ] && ( cd "$d" && . ./release.conf ) >/dev/null 2>&1
[ ! -e "$W/PWN" ] && ok "a hostile name in Cargo.toml doesn't reach release.conf" || bad "Cargo.toml name ran code"
d=$W/desc; mkdir -p "$d"; sh "$K/bin/shipcrate" init "$d" --yes --type cli --lang rust --repo o/x --tap none --name ok --desc "It's \"fast\"; \$(touch $W/PWN)" >/dev/null 2>&1 \
  && ( cd "$d" && . ./release.conf && sh -n install.sh ) >/dev/null 2>&1 && [ ! -e "$W/PWN" ] && ok "a description with quotes is written safely" || bad "description with quotes broke or ran"
for a in "--repo" "--bundle-id" "--tap"; do d=$(mktemp -d "$W/r.XXXX")
  sh "$K/bin/shipcrate" init "$d" --yes --type app --lang swift --name A --repo o/a --bundle-id com.a.b --tap none "$a" "x';touch $W/PWN;'" >/dev/null 2>&1
  [ -f "$d/release.conf" ] && ( cd "$d" && . ./release.conf ) >/dev/null 2>&1; [ ! -e "$W/PWN" ] && ok "hostile $a refused" || { bad "$a ran code"; rm -f "$W/PWN"; }
done

echo "install.sh: hostile manifests and archives"
I=$K/examples/rust-cli/install.sh; B=$(sed -n "s/^.*BINARY='\([^']*\)'.*/\1/p" "$I" | head -1)
OSA=$( [ "$(uname -s)" = Darwin ] && echo macos || echo linux)-$(uname -m | sed 's/x86_64/x64/;s/aarch64/arm64/')
sha() { if command -v shasum >/dev/null; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -d' ' -f1; }
mk() { printf '{"tag":"v9.9.9",\n "assets":{\n  "%s": {"name":"%s","url":"file://%s/%s","sha256":"%s"}\n }}\n' "$OSA" "${3:-$(basename "$1")}" "$W" "$(basename "$1")" "${2:-$(sha "$1")}" > m.json; }
# want: installed | refused | safe (either, as long as nothing lands outside)
try() { want=$1; shift; rm -rf dest; mkdir -p dest outside
  MANIFEST_URL="file://$W/m.json" INSTALL_DIR="$W/dest" NO_OPEN=1 sh "$I" >out.txt 2>&1
  got=$([ -f "dest/$B" ] && [ ! -L "dest/$B" ] && echo installed || echo refused)
  esc=$(ls -A outside; [ -e evil ] && echo evil; [ -e /tmp/shipcrate-sec-evil ] && echo /tmp)
  if [ -z "$esc" ] && { [ "$want" = safe ] || [ "$got" = "$want" ]; }; then ok "$* → $got"; else bad "$* → $got ${esc:+(wrote outside: $esc)}"; fi
  rm -rf outside evil /tmp/shipcrate-sec-evil; }
mkdir g; printf '#!/bin/sh\necho hi\n' > "g/$B"; chmod +x "g/$B"; tar -czf g.tar.gz -C g "$B"
mk g.tar.gz; try installed "a good archive installs (control)"
mk g.tar.gz 0000000000000000000000000000000000000000000000000000000000000000; try refused "wrong checksum"
mk g.tar.gz 'zz;touch evil'; try refused "checksum that isn't hex"
mk g.tar.gz "" "../../evil.tar.gz"; try refused "../ in the file name"
mk g.tar.gz "" "a/b.tar.gz"; try refused "/ in the file name"
mkdir -p t1/a; printf x > t1/evil; cp "g/$B" t1/a/; ( cd t1/a && tar -czf "$W/t1.tar.gz" "$B" ../evil 2>/dev/null ); mk t1.tar.gz; try safe "archive member ../evil"
printf x > /tmp/shipcrate-sec-evil; ( cd / && tar -czPf "$W/t2.tar.gz" /tmp/shipcrate-sec-evil 2>/dev/null ); rm -f /tmp/shipcrate-sec-evil; mk t2.tar.gz; try safe "absolute-path member"
mkdir t3; ln -s /etc/hosts "t3/$B"; tar -czf t3.tar.gz -C t3 "$B"; mk t3.tar.gz; try refused "program is a symlink to /etc/hosts"
mkdir -p t4/d; ln -s /etc/hosts "t4/d/$B"; tar -czf t4.tar.gz -C t4 d; mk t4.tar.gz; try refused "folder/program is a symlink"
mkdir -p t5/x t5b/x/d; ln -s "$W/outside" t5/x/d; tar -cf t5.tar -C t5/x d; printf x > t5b/x/d/pwn; tar -rf t5.tar -C t5b/x d/pwn; tar -rf t5.tar -C g "$B"; gzip -f t5.tar; mk t5.tar.gz; try safe "symlinked folder, then a file written through it"
mkdir -p t8/a t8/b; cp "g/$B" t8/a/; cp "g/$B" t8/b/; tar -czf t8.tar.gz -C t8 a b; mk t8.tar.gz; try refused "two programs in different folders"
grep -q 'case "\$URL" in "https://github.com/\$REPO/releases/download/"\*' "$K/templates/common/install.sh" && ok "default manifest: downloads only from this repo's GitHub releases" || bad "install.sh no longer pins the download location"

echo "release.sh and the MCP server: arguments"
( cd "$K/examples/rust-cli" && sh scripts/release.sh "1.0.0;touch $W/PWN" --plan ) >/dev/null 2>&1; [ ! -e "$W/PWN" ] && ok "a version with ; is refused" || bad "release.sh ran code from the version"
grep -q 'execFile(' "$K/mcp/server.js" && ! grep -qE '\bexec\(|shell: *true' "$K/mcp/server.js" && ok "MCP server never runs commands through a shell" || bad "MCP server uses a shell"
grep -rhE '^\s+run:.*\$\{\{ *(github\.event|inputs)\.' "$K/templates" >/dev/null && bad "a workflow puts event data straight into a run: line" || ok "workflows pass event data through env, not into run: lines"
find "$K/templates" -name "*.yml" -exec grep -hoE 'uses: [^ ]+' {} + | grep -vE 'uses: (actions|github)/|@[0-9a-f]{40}|owner/action' >/dev/null && bad "a third-party action isn't pinned to a commit" || ok "third-party actions are pinned to a commit"

[ "$FAIL" = 0 ] && echo "All security checks passed." || { echo "$FAIL security check(s) failed."; exit 1; }
