#!/usr/bin/env bash
# Headless smoke test for the built JOSM jar: starts it under Xvfb with an .osm
# file, enables remote control, adds an imagery layer, loads a plugin, takes a
# screenshot and fails on crashes or logged exceptions.
# It runs the real launcher script, next to which josm.jar and xgetres must be.
# Usage: ./smoke-test.sh [bin-dir] [output-dir]   (default bin-dir: build-dir/files/bin)
# Needs: xvfb-run, imagemagick (import), curl, java.
set -euo pipefail

BIN="$(realpath "${1:-build-dir/files/bin}")"
OUT="$(realpath -m "${2:-smoke-out}")"
PLUGIN="${PLUGIN:-utilsplugin2}"
# Expected JOSM revision: from REVISION.XML next to this script, overridable
REV="${REV:-$(sed -nE 's#.*<commit revision="([0-9]+)".*#\1#p' "$(dirname "$(realpath "$0")")/REVISION.XML")}"
[[ "$REV" =~ ^[0-9]+$ ]] || { echo "Cannot determine expected revision" >&2; exit 1; }
PLUGIN_URL="https://josm.openstreetmap.de/osmsvn/applications/editors/josm/dist/${PLUGIN}.jar"
rm -rf "$OUT"
mkdir -p "$OUT/home/plugins"

curl -fsS -o "$OUT/home/plugins/${PLUGIN}.jar" "$PLUGIN_URL"

cat > "$OUT/test.osm" <<'OSM'
<?xml version='1.0' encoding='UTF-8'?>
<osm version='0.6' generator='smoke-test'>
  <node id='-1' lat='52.5' lon='13.4'><tag k='amenity' v='cafe'/></node>
  <node id='-2' lat='52.501' lon='13.401'/>
  <way id='-3'><nd ref='-1'/><nd ref='-2'/><tag k='highway' v='residential'/></way>
</osm>
OSM

cat > "$OUT/home/preferences.xml" <<PREFS
<?xml version="1.0" encoding="UTF-8" standalone="no"?>
<preferences xmlns="http://josm.openstreetmap.de/preferences-1.0" version="${REV}">
  <tag key="remotecontrol.enabled" value="true"/>
  <tag key="remotecontrol.permission.open-files" value="true"/>
  <tag key="pluginmanager.version-based-update.policy" value="never"/>
  <tag key="pluginmanager.time-based-update.policy" value="never"/>
  <tag key="osm-server.auth-method" value="basic"/>
  <list key="plugins"><entry value="${PLUGIN}"/></list>
</preferences>
PREFS

export OUT BIN PLUGIN REV
xvfb-run -a -s "-screen 0 1280x800x24" bash -c '
  # JAVA_TOOL_OPTIONS makes the JVM print a banner that breaks version parsing in the launcher
  env -u JAVA_TOOL_OPTIONS -u _JAVA_OPTIONS PATH="$BIN:$PATH" JOSM_PATH="$BIN/josm.jar" JAVA_OPTS="-Djosm.home=$OUT/home ${JAVA_TOOL_OPTIONS:-}" \
    "$BIN/josm" --language=en "$OUT/test.osm" > "$OUT/josm.log" 2>&1 &
  echo $! > "$OUT/josm.pid"
  for _ in $(seq 60); do curl -fsS http://127.0.0.1:8111/version > "$OUT/version.json" 2>/dev/null && break; sleep 2; done
  sleep 5
  curl -sS -o /dev/null -w "%{http_code}\n" "http://127.0.0.1:8111/open_file?filename=$OUT/test.osm" > "$OUT/open_file.status" || true
  sleep 3
  curl -sS -o /dev/null -w "%{http_code}\n" \
    "http://127.0.0.1:8111/imagery?title=smoke-osm&type=tms&url=https://tile.openstreetmap.org/%7Bzoom%7D/%7Bx%7D/%7By%7D.png" > "$OUT/imagery.status" || true
  sleep 10
  import -window root "$OUT/screenshot.png" || true
  kill -0 "$(cat "$OUT/josm.pid")" 2>/dev/null && echo alive > "$OUT/alive" || true
  kill "$(cat "$OUT/josm.pid")" 2>/dev/null || true
  pkill -f "$BIN/josm.jar" || true
'

fail=0
check() { if eval "$2"; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
check "process alive after the run" '[[ -f "$OUT/alive" ]]'
check "remote control reports version ${REV}" 'grep -q "${REV}" "$OUT/version.json"'
check "open_file request accepted (HTTP 200)" '[[ "$(cat "$OUT/open_file.status")" == 200 ]]'
check "imagery request accepted (HTTP 200)" '[[ "$(cat "$OUT/imagery.status")" == 200 ]]'
check "plugin ${PLUGIN} was loaded" 'grep -qi "${PLUGIN}" "$OUT/josm.log"'
# Network-only failures are ignored: sandboxes without general internet access cannot load tiles or reach the API
check "no exceptions or severe errors in the log" '! grep -E "SEVERE|Exception|Bug report|ERROR" "$OUT/josm.log" | grep -vE "UnknownHostException|ApiCapabilitiesTest"'
check "screenshot taken" '[[ -s "$OUT/screenshot.png" ]]'
echo "artifacts in $OUT"
exit "$fail"
