#!/bin/bash
# build.sh <distro> [outdir]
# Rebuilds the ROS apt package ros-<distro>-fastrtps (Humble, Jazzy) or
# ros-<distro>-fastdds (Lyrical) from its own source (the dated mirrors and the
# source commit are in repro/snapshots.env) with every patch
# under patches/<upstream version>/, for the architecture of this host, and
# writes the .deb to <outdir> (default out/<distro>/). The version is the
# stock binary version (distros.env's version field, or the one the pinned base
# image carries) plus "+husarion<N>", so it sorts above the package it
# replaces: v1 was +husarion1 (0001), v2 +husarion4 (0001-0003; +husarion2 and
# +husarion3 were unreleased test builds, and the +husarion2 one is broken, so
# the name is never reused), v3 +husarion5 (0001-0003, Jazzy on 2.14.7), v4 is
# +husarion6 (0001-0003 everywhere, 0004 on Jazzy's 2.14.7), +husarion7 adds
# 0005 on Jazzy's 2.14.7, +husarion8 (v6) rebuilds Humble on the 2026-10-31
# build of 2.6.12, +husarion10 (v7) adds 0006, 0007 and 0008 on Jazzy's 2.14.7 (+husarion9 was an unreleased build without 0008 whose 0007 never released its removal gate, so that name is not reused either), +husarion11 (v8) adds 0006, 0007 and 0008 on Humble's 2.6.12 and Lyrical's 3.6.2. +husarion12 and +husarion13 were
# unreleased test builds, so those names are not reused either, +husarion14 (v8.1)
# adds 0016 on all three, +husarion15 (v9) adds 0009, 0012, 0013 and 0014 on
# Humble's 2.6.12, 0010 on Jazzy's 2.14.7 and Lyrical's 3.6.2, 0011 on all three
# and 0018 on Lyrical's. Every release takes one new N for every distro. PLATFORM (such as linux/arm64) builds for another
# architecture through docker's emulation, for a local build of what the release
# workflow builds on its native runners.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DISTRO=${1:?usage: build.sh <distro> [outdir]}
OUT=$(realpath -m "${2:-$HERE/out/$DISTRO}")
read -r _ PKG DIGEST PIN < <(grep -E "^$DISTRO " "$HERE/distros.env") || { echo "unknown distro $DISTRO" >&2; exit 2; }
SUFFIX=${SUFFIX:-+husarion15}
mkdir -p "$OUT"
docker run --rm ${PLATFORM:+--platform "$PLATFORM"} -e DISTRO="$DISTRO" -e PKG="$PKG" -e SUFFIX="$SUFFIX" -e PIN="${PIN:-}" -e HOST_UID="$(id -u)" \
  -v "$HERE/patches:/patches:ro" -v "$HERE/licenses:/licenses:ro" -v "$HERE/scripts:/scripts:ro" -v "$HERE/repro:/repro:ro" -v "$OUT:/out" \
  "ros:$DISTRO-ros-base@$DIGEST" bash /scripts/build-inner.sh
ls -l "$OUT"
