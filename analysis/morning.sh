#!/usr/bin/env bash
# The Mac's daily run (13:00, launchd/com.nightowl.morning.plist, or whenever the
# Mac next wakes): pull every night from the Pi, analyze each one that has no
# report yet, oldest first, then publish them all to iCloud for the app. Missed
# days catch up by themselves. With arguments, analyzes just that night.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

# The 13:00 run and the app's "I'm up" (wake.sh) can overlap: take turns.
if [ -z "${OWL_MORNING_LOCKED:-}" ]; then
  mkdir -p "${OWL_DATA:-$HOME/NightOwl}"
  OWL_MORNING_LOCKED=1 exec lockf -t 3600 "${OWL_DATA:-$HOME/NightOwl}/.morning.lock" "$0" "$@"
fi

if [ ! -x "$HERE/.venv/bin/python" ]; then
  echo "Setting up the analysis environment (one time)…"
  uv venv --python 3.11 "$HERE/.venv" -q
  uv pip install --python "$HERE/.venv/bin/python" -q -r "$HERE/requirements.txt"
fi

"$HERE/pull.sh"
DATA="${OWL_DATA:-$HOME/NightOwl}"
if [ $# -gt 0 ]; then
  "$HERE/.venv/bin/python" "$HERE/analyze.py" --no-open "$@"
else
  for dir in "$DATA"/nights/*/; do
    night="$(basename "$dir")"
    [ -f "$DATA/reports/$night/summary.json" ] && continue
    ls "$dir"*.wav >/dev/null 2>&1 || { echo "Skipping $night: no recordings"; continue; }
    # still being recorded (a file written in the last 15 min): leave it for the next run
    [ -n "$(find "$dir" -name '*.wav' -mmin -15 | head -1)" ] && { echo "Skipping $night: still recording"; continue; }
    "$HERE/.venv/bin/python" "$HERE/analyze.py" --no-open "$night" || echo "Analyzing $night failed; carrying on"
  done
fi
"$HERE/.venv/bin/python" "$HERE/dashboard.py"
"$HERE/.venv/bin/python" "$HERE/publish.py"
"$HERE/.venv/bin/python" "$HERE/notify.py"
# Last, and never fatal: shrink finished nights to FLAC (archive.sh).
"$HERE/archive.sh" || echo "archive failed; recordings left as they were"
