#!/usr/bin/env python3
"""A node that rewrites <out> every second with the other nodes it sees.

Usage: pause_wide.py <name> <out>
The line is "<uptime seconds> <other node names, comma separated, or ->". The
node also publishes /pause_<name> once a second, so every participant of the
world has an endpoint of its own.
"""
import os
import sys

import rclpy
from rclpy.node import Node
from std_msgs.msg import String

name, out = sys.argv[1], sys.argv[2]
rclpy.init()
node = Node(name)
pub = node.create_publisher(String, "/pause_" + name, 10)


def dump():
    pub.publish(String(data=name))
    seen = sorted(n for n in node.get_node_names() if n != name)
    with open("/proc/uptime") as f:
        now = int(float(f.read().split()[0]))
    with open(out + ".tmp", "w") as f:
        f.write("%d %s\n" % (now, ",".join(seen) or "-"))
    os.replace(out + ".tmp", out)


node.create_timer(1.0, dump)
try:
    rclpy.spin(node)
except BaseException:  # the reproducer ends it with SIGTERM
    pass
