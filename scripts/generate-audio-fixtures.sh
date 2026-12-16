#!/bin/bash
# Generate local 16 kHz mono 16-bit PCM WAV fixtures on macOS using built-in `say` + `afconvert`.
# Never uses a live microphone and never downloads models.
#   scripts/generate-audio-fixtures.sh <output-dir>
set -euo pipefail

OUT="${1:?usage: scripts/generate-audio-fixtures.sh <output-dir>}"
mkdir -p "$OUT"

synth() {
  local name="$1" phrase="$2"
  local aiff="$OUT/$name.aiff"
  local wav="$OUT/$name.wav"
  /usr/bin/say -o "$aiff" "$phrase"
  /usr/bin/afconvert -f WAVE -d LEI16@16000 -c 1 "$aiff" "$wav"
  rm -f "$aiff"
  echo "wrote $wav"
}

synth "ptt-open-notes" "Open the Notes app"
synth "ptt-scroll-down" "Scroll down"
synth "bg-office-chatter" "Hey did you catch the game last night? Could you pass the coffee and confirm the meeting time?"
