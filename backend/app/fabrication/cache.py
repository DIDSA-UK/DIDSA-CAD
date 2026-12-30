"""A dict that forgets what was used longest ago, for requests that run side by side."""

from __future__ import annotations

import threading
from collections import OrderedDict


class Cache:
    def __init__(self, most: int):
        self._most = most
        self._kept: OrderedDict = OrderedDict()
        self._lock = threading.Lock()

    def get(self, key):
        with self._lock:
            if key not in self._kept:
                return None
            self._kept.move_to_end(key)
            return self._kept[key]

    def put(self, key, value):
        """Gives back what is kept: two that worked out the same at one time then share it."""
        with self._lock:
            value = self._kept.setdefault(key, value)
            while len(self._kept) > self._most:
                self._kept.popitem(last=False)
            return value

    def clear(self) -> None:
        with self._lock:
            self._kept.clear()
