#!/bin/sh
# shipcrate notify-test: see the update notice your users will see, on your own machine, before anything is released.
# Writes a pretend latest.json one version ahead into a temporary folder and runs your program against it. Nothing is
# released, GitHub isn't contacted (no download is counted), and your real update-check cache isn't touched.
#   shipcrate notify-test [--kind update|security|required|yanked|announce] [--version X.Y.Z] [-- COMMAND ARGS…]
# Without a command it runs the BINARY from release.conf if one is on your PATH, else prints the line to run yourself.
set -eu
die() { echo "shipcrate notify-test: $*" >&2; exit 1; }
[ -f release.conf ] || die "run it in a project set up with shipcrate (no release.conf here)"
. ./release.conf
[ -f scripts/lib.sh ] && . scripts/lib.sh
KIND=update; NEWV=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kind) KIND="${2:?--kind needs a value}"; shift 2 ;;
    --version) NEWV="${2:?--version needs a value}"; shift 2 ;;
    --) shift; break ;;
    -h|--help) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option $1 (put your command after --)" ;;
  esac
done
case "$KIND" in update|security|required|yanked|announce) ;; *) die "--kind is update, security, required, yanked or announce" ;; esac
CUR=$( (manifest_meta version) 2>/dev/null || true); CUR=${CUR#v}; [ -n "$CUR" ] || CUR=1.0.0
if [ -z "$NEWV" ]; then NEWV=$(printf '%s' "$CUR" | awk -F. '{printf "%d.%d.%d", $1, $2, $3 + 1}'); fi
ENVP=$(printf '%s' "$TOKEN" | tr 'a-z.-' 'A-Z__')
W=$(mktemp -d "${TMPDIR:-/tmp}/shipcrate-notify-test.XXXXXX")
SEC=false; EXTRA=""
case "$KIND" in
  security) SEC=true ;;
  required) EXTRA=",\"min_version\":\"$NEWV\"" ;;
  yanked)   EXTRA=",\"yanked\":[\"$CUR\"]" ;;
  announce) EXTRA=",\"announcement\":{\"id\":\"notify-test-$$\",\"level\":\"info\",\"message\":\"This is a test announcement from shipcrate notify-test.\",\"url\":\"\",\"below\":\"\"}" ;;
esac
cat > "$W/latest.json" <<EOF
{"schema":1,"name":"$TOKEN","version":"$NEWV","tag":"${TAG_PREFIX-v}$NEWV","published":"$(date -u +%Y-%m-%dT%H:%M:%SZ)",
 "security":$SEC,"rollout":100,"page":"https://github.com/$REPO/releases","notes":"Test notice from shipcrate notify-test: nothing was released.",
 "assets":{}$EXTRA}
EOF
echo "• pretend release: $CUR → $NEWV ($KIND)"
echo "  (nothing released; GitHub not contacted; your real update cache is untouched)"
# served from 127.0.0.1: every updater accepts a loopback manifest (the Mac app's refuses file://)
command -v python3 >/dev/null 2>&1 || die "needs python3 to serve the pretend manifest on 127.0.0.1"
PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$W" >/dev/null 2>&1 & SRV=$!
trap 'kill $SRV 2>/dev/null; rm -rf "${W:?}"' EXIT INT TERM
i=0; until python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$PORT/latest.json')" 2>/dev/null; do i=$((i+1)); [ $i -lt 50 ] || die "local server didn't start"; sleep 0.1; done
URL="http://127.0.0.1:$PORT/latest.json"
export "${ENVP}_UPDATE_MANIFEST=$URL" XDG_CACHE_HOME="$W/cache"
unset CI "${ENVP}_NO_UPDATE_CHECK" 2>/dev/null || true
if [ $# -eq 0 ] && [ -n "${BINARY:-}" ] && command -v "$BINARY" >/dev/null 2>&1; then set -- "$BINARY" --version; fi
if [ $# -eq 0 ]; then
  echo "• in another terminal, run your program (a build with shipcrate's update check):"
  echo "    ${ENVP}_UPDATE_MANIFEST=$URL XDG_CACHE_HOME=$W/cache ./path/to/${BINARY:-your-program} --version"
  echo "  Mac app: open --env ${ENVP}_UPDATE_MANIFEST=$URL path/to/App.app"
  echo "  Serving until you press Ctrl-C."
  wait $SRV; exit 0
fi
echo "• running: $*  (the notice prints on stderr after the command, only in a terminal)"
echo
"$@" || true
