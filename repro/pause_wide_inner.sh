#!/bin/bash
# Runs inside ros:<distro>-ros-base (pause_wide.sh). No set -u: the distro's
# setup script reads unset variables.
set -o pipefail
export DEBIAN_FRONTEND=noninteractive
. /repro/install.sh || exit 1
source "/opt/ros/$DISTRO/setup.bash"
export RMW_IMPLEMENTATION=rmw_fastrtps_cpp FASTDDS_HOST_ID=0x5a5a ROS_DOMAIN_ID=61
export FASTRTPS_DEFAULT_PROFILES_FILE=/repro/robot_shm_only.xml FASTDDS_DEFAULT_PROFILES_FILE=/repro/robot_shm_only.xml
DRIVERS=${DRIVERS:-12} STOP_S=${STOP_S:-25} CYCLES=${CYCLES:-3} SETTLE_S=${SETTLE_S:-30} HOLD_S=${HOLD_S:-60}
now() { cut -d. -f1 /proc/uptime; }
# names <file>: the comma separated node names when the file was written in the last 3 s, else "stale"
names() {
  local t n
  { read -r t n < "$1"; } 2>/dev/null || { echo stale; return; }
  [ $(( $(now) - t )) -le 3 ] && echo "$n" || echo stale
}
# count: sets b (drivers the bridge lists), d (drivers that list the bridge) and
# x (drivers that list every other driver)
count() {
  local i j v all
  b=0; d=0; x=0
  v=",$(names /tmp/bridge.view),"
  for i in $(seq "$DRIVERS"); do [[ $v == *",d$i,"* ]] && b=$((b + 1)); done
  for i in $(seq "$DRIVERS"); do
    v=",$(names "/tmp/d$i.view"),"; all=1
    [[ $v == *",bridge,"* ]] && d=$((d + 1))
    for j in $(seq "$DRIVERS"); do [ "$j" = "$i" ] || [[ $v == *",d$j,"* ]] || all=0; done
    x=$((x + all))
  done
}
whole() { count; [ "$b" = "$DRIVERS" ] && [ "$d" = "$DRIVERS" ] && [ "$x" = "$DRIVERS" ]; }
declare -a D
for i in $(seq "$DRIVERS"); do python3 /repro/pause_wide.py "d$i" "/tmp/d$i.view" & D[i]=$!; done
python3 /repro/pause_wide.py bridge /tmp/bridge.view & B=$!
ok=0
for _ in $(seq 120); do sleep 1; whole && { ok=1; break; }; done
[ "$ok" = 1 ] || { echo "VERDICT: SETUP (the world is not whole before the stop: bridge lists $b, $d list the bridge, $x list every driver)"; kill "${D[@]}" "$B"; exit 1; }
for _ in $(seq "$CYCLES"); do kill -STOP "$B"; sleep "$STOP_S"; kill -CONT "$B"; sleep 1; done
echo "one world of $DRIVERS driver processes and a bridge process; the bridge stopped (SIGSTOP) for $STOP_S s, $CYCLES time(s), 1 s apart; the participant lease is 20 s"
first=-; bad=0; worst=""
for s in $(seq $((SETTLE_S + HOLD_S))); do
  sleep 1
  if whole; then [ "$first" = - ] && first=$s
  elif [ "$s" -ge "$SETTLE_S" ]; then bad=$((bad + 1)); worst="at $s s the bridge lists $b of $DRIVERS drivers, $d drivers list the bridge, $x list every other driver"; fi
  [ "$s" = "$SETTLE_S" ] && echo "$s s after the last stop: the bridge lists $b of $DRIVERS drivers, $d drivers list the bridge, $x drivers list every other driver"
done
kill "${D[@]}" "$B"; wait 2>/dev/null
echo "first whole $first s after the last stop; $bad of the $((HOLD_S + 1)) one-second samples from $SETTLE_S s to $((SETTLE_S + HOLD_S)) s were not whole${worst:+ (the last: $worst)}"
if [ "$bad" = 0 ]; then
  echo "VERDICT: WHOLE (every node list holds every other node from $SETTLE_S s to $((SETTLE_S + HOLD_S)) s after the last stop)"
else
  echo "VERDICT: BLIND ($bad samples not whole)"
fi
