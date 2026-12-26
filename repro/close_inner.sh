#!/bin/bash
# Runs inside ros:lyrical-ros-base (close_world.sh). No set -u: the distro's
# setup script reads unset variables.
set -o pipefail
. /repro/install.sh || exit 1
source "/opt/ros/$DISTRO/setup.bash"
export RMW_IMPLEMENTATION=rmw_fastrtps_cpp ROS_DOMAIN_ID=9
end=$(($(date +%s) + SECS)); runs=0; rounds=0; crashes=0; hangs=0
for _ in 1 2 3 4 5; do
  ( while [ "$(date +%s)" -lt $end ]; do
      timeout -k 5 -s INT $((1 + RANDOM % 4)) python3 -c 'import rclpy; rclpy.init(); rclpy.spin(rclpy.create_node("peer"))' >/dev/null 2>&1
    done ) &
done
while left=$((end - $(date +%s))); [ $left -gt 5 ]; do
  runs=$((runs + 1)); echo 0 > /tmp/n
  timeout -k 5 $((left + 60)) python3 /repro/close_world.py $left /tmp/n >/tmp/out 2>&1; rc=$?
  n=$(cat /tmp/n); rounds=$((rounds + ${n:-0}))
  case $rc in 0) ;; 124|137) hangs=$((hangs + 1));; *) crashes=$((crashes + 1)); echo "run $runs ended with $rc after ${n:-0} rounds"; tail -3 /tmp/out;; esac
done
wait
echo "$rounds participants opened and closed: $crashes crashes, $hangs hangs"
if [ $rounds -lt $((SECS / 10)) ]; then echo "VERDICT: SETUP (too few rounds)"; exit 1
elif [ $((crashes + hangs)) = 0 ]; then echo "VERDICT: CLOSED ($rounds rounds)"
else echo "VERDICT: CRASHED ($crashes crashes and $hangs hangs in $rounds rounds)"; fi
