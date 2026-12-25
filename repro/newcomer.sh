# shellcheck shell=bash
# Sourced by inner.sh and host_id_inner.sh inside the container.
# sees <topic>: 0 when a newcomer's topic list has <topic>, 1 when it does not.
# The list is read to its end before it is searched. `ros2 ... | grep -q` closes
# the pipe at the first match while ros2 still writes the topics after it, ros2
# then exits 120 (BrokenPipeError), and pipefail read that as a missing topic.
# A listing that fails by itself (a crash, an error, the time limit) ends the
# test with the verdict LISTING, which no caller expects: it is neither an open
# nor a closed world.
sees() {
  local out rc
  out=$(timeout -s INT -k 5 40 ros2 topic list --no-daemon --spin-time 3 2>/tmp/listing.err); rc=$?
  if [ "$rc" != 0 ]; then
    tail -n 20 /tmp/listing.err
    echo "VERDICT: LISTING (ros2 topic list exited $rc; its output $(grep -qx "$1" <<<"$out" && echo has || echo lacks) $1)"
    exit 1
  fi
  grep -qx "$1" <<<"$out"
}
