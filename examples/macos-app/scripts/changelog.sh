#!/bin/sh
# Suggest the next version and write the CHANGELOG section from your commit messages (Conventional Commits).
#   sh scripts/changelog.sh              show the suggested version and the section (changes nothing)
#   sh scripts/changelog.sh --write      add the section to CHANGELOG.md (then edit it as you like)
#   sh scripts/changelog.sh --version    print only the suggested version
# Commit prefixes:  feat: → Added (minor)   fix: → Fixed (patch)   perf:/refactor: → Changed (patch)
#   fix(security): or security: → Security (patch)   feat!: / "BREAKING CHANGE:" → major (minor before 1.0)
#   docs: chore: ci: test: style: build: → left out.  Anything else → Changed.
set -eu
cd "$(dirname "$0")/.."
. scripts/lib.sh
MODE="${1:-show}"
TAG_PREFIX=$(grep -q "^TAG_PREFIX=" release.conf 2>/dev/null && sed -n "s/^TAG_PREFIX='\([^']*\)'.*/\1/p" release.conf || echo v)   # older release.conf: "v"
LAST=$(release_tags stable | head -1)   # skips v1, channel, betas
BASE=$(tag_version "$LAST"); [ -n "$BASE" ] || BASE=0.0.0
RANGE="${LAST:+$LAST..}HEAD"
# (commits that only add or update shipcrate itself aren't news for your users)
LOG=$(git log "$RANGE" --no-merges --format='%s%x1f%b%x1e' 2>/dev/null | awk -v RS='\036' -v ORS='\036' 'tolower($0) !~ /^[^\037]*(set ?up|setting up|add|adopt|sync|update)[^\037]*shipcrate/' || true)
[ -n "$LOG" ] || { echo "No commits since ${LAST:-the start}." >&2; exit 1; }

OUT=$(printf '%s' "$LOG" | awk -v RS='\036' -v FS='\037' '
  function add(sec, text) { items[sec] = items[sec] "- " text "\n" }
  {
    subj = $1; body = $2; gsub(/^[ \n]+|[ \n]+$/, "", subj); if (subj == "") next
    brk = (body ~ /BREAKING[ -]CHANGE:/)
    if (match(subj, /^[a-zA-Z]+(\([^)]*\))?!?: */)) {
      head = substr(subj, 1, RLENGTH); text = substr(subj, RLENGTH + 1)
      type = head; sub(/[(!:].*/, "", type); type = tolower(type)
      scope = ""; if (match(head, /\([^)]*\)/)) scope = tolower(substr(head, RSTART + 1, RLENGTH - 2))
      if (head ~ /!:/) brk = 1
    } else { type = "other"; text = subj; scope = "" }
    text = toupper(substr(text, 1, 1)) substr(text, 2)
    if (brk) { level = 3; add("Changed", "**Breaking:** " text); next }
    if (type == "security" || scope == "security") { add("Security", text); if (level < 1) level = 1 }
    else if (type == "feat") { add("Added", text); if (level < 2) level = 2 }
    else if (type == "fix") { add("Fixed", text); if (level < 1) level = 1 }
    else if (type == "perf" || type == "refactor") { add("Changed", text); if (level < 1) level = 1 }
    else if (type ~ /^(docs|chore|ci|test|tests|style|build)$/) next
    else { add("Changed", text); if (level < 1) level = 1 }
  }
  END {
    printf "%d\n", level + 0
    n = split("Security Added Changed Fixed", order, " ")
    for (i = 1; i <= n; i++) if (items[order[i]] != "") printf "### %s\n%s\n", order[i], items[order[i]]
  }')
LEVEL=$(printf '%s\n' "$OUT" | head -1)
SECTION=$(printf '%s\n' "$OUT" | tail -n +2)
[ "$LEVEL" -gt 0 ] || { echo "Only docs/chore/ci/test changes since ${LAST:-the start}: nothing to release." >&2; exit 1; }
MAJ=${BASE%%.*}; REST=${BASE#*.}; MIN=${REST%%.*}; PAT=${REST#*.}; PAT=${PAT%%[-+]*}
case "$BASE" in *.*.*) ;; *) PAT=0 ;; esac   # 25.07: two parts, no patch yet
if [ "$LEVEL" = 3 ] && [ "$MAJ" = 0 ]; then LEVEL=2; fi        # before 1.0, breaking changes bump the minor
case "$LEVEL" in 3) NEXT="$((MAJ+1)).0.0" ;; 2) NEXT="$MAJ.$((MIN+1)).0" ;; *) NEXT="$MAJ.$MIN.$((PAT+1))" ;; esac
# Calendar versions: next in this month, or this month's first. mise: 2026.11.14 → 2026.11.15 / 2026.12.0.
# helix: two-digit years and a bare first release (25.07, 25.07.1) → 26.11, then 26.11.1.
YY=$(date -u +%y); YYYY=$(date -u +%Y); M=$(date -u +%m)
case "$MAJ.$MIN" in
  20[0-9][0-9].[1-9]|20[0-9][0-9].0[1-9]|20[0-9][0-9].1[0-2]) Y=$YYYY ;;
  [2-9][0-9].0[1-9]|[2-9][0-9].1[0-2]) [ "$MAJ" -le "$YY" ] && [ "$MAJ" -ge $((YY - 3)) ] && Y=$YY ;;   # 25.07 (zero-padded month)
