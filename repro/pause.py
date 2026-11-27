#!/usr/bin/env python3
"""A node that rewrites <out> every second with what it sees of the other one.

Usage: pause.py <name> <peer> <out>
The line is "<uptime seconds> <other node names, comma separated, or -> <n>",
n being the number of publishers it counts on the peer's topic /pause_<peer>.
"""
import os
import sys

import rclpy
from rclpy.node import Node
from std_msgs.msg import String

name, peer, out = sys.argv[1], sys.argv[2], sys.argv[3]
rclpy.init()
node = Node(name)
pub = node.create_publisher(String, "/pause_" + name, 10)
sub = node.create_subscription(String, "/pause_" + peer, lambda _m: None, 10)


def dump():
    pub.publish(String(data=name))
    seen = sorted(n for n in node.get_node_names() if n != name)
    with open("/proc/uptime") as f:
        now = int(float(f.read().split()[0]))
    with open(out + ".tmp", "w") as f:
        f.write("%d %s %d\n" % (now, ",".join(seen) or "-", node.count_publishers("/pause_" + peer)))
    os.replace(out + ".tmp", out)


node.create_timer(1.0, dump)
try:
    rclpy.spin(node)
except BaseException:  # the reproducer ends it with SIGTERM
    pass
