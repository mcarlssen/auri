#!/bin/bash
# Where does Auri's CPU time go in normal use? CI only, like soak.sh.
# usage: profile.sh <Auri.app> <fixture-dir>
set -euo pipefail
[ -n "${GITHUB_ACTIONS:-}" ] || { echo "CI only"; exit 1; }
APP=$1 DIR=$2
sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "INSERT OR REPLACE INTO access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier,flags) VALUES ('kTCCServiceMicrophone','com.x38.auri',0,2,4,1,'UNUSED',0);"
SwitchAudioSource -t output -s "BlackHole 2ch"; SwitchAudioSource -t input -s "BlackHole 2ch"
(while true; do afplay "$DIR/birds.wav"; done) & PLAYER=$!
trap 'kill $PLAYER 2>/dev/null || true; pkill afplay || true; pkill -x Auri || true' EXIT
mkdir -p "$HOME/Library/Application Support/Auri"
cp "$DIR/recognition-history.json" "$HOME/Library/Application Support/Auri/"
defaults write com.x38.auri startListeningAtLogin -bool true
defaults write com.x38.auri audioInputSource -string blackhole
defaults write com.x38.auri notificationsEnabled -bool false
rm -f /tmp/soak-*
open --stdout "$DIR/app.log" --stderr "$DIR/app.log" "$APP"
sleep 25; PID=$(pgrep -x Auri)
cpu_seconds() { ps -o cputime= -p "$PID" | awk -F: '{print $(NF-1)*60+$NF + (NF>2?$1*3600:0)}'; }
measure() { # <label>
  local a b; a=$(cpu_seconds); sleep 40; b=$(cpu_seconds)
  echo "CPU $1: $(echo "($b - $a) * 100 / 40" | bc -l | cut -c1-5)% of one core"
  sample "$PID" 15 1 -mayDie -file "$DIR/sample-$1.txt" >/dev/null 2>&1
}
measure listen-tab
touch /tmp/soak-heard; sleep 5; measure heard-tab
touch /tmp/soak-minimized; sleep 5; measure minimized

# File analysis: a 30-minute 44.1 kHz stereo recording.
afconvert -f WAVE -d LEI16@44100 -c 2 "$DIR/birds.wav" /tmp/soak-short.wav
python3 - <<'PY'
import wave
with wave.open("/tmp/soak-short.wav") as short, wave.open("/tmp/soak-long.wav", "wb") as long:
    long.setparams(short.getparams())
    frames = short.readframes(short.getnframes())
    for _ in range(15): long.writeframesraw(frames)
PY
echo "Before file analysis: $(footprint "$PID" | grep -o 'phys_footprint:.*')"
touch /tmp/soak-analyze
sleep 35
echo "After 30 s of analysis: $(footprint "$PID" | grep -o 'phys_footprint.*' | tr '\n' ' ')"
grep 'Soak\] file' "$DIR/app.log" | tail -1
echo "Longest main-thread stall during analysis: $(tail -40 "$DIR/app.log" | grep -o 'mainLagMs=.*' | cut -d= -f2 | sort -n | tail -1) ms"
