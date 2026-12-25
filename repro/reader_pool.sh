#!/bin/bash
# reader_pool.sh <distro> [deb]
# A KEEP_LAST reader whose instance is full discards a sample with an older
# source timestamp than the oldest it keeps. Without patch 0016 every such
# sample takes one change of the reader's pool with it, and a reader that has
# none left takes no more samples. In a container of the pinned base image,
# reader_pool.cpp (compiled against the package under test) fills a reader that
# does not take, sends it more old samples than its pool holds, then new ones,
# and looks whether it holds the new ones at the end: reliable at depth 4 and 1
# with a pool of 50, reliable with the default limits (5000), best effort, and
# intraprocess. Controls that work on every package: samples in order (reliable
# and best effort), and old samples that come in fragments.
#
# With a .deb, that package is installed first. Expected: LEAKED for the stock
# package and for one without 0016, RETURNED for one with it (read from the
# package changelog). About a minute, plus apt for the pinned stock package.
#
# Exit 0 when the observed verdict matches EXPECT (default: derived as above),
# 1 when it does not, 2 on a setup error. CPUS pins the container's cores.
# Prints "VERDICT: LEAKED|RETURNED|MIXED (...)" from the container; the last
# line says whether that was expected.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
DISTRO=${1:?usage: reader_pool.sh <distro> [deb]}
DEB=${2:-}
DISTROS_ENV=${DISTROS_ENV:-$ROOT/distros.env}
read -r _ PKG DIGEST PIN < <(grep -E "^$DISTRO " "$DISTROS_ENV") || { echo "unknown distro $DISTRO" >&2; exit 2; }
mounts=(-v "$HERE:/repro:ro")
expect=LEAKED
if [ -n "$DEB" ]; then
  DEB=$(realpath "$DEB"); mounts+=(-v "$DEB:/pkg/$(basename "$DEB"):ro")
  pkg=$(dpkg-deb -f "$DEB" Package)
  # the whole changelog is read: grep -q would end the pipe early and pipefail would call that a miss
  n=$(dpkg-deb --fsys-tarfile "$DEB" | tar -xO "./usr/share/doc/$pkg/changelog.Debian.gz" 2>/dev/null | zcat | grep -c 'KEEP_LAST history discards') || true
  [ "${n:-0}" -gt 0 ] && expect=RETURNED
fi
expect=${EXPECT:-$expect}
out=$(docker run --rm ${CPUS:+--cpuset-cpus "$CPUS"} ${NAME:+--name "$NAME"} -e DISTRO="$DISTRO" -e PKG="$PKG" -e PIN="${PIN:-}" \
  "${mounts[@]}" "ros:$DISTRO-ros-base@$DIGEST" bash /repro/reader_pool_inner.sh 2>&1) || { echo "$out"; exit 2; }
echo "$out"
verdict=$(echo "$out" | sed -n 's/^VERDICT: \([A-Z]*\).*/\1/p')
[ "$verdict" = "$expect" ] && { echo "expected $expect: ok"; exit 0; }
echo "expected $expect, got ${verdict:-nothing}"; exit 1
