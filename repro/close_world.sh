#!/bin/bash
# close_world.sh lyrical [deb]
# Fix 18: one process opens a participant with publishers of 20 message types,
# closes it after up to half a second and starts again, while five other nodes
# come and go. New nodes ask the closing participant about its types, and
# without 0018 the answering thread uses a writer that is already deleted
# (SIGSEGV in dds.tls.requests). Ordinary load, nothing is held or forced, so
# this is a matter of chance: 21 crashes in 9,104 rounds without the fix, on two
# cores a world. SECS (default 900) is the length of the run.
# Only Fast DDS 3.x has the type lookup threads. "VERDICT: CLOSED" (no crash, no
# hang) is required of a package with 0018; one without it is only reported.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/.." && pwd)
DISTRO=${1:?usage: close_world.sh lyrical [deb]}; DEB=${2:-}
[ "$DISTRO" = lyrical ] || { echo "VERDICT: CLOSED ($DISTRO has no type lookup threads)"; exit 0; }
read -r _ PKG DIGEST PIN < <(grep -E "^$DISTRO " "$ROOT/distros.env")
mounts=(-v "$HERE:/repro:ro"); fixed=0
if [ -n "$DEB" ]; then
  DEB=$(realpath "$DEB"); mounts+=(-v "$DEB:/pkg/$(basename "$DEB"):ro"); pkg=$(dpkg-deb -f "$DEB" Package)
  fixed=$(dpkg-deb --fsys-tarfile "$DEB" | tar -xO "./usr/share/doc/$pkg/changelog.Debian.gz" 2>/dev/null | zcat | grep -c 'TypeLookupManager: stop its threads') || true
fi
out=$(docker run --rm --shm-size=512m -e DISTRO="$DISTRO" -e PKG="$PKG" -e PIN="${PIN:-}" -e SECS="${SECS:-900}" "${mounts[@]}" \
  "ros:$DISTRO-ros-base@$DIGEST" bash /repro/close_inner.sh 2>&1) || { echo "$out"; exit 2; }
echo "$out"
grep -q '^VERDICT: CLOSED' <<<"$out" && exit 0
grep -q '^VERDICT: CRASHED' <<<"$out" && [ "$fixed" = 0 ] && { echo "this package has no fix 18: reported only"; exit 0; }
exit 1
