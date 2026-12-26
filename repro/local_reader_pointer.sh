#!/bin/bash
# local_reader_pointer.sh <distro>
# Patch 0011 on the class it changes, alone: compiles local_reader_pointer.cpp
# against the pinned source with every patch but 0011 and then with it, plain
# and with ThreadSanitizer, and runs each for SECS seconds (default 60). Without
# 0011 a thread gets a reference to a reader that is already deleted; with it
# never. It is a race, so a short run without 0011 can show nothing; that is a
# failure of the run, not a pass. No Fast DDS library and no ROS node runs.
# Exit 0 on "VERDICT: FIXED", 1 otherwise.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/.." && pwd)
DISTRO=${1:?usage: local_reader_pointer.sh <distro>}
read -r _ PKG DIGEST _ < <(grep -E "^$DISTRO " "$ROOT/distros.env") || { echo "unknown distro $DISTRO" >&2; exit 2; }
out=$(docker run --rm --security-opt seccomp=unconfined -e DISTRO="$DISTRO" -e PKG="$PKG" -e SECS="${SECS:-60}" \
  -v "$HERE:/repro:ro" -v "$ROOT/patches:/patches:ro" "ros:$DISTRO-ros-base@$DIGEST" bash /repro/local_reader_pointer_inner.sh 2>&1) || { echo "$out"; exit 1; }
echo "$out"
grep -q '^VERDICT: FIXED' <<<"$out"
