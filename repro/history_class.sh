#!/bin/bash
# history_class.sh <distro> <0013|0014>
# One patch on the class it changes: compiles a small program
# (writer_history_reuse.cpp for 0013, reader_history_writers.cpp for 0014) with
# the sources of that class, first with every patch up to the one before it and
# then with it, plain, with AddressSanitizer and with ThreadSanitizer, against
# the stock library for the rest, and runs each for SECS seconds (default 60).
# Only Humble's Fast DDS 2.6.x lacks these fixes. They are races, so a short run
# without the patch can show nothing; that is a failure of the run, not a pass.
# Exit 0 on "VERDICT: FIXED", 1 otherwise.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/.." && pwd)
DISTRO=${1:?usage: history_class.sh <distro> <0013|0014>}; PATCH=${2:?usage: history_class.sh <distro> <0013|0014>}
[ "$DISTRO" = humble ] || { echo "VERDICT: FIXED (upstream has the fix on $DISTRO)"; exit 0; }
read -r _ PKG DIGEST _ < <(grep -E "^$DISTRO " "$ROOT/distros.env")
out=$(docker run --rm --security-opt seccomp=unconfined -e DISTRO="$DISTRO" -e PKG="$PKG" -e PATCH="$PATCH" -e SECS="${SECS:-60}" \
  -v "$HERE:/repro:ro" -v "$ROOT/patches:/patches:ro" "ros:$DISTRO-ros-base@$DIGEST" bash /repro/history_class_inner.sh 2>&1) || { echo "$out"; exit 1; }
echo "$out"
grep -q '^VERDICT: FIXED' <<<"$out"
