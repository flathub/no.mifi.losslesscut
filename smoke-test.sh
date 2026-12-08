#!/usr/bin/env bash
# Headless smoke test for the installed LosslessCut Flatpak: generates a short
# clip with the bundled ffmpeg, starts the app under Xvfb with its HTTP API,
# opens the clip, exports it (a lossless cut through the bundled ffmpeg),
# checks the result with the bundled ffprobe, takes a screenshot and fails on
# crashes or logged errors.
# Usage: ./smoke-test.sh [output-dir]   (default: smoke-out)
# Needs: the app installed (flatpak-builder --user --install ...), xvfb-run,
# imagemagick (import), curl, jq. Env: APP_ID, PORT, FLATPAK (default: flatpak --user).
set -euo pipefail

OUT="$(realpath -m "${1:-smoke-out}")"
APP_ID="${APP_ID:-no.mifi.losslesscut}"
PORT="${PORT:-8089}"
FLATPAK="${FLATPAK:-flatpak --user}"
# Same path inside and outside the sandbox, so the paths the app reports are usable here
ARGS=(--filesystem="$OUT" --share=network)
rm -rf "$OUT"
mkdir -p "$OUT/config"

# 1. Test clip, made by the bundled ffmpeg (also exercises the lavfi input and the native encoders)
# shellcheck disable=SC2086
$FLATPAK run "${ARGS[@]}" --command=/app/lossless-cut/resources/ffmpeg "$APP_ID" \
  -hide_banner -loglevel error -f lavfi -i testsrc2=size=320x240:rate=25:duration=4 \
  -f lavfi -i sine=frequency=440:duration=4 -c:v mpeg4 -c:a aac -shortest "$OUT/test.mp4"
[[ -s "$OUT/test.mp4" ]]

# 2. Run the app headless; drive it through its HTTP API
export OUT APP_ID PORT FLATPAK
export ARGS_STR="${ARGS[*]}"
xvfb-run -a -s "-screen 0 1280x800x24" bash -c '
  # Unset WAYLAND_DISPLAY so that the app has to use the X11 fallback socket
  unset WAYLAND_DISPLAY
  # NOTE: no --http-api=PORT form: yargs only takes a number as a separate argument
  # shellcheck disable=SC2086
  $FLATPAK run $ARGS_STR "$APP_ID" --disable-gpu --disable-networking \
    --config-dir "$OUT/config" \
    --settings-json "{\"exportConfirmEnabled\": false, \"enableUpdateCheck\": false}" \
    --http-api "$PORT" > "$OUT/app.log" 2>&1 &
  echo $! > "$OUT/app.pid"
  for _ in $(seq 60); do curl -fsS "http://127.0.0.1:$PORT/" > "$OUT/root.txt" 2>/dev/null && break; sleep 2; done
  sleep 3
  api() { curl -sS -o /dev/null -w "%{http_code}\n" --max-time 60 -X POST -H "Content-Type: application/json" -d "$2" "http://127.0.0.1:$PORT/api/$1"; }
  api action/openFiles "[\"$OUT/test.mp4\"]" > "$OUT/open.status" || true
  sleep 3
  import -window root "$OUT/screenshot-opened.png" || true
  # Subscribe before triggering the export, the endpoint answers when it is done
  curl -sS --max-time 90 -X POST "http://127.0.0.1:$PORT/api/await-event/export-complete" > "$OUT/export-complete.json" 2>/dev/null &
  waiter=$!
  sleep 2
  api action/export "{}" > "$OUT/export.status" || true
  wait "$waiter" || true
  import -window root "$OUT/screenshot-exported.png" || true
  kill -0 "$(cat "$OUT/app.pid")" 2>/dev/null && echo alive > "$OUT/alive" || true
  # Ask the app to quit; kill what is left of the sandbox
  $FLATPAK kill "$APP_ID" 2>/dev/null || true
'

# 3. Verdicts
EXPORTED="$(jq -r '.paths[0] // empty' "$OUT/export-complete.json" 2>/dev/null || true)"
if [[ -n "$EXPORTED" && -f "$EXPORTED" ]]; then
  # shellcheck disable=SC2086
  $FLATPAK run "${ARGS[@]}" --command=/app/lossless-cut/resources/ffprobe "$APP_ID" \
    -v error -show_entries stream=codec_type,codec_name -of json "$EXPORTED" > "$OUT/exported-probe.json" || true
fi

fail=0
check() { if eval "$2"; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
check "HTTP API came up" '[[ -s "$OUT/root.txt" ]]'
check "process alive after the run" '[[ -f "$OUT/alive" ]]'
check "openFiles accepted (HTTP 200)" '[[ "$(cat "$OUT/open.status")" == 200 ]]'
check "export accepted (HTTP 200)" '[[ "$(cat "$OUT/export.status")" == 200 ]]'
check "export-complete event reported a file" '[[ -n "$EXPORTED" && -f "$EXPORTED" ]]'
check "exported file has a video and an audio stream" \
  'jq -e "[.streams[].codec_type] | (index(\"video\") != null and index(\"audio\") != null)" "$OUT/exported-probe.json" >/dev/null 2>&1'
# winston prints "<timestamp> error: ..."; Chromium noise (dbus, GPU, Vulkan) in a headless box is not ours
check "no errors in the app log" '! grep -E "^[0-9T:.Z -]+ error:|Failed to initialize|Uncaught|Unhandled" "$OUT/app.log"'
check "screenshot taken" '[[ -s "$OUT/screenshot-exported.png" ]]'
echo "artifacts in $OUT"
exit "$fail"
