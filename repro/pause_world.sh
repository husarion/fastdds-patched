#!/bin/bash
# pause_world.sh <distro> [deb]
# Stops one of two ROS 2 processes for longer than the participant lease and
# asks both what they see afterwards, in a container of the pinned base image,
# under the robot world's shared-memory-only profile (robot_shm_only.xml) with
# FASTDDS_HOST_ID set. This is what `podman pause` of one container of a robot
# does to it (the cgroup freezer; here SIGSTOP, the same for the process: every
# thread stops and the monotonic clock goes on).
#
# Eight pairs run side by side, each in its own domain: a "driver" node and a
# "bridge" node (pause.py), each publishing a topic the other subscribes to and
# writing its node list and the publishers it counts once a second. Every bridge
# process is stopped for 25 s and resumed, three times, 1 s apart (the 20 s
# lease runs out on both sides: the driver drops the silent bridge, and the
# resumed bridge fires its overdue lease timer for the driver). 20 s after the
# last resume a pair is
#   whole  both node lists hold the other node, both count its publisher
#   blind  the publishers are back, a node list lost the other node for good:
#          the reader of ros_discovery_info kept its record of the writer it
#          lost by lease and acknowledged the latched sample unseen (fix 6)
#   split  no publisher on either side: the resumed process rebuilt the
#          participant while its own removal of it was still running, and the
#          removal unmatched the new proxy's discovery endpoints (fix 7)
# Verdict WHOLE: all eight pairs whole. BLIND: any pair blind or split.
#
# Expected: BLIND without both fixes (every pair is blind or split on every
# run, the driver's drop of the bridge is not a race), WHOLE for a package that
# carries both (read from the package changelog).
#
# Exit 0 when the observed verdict matches EXPECT (default: derived as above),
# 1 when it does not, 2 on a setup error.
# Prints "VERDICT: WHOLE|BLIND (<reason>)". PLATFORM (such as linux/arm64) runs
# the base image of that architecture; PAIRS, STOP_S, CYCLES and SETTLE_S change
# the run.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
DISTRO=${1:?usage: pause_world.sh <distro> [deb]}
DEB=${2:-}
read -r _ PKG DIGEST PIN < <(grep -E "^$DISTRO " "$ROOT/distros.env") || { echo "unknown distro $DISTRO" >&2; exit 2; }
mounts=(-v "$HERE:/repro:ro")
expect=BLIND
if [ -n "$DEB" ]; then
  DEB=$(realpath "$DEB"); mounts+=(-v "$DEB:/pkg/$(basename "$DEB"):ro")
  pkg=$(dpkg-deb -f "$DEB" Package)
  log=$(dpkg-deb --fsys-tarfile "$DEB" | tar -xO "./usr/share/doc/$pkg/changelog.Debian.gz" 2>/dev/null | zcat)
  if grep -q 'a writer lost by lease is forgotten' <<< "$log" && grep -q 'not rebuilt while its removal still runs' <<< "$log"; then expect=WHOLE; fi
fi
expect=${EXPECT:-$expect}
out=$(docker run --rm ${PLATFORM:+--platform "$PLATFORM"} --shm-size=2g --memory=3g -e DISTRO="$DISTRO" -e PKG="$PKG" -e PIN="${PIN:-}" \
  -e PAIRS="${PAIRS:-8}" -e STOP_S="${STOP_S:-25}" -e CYCLES="${CYCLES:-3}" -e SETTLE_S="${SETTLE_S:-20}" "${mounts[@]}" \
  "ros:$DISTRO-ros-base@$DIGEST" bash /repro/pause_inner.sh 2>&1) || { echo "$out"; exit 2; }
echo "$out"
verdict=$(echo "$out" | sed -n 's/^VERDICT: \([A-Z]*\).*/\1/p')
[ "$verdict" = "$expect" ] && { echo "expected $expect: ok"; exit 0; }
echo "expected $expect, got ${verdict:-nothing}"; exit 1
