# Sourced inside the containers (scripts/build-inner.sh, repro/install.sh).
# Input: DISTRO. Points apt at the dated mirrors of repro/snapshots.env and at
# nothing else; sets SRC_TAG and SRC_COMMIT. No network here. The ROS mirror is
# held to its checksum by a hook: when the InRelease (apt stores one it cannot
# check against a key as Release) that `apt-get update`
# fetched is another one, its lists are removed and the update fails.
read -r _ ROS_SNAPSHOT ROS_INRELEASE_SHA256 UBUNTU_SNAPSHOT SRC_TAG SRC_COMMIT < <(grep -E "^$DISTRO " /repro/snapshots.env) || { echo "no snapshot for $DISTRO"; return 1; }
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*
printf 'Types: deb\nURIs: http://snapshots.ros.org/%s/ubuntu\nSuites: %s\nComponents: main\nTrusted: yes\n' \
  "$ROS_SNAPSHOT" "$codename" > /etc/apt/sources.list.d/ros-snapshot.sources
printf 'Types: deb\nURIs: https://snapshot.ubuntu.com/ubuntu/%s\nSuites: %s %s-updates %s-security\nComponents: main universe restricted multiverse\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' \
  "$UBUNTU_SNAPSHOT" "$codename" "$codename" "$codename" > /etc/apt/sources.list.d/ubuntu-snapshot.sources
cat > /usr/local/bin/check-ros-snapshot <<EOS
#!/bin/sh
cd /var/lib/apt/lists || exit 1
f=\$(ls snapshots.ros.org_*Release 2>/dev/null)
[ -n "\$f" ] && echo "$ROS_INRELEASE_SHA256  \$f" | sha256sum -c --quiet - && exit 0
rm -f snapshots.ros.org_*
echo "snapshots.ros.org/$ROS_SNAPSHOT is not the mirror repro/snapshots.env pins" >&2
exit 1
EOS
chmod +x /usr/local/bin/check-ros-snapshot
echo 'APT::Update::Post-Invoke { "/usr/local/bin/check-ros-snapshot"; };' > /etc/apt/apt.conf.d/99ros-snapshot
