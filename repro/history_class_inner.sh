#!/bin/bash
# Runs inside ros:<distro>-ros-base with a network (history_class.sh).
set -eo pipefail
. /repro/snapshots.sh
version=$(sed "s/^[^_]*_//; s/-.*//" <<<"$SRC_TAG")
git -c advice.detachedHead=false clone -q --depth 1 -b "$SRC_TAG" https://github.com/ros2-gbp/fastdds-release /b
cd /b; [ "$(git rev-parse HEAD)" = "$SRC_COMMIT" ] || { echo "VERDICT: SETUP (another source)"; exit 2; }
case $PATCH in
  0013) test=writer_history_reuse.cpp; src=(src/cpp/rtps/history/WriterHistory.cpp src/cpp/rtps/history/History.cpp); mine='WriterHistory::|rtps::History::';;
  0014) test=reader_history_writers.cpp; src=(src/cpp/fastdds/subscriber/history/DataReaderHistory.cpp); mine='DataReaderHistory::|DataReaderInstance::';;
  *) echo "VERDICT: SETUP (no test for patch $PATCH)"; exit 2;;
esac
fails=0; red=0; P=/opt/ros/$DISTRO
for state in without with; do
  for p in /patches/"$version"/*.patch; do
    # first every patch before this one, then this one on top of them
    n=${p##*/}; n=${n%%-*}
    if [ "$state" = without ] && [[ ! $n < $PATCH ]]; then continue; fi
    if [ "$state" = with ] && [ "$n" != "$PATCH" ]; then continue; fi
    patch -p1 -s <"$p"
  done
  mkdir -p "/s/$state"; cp "${src[@]}" "/s/$state/"
  for san in plain asan tsan; do
    flags="-O2 -g"; [ $san = asan ] && flags="$flags -fsanitize=address"; [ $san = tsan ] && flags="$flags -fsanitize=thread"
    # The stock package's own headers and library, and the class on top.
    # shellcheck disable=SC2086  # flags is a list of options
    g++ -std=c++17 -pthread $flags -w -I"$P/include" -I"$P/include/fastrtps" -I"$P/include/fastcdr" -I"$P/include/foonathan_memory" -Isrc/cpp -Ithirdparty/boost/include -I"$(dirname "${src[0]}")" "/repro/$test" "/s/$state/"*.cpp \
      -o "/tmp/$state-$san" -L"$P/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$P/lib"
    log=/tmp/$state-$san.log
    rc=0; TSAN_OPTIONS="exitcode=0" setarch -R timeout -k 5 $((SECS + 60)) "/tmp/$state-$san" "$SECS" >"$log" 2>&1 || rc=$?
    asan=$(grep -m1 -o 'ERROR: AddressSanitizer: [a-z-]*' "$log" || true)
    # the library is not built for ThreadSanitizer, so only reports with a frame of the class count
    tsan=$(awk -v m="$mine" '/^WARNING: ThreadSanitizer/{r=""} {r=r "\n" $0} /^SUMMARY: ThreadSanitizer/{if(r ~ m)n++} END{print n+0}' "$log")
    echo "$state $PATCH, $san: rc=$rc, $(grep '^rounds' "$log" | tail -1)${asan:+, $asan}; ThreadSanitizer reports $(grep -c '^WARNING: ThreadSanitizer' "$log" || true), in the class $tsan"
    bad=0; { [ $rc != 0 ] || [ -n "$asan" ] || [ "$tsan" != 0 ]; } && bad=1
    [ $rc = 2 ] && { tail -5 "$log"; echo "VERDICT: SETUP (the program did not start)"; exit 2; }
    if [ $state = with ] && [ $bad = 1 ]; then fails=1; tail -60 "$log"; fi
    if [ $state = without ] && [ $bad = 1 ]; then red=1; fi
    [ -d /out ] && cp "$log" "/out/$PATCH-$state-$san.log"
  done
done
[ $red = 1 ] || { echo "without $PATCH no run showed anything in $SECS s: no proof"; fails=1; }
[ $fails = 0 ] && echo "VERDICT: FIXED" || echo "VERDICT: FAILED"