esac
# yazi: two-digit year, month and day with no zeros (26.9.1, 26.8.15) → today's date, 26.11.27
case "$MAJ.$MIN.$PAT" in
  [2-9][0-9].[1-9].[1-9]|[2-9][0-9].[1-9].[12][0-9]|[2-9][0-9].[1-9].3[01]|[2-9][0-9].1[0-2].[1-9]|[2-9][0-9].1[0-2].[12][0-9]|[2-9][0-9].1[0-2].3[01])
    case "$BASE" in *.*.*.*) ;; *.*.*)
      if [ -z "${Y:-}" ] && [ "$MAJ" -le "$YY" ] && [ "$MAJ" -ge $((YY - 3)) ]; then
        D=$(date -u +%d); NEXT="$YY.${M#0}.${D#0}"; CALVER=1; DAYVER=1
      fi ;; esac ;;
esac
# bat-extras: four-digit year with a zero-padded month and day (2024.08.24, 2024.06.01) → today's date, 2026.11.27.
# mise never pads (2026.11.14 counts releases), so a padded month or day in a recent tag is what marks a date.
if [ "${Y:-}" = "$YYYY" ] && [ -z "${DAYVER:-}" ] && printf '%s' "$BASE" | grep -qE '^20[0-9]{2}\.[01][0-9]\.[0-3][0-9]$' &&
   release_tags | head -10 | while read -r t; do tag_version "$t"; echo; done | grep -qE '^20[0-9]{2}\.(0[1-9]\.[0-3][0-9]|1[0-2]\.0[1-9])$'; then
  NEXT="$YYYY.$M.$(date -u +%d)"; DAYVER=1
fi
if [ -n "${Y:-}" ] && [ -z "${DAYVER:-}" ]; then
  case "$MIN" in 0*) ;; *) M=${M#0} ;; esac
  BARE=""; case "$BASE" in *.*.*) ;; *) BARE=1 ;; esac   # 25.07: this project's first release of a month has no .0
  [ "$Y" = "$YY" ] && BARE=1
  if [ "$MAJ" = "$Y" ] && [ "${MIN#0}" = "${M#0}" ]; then NEXT="$MAJ.$MIN.$((${PAT:-0}+1))"
  elif [ -n "$BARE" ]; then NEXT="$Y.$M"; else NEXT="$Y.$M.0"; fi
  CALVER=1
fi
# Single-number releases (lf: r42 → r43): the next number, whatever the change
case "$BASE" in *.*) ;; *[!0-9]*) ;; *) NEXT=$((BASE + 1)); CALVER=1 ;; esac
# Betas already name the next version (1.10.0-beta.2 after 1.9.0): the stable release is that version, not 1.9.1.
PRE=$(release_tags | while read -r t; do tag_version "$t"; echo; done | grep -E '^[0-9]+\.[0-9]+\.[0-9]+-' | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+)-.*/\1/' | sort -u -t. -k1,1n -k2,2n -k3,3n | tail -1 || true)
if [ -z "${CALVER:-}" ] && [ -n "$PRE" ] && ver_gt "$PRE" "$BASE" && ver_gt "$PRE" "$NEXT"; then NEXT="$PRE"; fi
# No release yet: start from the version the project already declares (first release of makereel 0.7.0 is 0.7.0).
if [ -z "$LAST" ] && DECL=$(declared_version) && ver_gt "$DECL" "$NEXT"; then NEXT="${DECL%%-*}"; fi
DATE=$(date -u +%Y-%m-%d)

case "$MODE" in
  --version) echo "$NEXT" ;;
  --write)
    grep -Eq "^## \[?v?$NEXT\]?([ ]|$)" CHANGELOG.md 2>/dev/null && { echo "CHANGELOG.md already has $NEXT"; exit 0; }
    [ -f CHANGELOG.md ] || printf '# Changelog\n\n' > CHANGELOG.md
    printf '## [%s] - %s\n\n%s\n' "$NEXT" "$DATE" "$SECTION" > .changelog.new
    awk 'FNR==NR { new = new $0 "\n"; next }
         !done && /^## \[/ && $0 !~ /Unreleased/ { printf "%s\n", new; done = 1 } { print }
         END { if (!done) printf "\n%s", new }' .changelog.new CHANGELOG.md > .changelog.out && mv .changelog.out CHANGELOG.md
    rm -f .changelog.new
    echo "✓ CHANGELOG.md: added $NEXT (edit it, commit, then: sh scripts/release.sh $NEXT --dry-run)" ;;
  *) printf 'Last release: %s\nSuggested:    %s\n\n## [%s] - %s\n\n%s\n' "${LAST:-none}" "$NEXT" "$NEXT" "$DATE" "$SECTION" ;;
esac
