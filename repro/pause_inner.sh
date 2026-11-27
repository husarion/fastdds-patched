#!/bin/bash
# Runs inside ros:<distro>-ros-base (pause_world.sh). No set -u: the distro's
# setup script reads unset variables.
set -o pipefail
export DEBIAN_FRONTEND=noninteractive
. /repro/install.sh || exit 1
source "/opt/ros/$DISTRO/setup.bash"
export RMW_IMPLEMENTATION=rmw_fastrtps_cpp FASTDDS_HOST_ID=0x5a5a
export FASTRTPS_DEFAULT_PROFILES_FILE=/repro/robot_shm_only.xml FASTDDS_DEFAULT_PROFILES_FILE=/repro/robot_shm_only.xml
PAIRS=${PAIRS:-8} STOP_S=${STOP_S:-25} CYCLES=${CYCLES:-3} SETTLE_S=${SETTLE_S:-20}
now() { cut -d. -f1 /proc/uptime; }
# view <file>: "<names> <publishers>" when the file was written in the last 3 s, else "stale 0"
view() {
  local t names n
  read -r t names n < "$1" 2>/dev/null || { echo "stale 0"; return; }
  [ $(( $(now) - t )) -le 3 ] && echo "$names $n" || echo "stale 0"
}
# One world per pair: its own domain, so its own shared-memory ports.
declare -a D B
for i in $(seq "$PAIRS"); do
  ROS_DOMAIN_ID=$((60 + i)) python3 /repro/pause.py driver bridge "/tmp/driver$i.view" & D[i]=$!
  ROS_DOMAIN_ID=$((60 + i)) python3 /repro/pause.py bridge driver "/tmp/bridge$i.view" & B[i]=$!
done
ok=0
for _ in $(seq 60); do
  sleep 1; ok=1
  for i in $(seq "$PAIRS"); do
    [ "$(view "/tmp/driver$i.view")" = "bridge 1" ] && [ "$(view "/tmp/bridge$i.view")" = "driver 1" ] || ok=0
  done
  [ "$ok" = 1 ] && break
done
[ "$ok" = 1 ] || { echo "VERDICT: SETUP (the pairs do not see each other before the stop)"; kill "${D[@]}" "${B[@]}"; exit 1; }
for _ in $(seq "$CYCLES"); do
  kill -STOP "${B[@]}"; sleep "$STOP_S"; kill -CONT "${B[@]}"; sleep 1
done
echo "$PAIRS pairs; each bridge process stopped (SIGSTOP) for $STOP_S s, $CYCLES time(s), 1 s apart; the participant lease is 20 s"
sleep "$SETTLE_S"
whole=0; blind=0; split=0
for i in $(seq "$PAIRS"); do
  d=$(view "/tmp/driver$i.view"); b=$(view "/tmp/bridge$i.view")
  if [ "$d" = "bridge 1" ] && [ "$b" = "driver 1" ]; then r=whole; whole=$((whole + 1))
  elif [ "${d##* }" = 1 ] && [ "${b##* }" = 1 ]; then r=blind; blind=$((blind + 1))
  else r=split; split=$((split + 1)); fi
  echo "pair $i: the driver sees nodes [${d% *}] and ${d##* } publisher(s), the bridge sees nodes [${b% *}] and ${b##* } publisher(s): $r"
done
kill "${D[@]}" "${B[@]}"; wait 2>/dev/null
echo "$whole whole, $blind blind (endpoints matched, the other's node missing from the node list), $split split (no endpoints) $SETTLE_S s after the last stop"
if [ "$whole" = "$PAIRS" ]; then
  echo "VERDICT: WHOLE (every pair has both node lists and both endpoints back)"
else
  echo "VERDICT: BLIND ($blind blind and $split split of $PAIRS pairs)"
fi
