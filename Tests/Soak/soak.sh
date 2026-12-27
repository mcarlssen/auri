#!/bin/bash
# Runs a built Auri.app against looping bird audio and records its memory.
# For disposable CI machines ONLY: it edits the TCC database and Auri's settings.
# usage: soak.sh <Auri.app> <fixture-dir> <minutes>
set -euo pipefail
[ -n "${GITHUB_ACTIONS:-}" ] || { echo "CI only: this overwrites Auri's data and mic permissions"; exit 1; }
APP=$1 DIR=$2 MINUTES=$3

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
# Threshold 0 records the top 10 species of every window: months of detections in minutes.
for kv in "debugLogging -bool true" "startListeningAtLogin -bool true" "audioInputSource -string blackhole" \
          "confidenceThreshold -float 0" "detectionOverlap -string threeQuarters" "notificationsEnabled -bool false" "listenStatsExpanded -bool true"; do
  # shellcheck disable=SC2086
  defaults write com.x38.auri $kv
done

LOG=$DIR/app.log
open --stdout "$LOG" --stderr "$LOG" "$APP"
sleep 10
PID=$(pgrep -x Auri)

mb() { sudo footprint -f bytes "$1" 2>/dev/null | sed -nE 's/.*Footprint: ([0-9]+) B.*/\1/p' | head -1 | awk '{printf "%.0f", $1/1048576}'; }
system_mb() { vm_stat | awk '/page size of/{p=$8} /Anonymous|wired down|occupied by compressor/{gsub(/\./,"",$NF); n+=$NF} END{printf "%.0f", n*p/1048576}'; }
sample_for() { # <seconds> <label>
  local end=$((SECONDS + $1))
  while (( SECONDS < end )); do
    kill -0 "$PID" 2>/dev/null || { echo "::error::Auri exited"; tail -50 "$LOG"; exit 1; }
    echo "$2,$((SECONDS - START)),$(mb "$PID"),$(mb WindowServer),$(system_mb),$(ps -o %cpu= -p "$PID" | tr -d ' '),$(grep -c 'inference finished' "$LOG" || true),$(sed -n 's/.*mainLagMs=//p' "$LOG" | tail -1)" | tee -a "$DIR/memory.csv"
    sleep "$3"
  done
}

rm -f /tmp/soak-*
START=$SECONDS
echo "phase,seconds,footprint_mb,windowserver_mb,system_mb,cpu_pct,inferences,main_lag_ms" | tee "$DIR/memory.csv"
sample_for $((MINUTES * 60)) listen 20
screencapture -x "$DIR/screen.png" || true
footprint "$PID" | head -40 | tee "$DIR/footprint.txt"
leaks "$PID" > "$DIR/leaks.txt" 2>&1 || true
grep -E "leaks for|nodes malloced" "$DIR/leaks.txt" || true
heap -s "$PID" 2>/dev/null | head -45 | tee "$DIR/heap.txt" || true
grep -c "makePCMBuffer failed\|Convert error" "$LOG" || true
INFERENCES=$(grep -c 'inference finished' "$LOG")

touch /tmp/soak-stall
sample_for 65 frozen 5
sample_for 40 recovered 10
touch /tmp/soak-balloon
sleep 25
grep '\[Soak\] listening' "$LOG"
screencapture -x "$DIR/after-limit.png" || true
(( INFERENCES > MINUTES * 30 )) || { echo "::error::Auri was not analyzing audio"; tail -40 "$LOG"; exit 1; }
