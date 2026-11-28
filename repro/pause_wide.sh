#!/bin/bash
# pause_wide.sh <distro> [deb]
# pause_world.sh with one world instead of eight pairs: twelve "driver"
# processes and one "bridge" process (pause_wide.py, one node and one publisher
# each) in one domain, under the robot world's shared-memory-only profile with
# FASTDDS_HOST_ID set. The bridge is stopped for 25 s and resumed, three times,
# 1 s apart, as `podman pause` of a robot's rosbridge container does it. Every
# driver drops the silent bridge by lease, and the resumed bridge finds every
# lease overdue at once.
#
# A pair cannot show what a world shows, in two ways.
#
# With twelve remote participants a listener thread that is held up on each
# announcement falls behind all of them, their leases run out again, and the
# node lists never settle. The first build of fix 7 (+husarion9, unreleased)
# did that: its removal released the gate by a GUID the removal itself had just
# cleared, so every participant removed by lease stayed in the gate, each later
# announcement of it waited out the gate's 5 s, and pause_world.sh read that
# build whole.
#
# And the resumed bridge does not drop all twelve: its listener threads renew
# most of the leases from the messages that queued up while its event thread
# removes the first few. Every driver dropped the bridge, so most drivers build
# a new proxy for a writer that still holds them as up to date, a heartbeat of
# that writer reaches the new proxy before its initial ACKNACK is sent, and the
# latched ros_discovery_info sample never comes again: the bridge's node stays
# out of those drivers' node lists (fix 8).
#
# From 30 s to 90 s after the last resume, once a second, the world is whole
# when the bridge lists every driver, every driver lists the bridge and every
# driver lists every other driver (the drivers were never stopped and must not
# lose each other). Verdict WHOLE: whole on every sample. BLIND: any sample
# not whole.
#
# Expected: BLIND without the three fixes (stock: the bridge lists no driver
# and no driver lists the bridge), WHOLE for a package that carries fixes 6, 7
# and 8 (read from the package changelog).
#
# Exit 0 when the observed verdict matches EXPECT (default: derived as above),
# 1 when it does not, 2 on a setup error.
# Prints "VERDICT: WHOLE|BLIND (<reason>)". PLATFORM (such as linux/arm64) runs
# the base image of that architecture; DRIVERS, STOP_S, CYCLES, SETTLE_S and
# HOLD_S change the run.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
DISTRO=${1:?usage: pause_wide.sh <distro> [deb]}
DEB=${2:-}
read -r _ PKG DIGEST PIN < <(grep -E "^$DISTRO " "$ROOT/distros.env") || { echo "unknown distro $DISTRO" >&2; exit 2; }
mounts=(-v "$HERE:/repro:ro")
expect=BLIND
if [ -n "$DEB" ]; then
  DEB=$(realpath "$DEB"); mounts+=(-v "$DEB:/pkg/$(basename "$DEB"):ro")
  pkg=$(dpkg-deb -f "$DEB" Package)
  log=$(dpkg-deb --fsys-tarfile "$DEB" | tar -xO "./usr/share/doc/$pkg/changelog.Debian.gz" 2>/dev/null | zcat)
  if grep -q 'a writer lost by lease is forgotten' <<< "$log" && grep -q 'not rebuilt while its removal still runs' <<< "$log" \
    && grep -q 'initial ACKNACK goes out before the answer to a first heartbeat' <<< "$log"; then expect=WHOLE; fi
fi
expect=${EXPECT:-$expect}
out=$(docker run --rm ${PLATFORM:+--platform "$PLATFORM"} --shm-size=2g --memory=3g -e DISTRO="$DISTRO" -e PKG="$PKG" -e PIN="${PIN:-}" \
  -e DRIVERS="${DRIVERS:-12}" -e STOP_S="${STOP_S:-25}" -e CYCLES="${CYCLES:-3}" -e SETTLE_S="${SETTLE_S:-30}" -e HOLD_S="${HOLD_S:-60}" "${mounts[@]}" \
  "ros:$DISTRO-ros-base@$DIGEST" bash /repro/pause_wide_inner.sh 2>&1) || { echo "$out"; exit 2; }
echo "$out"
verdict=$(echo "$out" | sed -n 's/^VERDICT: \([A-Z]*\).*/\1/p')
[ "$verdict" = "$expect" ] && { echo "expected $expect: ok"; exit 0; }
echo "expected $expect, got ${verdict:-nothing}"; exit 1
