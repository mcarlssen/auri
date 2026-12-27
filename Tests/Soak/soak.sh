#!/bin/bash
# Runs a built Auri.app against looping bird audio and records its memory.
# For disposable CI machines ONLY: it edits the TCC database and Auri's settings.
# usage: soak.sh <Auri.app> <fixture-dir> <minutes> <stall-seconds>
set -euo pipefail
[ -n "${GITHUB_ACTIONS:-}" ] || { echo "CI only: this overwrites Auri's data and mic permissions"; exit 1; }
APP=$1 DIR=$2 MINUTES=$3 STALL=$4

TCC="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
sqlite3 "$TCC" "INSERT OR REPLACE INTO access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier,flags) VALUES ('kTCCServiceMicrophone','com.x38.auri',0,2,4,1,'UNUSED',0);"

SwitchAudioSource -a
SwitchAudioSource -t output -s "BlackHole 2ch"
SwitchAudioSource -t input -s "BlackHole 2ch"
(while true; do afplay "$DIR/birds.wav"; done) &
PLAYER=$!
trap 'kill $PLAYER 2>/dev/null || true; pkill afplay || true; pkill -x Auri || true' EXIT

mkdir -p "$HOME/Library/Application Support/Auri"
cp "$DIR/recognition-history.json" "$HOME/Library/Application Support/Auri/"
for kv in "debugLogging -bool true" "startListeningAtLogin -bool true" "audioInputSource -string blackhole" \
          "confidenceThreshold -float 0.05" "notificationsEnabled -bool false" "listenStatsExpanded -bool true"; do
  # shellcheck disable=SC2086
  defaults write com.x38.auri $kv
done

LOG=$DIR/app.log
open --stdout "$LOG" --stderr "$LOG" --env SOAK_STALL_SECONDS="$STALL" "$APP"
sleep 10
PID=$(pgrep -x Auri)

echo "seconds,footprint_mb,cpu_pct,inferences,main_lag_ms" | tee "$DIR/memory.csv"
START=$SECONDS
while (( SECONDS - START < MINUTES * 60 )); do
  kill -0 "$PID" 2>/dev/null || { echo "Auri exited"; tail -50 "$LOG"; exit 1; }
  MB=$(footprint -f bytes "$PID" | sed -nE 's/.*Footprint: ([0-9]+) B.*/\1/p' | head -1 | awk '{printf "%.0f", $1/1048576}')
  echo "$((SECONDS - START)),$MB,$(ps -o %cpu= -p "$PID" | tr -d ' '),$(grep -c 'inference finished' "$LOG" || true),$(sed -n 's/.*mainLagMs=//p' "$LOG" | tail -1)" | tee -a "$DIR/memory.csv"
  sleep "${INTERVAL:-15}"
done

screencapture -x "$DIR/screen.png" || true
footprint "$PID" | head -40 | tee "$DIR/footprint.txt"
leaks "$PID" > "$DIR/leaks.txt" 2>&1 || true
grep -E "leaks for|nodes malloced" "$DIR/leaks.txt" || true
heap -s "$PID" 2>/dev/null | head -45 | tee "$DIR/heap.txt" || true
grep -c "makePCMBuffer failed\|Convert error" "$LOG" || true
(( $(grep -c 'inference finished' "$LOG") > MINUTES * 10 )) || { echo "::error::Auri was not analyzing audio"; tail -40 "$LOG"; exit 1; }
