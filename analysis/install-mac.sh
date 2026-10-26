#!/usr/bin/env bash
# Install (or update) the Mac's daily NightOwl run (launchd/com.nightowl.morning.plist):
# analysis/morning.sh at 13:00, or as soon as the Mac wakes if it was asleep.
# Safe to run again. Kept in the repo because the hand-made copy vanished once
# (2026-10-14) and nothing noticed for twelve days.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"
LABEL=com.nightowl.morning
DEST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/NightOwl"
sed -e "s|REPO|$REPO|g" -e "s|HOME|$HOME|g" "$HERE/launchd/$LABEL.plist" > "$DEST"
plutil -lint -s "$DEST"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$DEST"
echo "Installed $DEST: runs analysis/morning.sh daily at 13:00 (log: ~/NightOwl/morning.log)"
