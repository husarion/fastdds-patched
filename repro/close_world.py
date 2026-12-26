# One process of close_world.sh: a participant opens with publishers of 20 types
# picked from the installed messages, lives up to 0.5 s and closes, again and again.
# Arguments: seconds, a file for the number of rounds done.
import importlib, os, random, sys, time
import rclpy
from rclpy.context import Context
T = []
for q in "std_msgs geometry_msgs sensor_msgs nav_msgs diagnostic_msgs shape_msgs stereo_msgs trajectory_msgs visualization_msgs".split():
    try: m = importlib.import_module(q + ".msg")
    except ImportError: continue
    T += [getattr(m, x) for x in dir(m) if isinstance(getattr(m, x), type)]
print(len(T), "types", flush=True)
end = time.time() + float(sys.argv[1]); n = 0
while time.time() < end:
    c = Context(); rclpy.init(context=c); v = rclpy.create_node("visitor", context=c)
    p = [v.create_publisher(t, f"/t{n}_{i}", 10) for i, t in enumerate(random.sample(T, 20))]
    time.sleep(random.random() * 0.5); v.destroy_node(); rclpy.shutdown(context=c); del p, v, c; n += 1
    open(sys.argv[2], "w").write(str(n))
