#!/bin/bash
# Runs inside ros:<distro>-ros-base (build.sh). Inputs: DISTRO, PKG, SUFFIX,
# PIN (optional: the stock source version to patch), HOST_UID, /patches, /licenses,
# /repro (the dated mirrors), output to /out.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
name="ros-$DISTRO-$PKG"
# Paths of code that is neither Fast DDS's own nor the C and C++ runtime.
FOREIGN='^/b/src/thirdparty/|^/opt/ros/|^/usr/include/([a-z0-9_]+-linux-gnu/)?(asio|boost|foonathan|nlohmann|tao|openssl|tinyxml2)|/utils/md5\.'
# Only the dated mirrors from here on (repro/snapshots.env).
. /repro/snapshots.sh
apt-get update -qq
apt-get install -y -qq --no-install-recommends dpkg-dev fakeroot git ca-certificates >/dev/null
# The mirror can be ahead of the base image: install the pinned stock
# version first, so the build patches exactly that one.
# PIN is the source version; the binary adds a per-architecture build stamp.
if [ -n "${PIN:-}" ]; then
  pin_bin=$(apt-cache madison "$name" | awk -v p="$PIN" '{v=$3} v==p || index(v, p ".")==1 {print v; exit}')
  [ -n "$pin_bin" ] || { echo "the mirror has no $name $PIN" >&2; exit 1; }
  apt-get install -y -qq --no-install-recommends "$name=$pin_bin" >/dev/null
fi
bin_ver=$(dpkg-query -W -f='${Version}' "$name")
up_ver=${bin_ver%%-*}
patchdir=/patches/$up_ver
[ -d "$patchdir" ] || { echo "no patches/$up_ver for $name $bin_ver: add the patch for this upstream version" >&2; exit 1; }
mkdir -p /b && cd /b
git -c advice.detachedHead=false clone -q --depth 1 -b "$SRC_TAG" https://github.com/ros2-gbp/fastdds-release src
cd src
[ "$(git rev-parse HEAD)" = "$SRC_COMMIT" ] || { echo "$SRC_TAG is $(git rev-parse HEAD), expected $SRC_COMMIT" >&2; exit 1; }
rm -rf .git
src_ver=$(dpkg-parsechangelog -S Version)
[ "${bin_ver#"$src_ver"}" != "$bin_ver" ] || { echo "source $src_ver does not match the installed $bin_ver" >&2; exit 1; }
apt-get build-dep -y -qq ./ >/dev/null
echo "source $SRC_TAG $SRC_COMMIT; mirrors: $(sed -n 's/^URIs: //p' /etc/apt/sources.list.d/*.sources | tr '\n' ' ')"
# 0009 on its own opens two gaps that 0011 closes (see both headers).
if compgen -G "$patchdir/0009-intraprocess-*" >/dev/null && ! compgen -G "$patchdir/0011-intraprocess-*" >/dev/null; then
  echo "patches/$up_ver has 0009 without 0011: not built" >&2; exit 1
fi
for p in "$patchdir"/*.patch; do echo "applying $(basename "$p")"; patch -p1 --forward < "$p"; done
new_ver="$bin_ver$SUFFIX"
{ printf '%s (%s) %s; urgency=high\n\n' "$name" "$new_ver" "$(lsb_release -cs)"
  for p in "$patchdir"/*.patch; do printf '  * %s\n' "$(sed -n 's/^Subject: \(\[PATCH[^]]*\] \)\{0,1\}//p' "$p" | head -1)"; done
  # the statement of changes the Apache licence asks for (section 4b)
  printf '  * Husarion modified the Fast DDS source. Changed or added files:\n'
  sed -n 's/^+++ b\///p' "$patchdir"/*.patch | cut -f1 | sort -u | sed 's/^/    /'
  printf '\n -- Husarion <support@husarion.com>  %s\n\n' "$(date -R)"
  cat debian/changelog; } > /tmp/changelog && mv /tmp/changelog debian/changelog
# The licences of the third-party code that is compiled in go into the package's
# copyright file (licenses/components: file, name, pattern of its source paths).
# It is the one place next to the changelog that images without documentation keep.
{ printf '\nThird-party code compiled into this package, with its licence texts.\n'
  while IFS='|' read -r file title _; do case $file in ''|'#'*) continue;; esac
    printf '\n%s\n\n' "$title"; sed 's/^/    /; s/ *$//' "/licenses/$file"; done < /licenses/components; } > /tmp/third-party
{ cat debian/copyright; sed 's/^$/./; s/^/ /' /tmp/third-party; } > /tmp/copyright && mv /tmp/copyright debian/copyright
DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)" dpkg-buildpackage -b -uc -us >/b/build.log 2>&1 || { tail -40 /b/build.log; exit 1; }
# Every foreign file the compiler read has to belong to a listed component.
find . -name '*.d' -path '*CMakeFiles*' -exec cat {} + | tr -s ' \\' '\n' | grep '^[/.]' | sed 's/:$//' | xargs -r realpath -mq | sort -u > /tmp/deps
[ "$(wc -l < /tmp/deps)" -gt 500 ] || { echo "no list of the files the compiler read" >&2; exit 1; }
grep -v '^#' /licenses/components | cut -d'|' -f3- > /tmp/known
unlisted=$(grep -E "$FOREIGN" /tmp/deps | grep -vEf /tmp/known || true)
[ -z "$unlisted" ] || { echo "third-party code without a licence text in licenses/:"; sed "s|/[^/]*$||" <<< "$unlisted" | sort -u | head -20; exit 1; }
while IFS='|' read -r file title re; do case $file in ''|'#'*) continue;; esac
  echo "third-party: $title: $(grep -cE "$re" /tmp/deps || true) files"; done < /licenses/components
cp /b/"${name}"_*.deb /out/
chown -R "$HOST_UID" /out
echo "built $name $new_ver"
