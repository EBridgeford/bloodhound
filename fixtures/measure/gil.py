"""4 rounds of 50 threads that each sum a range: many short threads that pass one lock around."""
import threading

for _ in range(4):
    threads = [threading.Thread(target=lambda: sum(range(60_000))) for _ in range(50)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
