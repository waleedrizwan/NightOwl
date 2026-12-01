#!/usr/bin/env bash
# Shrink nights that are finished with: turn each 10-minute WAV into FLAC
# (lossless, the exact same samples) and delete the WAV only after the FLAC has
# been decoded again and matched byte for byte against it.
#
#   archive.sh                  every night that has a report and is off the Pi
#   archive.sh --restore NIGHT  FLAC back to WAV, to re-run analyze.py on it
#
# Left alone: nights with no report yet, the two newest nights, and any night
# still on the Pi (pull.sh lists those in .on-pi): rsync would only download
# their WAVs again, and pull.sh could never verify them to free the Pi's card.
set -uo pipefail
DATA="${OWL_DATA:-$HOME/NightOwl}"
command -v ffmpeg >/dev/null || { echo "archive: ffmpeg not found (brew install ffmpeg); skipping"; exit 0; }

if [ "${1:-}" = "--restore" ]; then
  dir="$DATA/nights/${2:?usage: archive.sh --restore NIGHT}"
  for f in "$dir"/*.flac; do
    [ -e "$f" ] || { echo "archive: no FLAC files in $dir"; exit 1; }
    ffmpeg -nostdin -loglevel error -y -i "$f" -c:a pcm_s16le -bitexact "${f%.flac}.wav" && rm "$f" || exit 1
  done
  echo "Restored $2 to WAV"
  exit 0
fi

# The samples of a recorder WAV: everything after its 44-byte header. Taken from
# the file itself rather than a decoder, so a WAV cut short by a power loss
# (wrong sizes in its header) is still compared whole.
samples_md5() { tail -c +45 "$1" | md5 -q; }

newest="$(ls -1 "$DATA/nights" | tail -n 2)"
saved=0
for dir in "$DATA"/nights/*/; do
  night="$(basename "$dir")"
  [ -f "$DATA/reports/$night/summary.json" ] || continue
  grep -qx "$night" <<<"$newest" && continue
  [ -f "$DATA/.on-pi" ] && grep -qx "$night" "$DATA/.on-pi" && continue
  count=0
  for wav in "$dir"*.wav; do
    [ -e "$wav" ] || continue
    flac="${wav%.wav}.flac"
    if ffmpeg -nostdin -loglevel error -y -i "$wav" -c:a flac -compression_level 8 "$flac" &&
       [ "$(ffmpeg -nostdin -loglevel error -i "$flac" -f s16le - | md5 -q)" = "$(samples_md5 "$wav")" ]; then
      saved=$((saved + $(stat -f %z "$wav") - $(stat -f %z "$flac")))
      rm "$wav"
      count=$((count + 1))
    else
      rm -f "$flac"
      echo "archive: $(basename "$wav") did not survive the round trip; keeping the WAV"
    fi
  done
  [ "$count" -gt 0 ] && echo "Archived $night ($count files to FLAC)"
done
echo "archive: freed $((saved / 1048576)) MB"
