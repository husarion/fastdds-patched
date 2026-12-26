#!/bin/bash
# Runs inside ros:<distro>-ros-base with a network (local_reader_pointer.sh).
set -eo pipefail
. /repro/snapshots.sh
version=$(sed "s/^[^_]*_//; s/-.*//" <<<"$SRC_TAG")
git -c advice.detachedHead=false clone -q --depth 1 -b "$SRC_TAG" https://github.com/ros2-gbp/fastdds-release /b
cd /b; [ "$(git rev-parse HEAD)" = "$SRC_COMMIT" ] || { echo "VERDICT: SETUP (another source)"; exit 2; }
fails=0
for state in without with; do
  for p in /patches/"$version"/*.patch; do
    # first every patch but 0011, then 0011 on top of them
    is11=no; [[ $p == */0011-* ]] && is11=yes
    if [ "$state" = without ] && [ $is11 = yes ]; then continue; fi
    if [ "$state" = with ] && [ $is11 = no ]; then continue; fi
    patch -p1 -s <"$p"
  done
  inc=include; hdr='<fastrtps/utils/RefCountedPointer.hpp>'; ns=fastrtps
  [ -f include/fastrtps/utils/RefCountedPointer.hpp ] || { inc=src/cpp; hdr='<utils/RefCountedPointer.hpp>'; ns=fastdds; }
  for san in plain tsan; do
    # The shared libtsan of Lyrical's compiler jumps into a function of libc in a way
    # that arm64 processors with branch target checks refuse (SIGILL), the static one does not.
    flags="-O2 -g"; [ $san = tsan ] && flags="$flags -fsanitize=thread -static-libtsan"
    # shellcheck disable=SC2086  # flags is a list of options
    g++ -std=c++17 -pthread $flags -I$inc -DHEADER="$hdr" -DNS=$ns /repro/local_reader_pointer.cpp -o "/tmp/$state-$san"
    rc=0; setarch -R "/tmp/$state-$san" "$SECS" >"/tmp/$state-$san.log" 2>&1 || rc=$?
    echo "$state 0011, $san: rc=$rc, $(grep '^rounds' "/tmp/$state-$san.log" || tail -1 "/tmp/$state-$san.log"), sanitizer reports $(grep -c 'WARNING: ThreadSanitizer' "/tmp/$state-$san.log" || true)"
    if [ "$state" = with ] && [ $rc != 0 ]; then fails=1; fi
    if [ "$state$san" = withoutplain ] && [ $rc != 1 ]; then echo "without 0011 the plain run showed nothing in $SECS s: no proof in this run"; fails=1; fi
  done
done
[ $fails = 0 ] && echo "VERDICT: FIXED" || echo "VERDICT: FAILED"
