"""held.c in Python: a thread that holds a threading.Lock and sleeps 30 ms, 20 times, while three others wait."""
import json
import os
import threading
import time

ROUNDS, WAITERS = 20, 3
lock = threading.Lock()
sleeps, locks = [], []


def sleeper():
    for _ in range(ROUNDS):
        with lock:
            start = time.monotonic_ns()
            time.sleep(0.03)
            sleeps.append({"tid": threading.get_native_id(), "ns": time.monotonic_ns() - start})
        time.sleep(0.001)


def waiter():
    for _ in range(ROUNDS):
        start = time.monotonic_ns()
        with lock:
            locks.append({"tid": threading.get_native_id(), "ns": time.monotonic_ns() - start})
        time.sleep(0.001)


threads = [threading.Thread(target=sleeper)] + [threading.Thread(target=waiter) for _ in range(WAITERS)]
for t in threads:
    t.start()
for t in threads:
    t.join()
start = time.monotonic_ns()
time.sleep(0.2)
truth = {"prog": "held-py", "sleeps": sleeps, "locks": locks, "last_sleep_ns": time.monotonic_ns() - start}
line = json.dumps(truth) + "\n"
if path := os.environ.get("KNOWN_TRUTH"):
    with open(path, "a") as f:
        f.write(line)
else:
    os.write(2, line.encode())
print("held done", flush=True)
