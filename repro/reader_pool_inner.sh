#!/bin/bash
# Runs inside ros:<distro>-ros-base (reader_pool.sh). No set -u: the distro's
# setup script reads unset variables.
set -o pipefail
export DEBIAN_FRONTEND=noninteractive
. /repro/install.sh || exit 1
source "/opt/ros/$DISTRO/setup.bash"
P=/opt/ros/$DISTRO
inc=(-I"$P/include"); for d in "$P"/include/{fastdds,fastrtps,fastcdr,foonathan_memory} "$P"/includefast*; do [ -d "$d" ] && inc+=(-I"$d"); done
g++ -std=c++17 -O1 -w "${inc[@]}" /repro/reader_pool.cpp -o /tmp/reader_pool -L"$P/lib" "-l$PKG" -Wl,--allow-shlib-undefined -pthread \
  || { echo "VERDICT: SETUP (the test program does not compile)"; exit 1; }
d=20
run() { d=$((d + 1)); timeout -k 5 90 /tmp/reader_pool "$@" "$d" 2>/dev/null || echo "CASE $1: SETUP (exit $?)"; }
#   name                 reliable depth max_samples discards older bytes intraprocess
out=$(
  run control            1 4 50 400 0 100 0
  run control-besteffort 0 1 50 400 0 100 0
  run control-fragments  1 4 50 400 1 100000 0
  run reliable-depth4    1 4 50 400 1 100 0
  run reliable-depth1    1 1 50 400 1 100 0
  run reliable-default   1 4 5000 5600 1 100 0
  run besteffort-depth1  0 1 50 400 1 100 0
  run intraprocess       1 4 50 400 1 100 1
)
echo "$out"
dead=$(grep '^CASE' <<< "$out" | grep -v '^CASE control' | grep -c ' DEAD:')
works=$(grep '^CASE' <<< "$out" | grep -v '^CASE control' | grep -c ' WORKS:')
controls=$(grep '^CASE control' <<< "$out" | grep -c ' WORKS:')
if [ "$controls" != 3 ] || [ $((dead + works)) != 5 ]; then echo "VERDICT: SETUP ($controls of 3 controls work, $((dead + works)) of 5 cases gave a result)"; exit 1; fi
if [ "$dead" = 0 ]; then echo "VERDICT: RETURNED (5 of 5 readers work after the discards)"
elif [ "$works" = 0 ]; then echo "VERDICT: LEAKED (5 of 5 readers are dead after the discards)"
else echo "VERDICT: MIXED ($dead of 5 readers are dead after the discards)"; fi
