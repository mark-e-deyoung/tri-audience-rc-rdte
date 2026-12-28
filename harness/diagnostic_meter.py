"""Process-local diagnostic counters. Never use as authorization evidence."""
import threading
import time
import uuid


class DiagnosticMeter:
    def __init__(self):
        self._lock = threading.Lock()
        self._generation = uuid.uuid4().hex
        self._start = time.monotonic_ns()
        self._sequence = 0
        self._counts = dict(auth=0, http_policy=0, websocket_policy=0)

    def denied(self, category):
        if type(category) is not str or category not in self._counts:
            raise ValueError("unsupported denial category")
        with self._lock:
            self._counts[category] += 1

    def read(self):
        with self._lock:
            self._sequence += 1
            return {
                "scope": "process-local",
                "generation": self._generation,
                "sequence": self._sequence,
                "elapsed_ms": (time.monotonic_ns() - self._start) // 1_000_000,
                "denials": self._counts.copy(),
                "independently_verified": False,
            }


meter = DiagnosticMeter()
