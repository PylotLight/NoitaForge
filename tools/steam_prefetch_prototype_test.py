"""Isolated scheduling experiment; does not import or call the Steam wrapper.

Run: python3 tools/steam_prefetch_prototype_test.py
The delays and rows below are synthetic, not measurements of Steam.
"""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from threading import Event, Lock
from time import perf_counter, sleep
import unittest


@dataclass
class FakeService:
    pages: list[list[str]]
    page_delay: float = 0.0
    download_delay: float = 0.0
    slow_file: str = ""
    slow_delay: float = 0.0
    cancel_on: str = ""
    fail_page: int = -1
    cancel: Event = field(default_factory=Event)
    lock: Lock = field(default_factory=Lock)
    active_pages: int = 0
    max_pages: int = 0
    active_downloads: int = 0
    max_downloads: int = 0
    calls: list[int] = field(default_factory=list)
    writes: list[str] = field(default_factory=list)
    snapshot: bool = False
    missing_once: set[str] = field(default_factory=set)

    def page(self, index):
        with self.lock:
            self.calls.append(index)
            self.active_pages += 1
            self.max_pages = max(self.max_pages, self.active_pages)
        try:
            sleep(self.page_delay)
            if index == self.fail_page:
                raise RuntimeError("page failed")
            return self.pages[index]
        finally:
            with self.lock:
                self.active_pages -= 1

    def download(self, name):
        with self.lock:
            assert self.snapshot, "write before snapshot"
            self.active_downloads += 1
            self.max_downloads = max(self.max_downloads, self.active_downloads)
        try:
            sleep(self.slow_delay if name == self.slow_file else self.download_delay)
            if name == self.cancel_on:
                self.cancel.set()
            if self.cancel.is_set():
                return False
            with self.lock:
                if name in self.missing_once:
                    self.missing_once.remove(name)
                    return False
                self.writes.append(name)
            return True
        finally:
            with self.lock:
                self.active_downloads -= 1


def simulate(service, prefetch):
    """One outstanding future, one page worker, six download workers.

    This models only scheduling and invariants; it is not production code.
    Cancellation is cooperative in this fake and is not a process-kill test.
    """
    service.snapshot = True
    seen = set()
    missing = []
    start = perf_counter()
    with ThreadPoolExecutor(max_workers=1) as pages, ThreadPoolExecutor(max_workers=6) as downloads:
        pending = pages.submit(service.page, 0)
        for index in range(len(service.pages)):
            rows = pending.result()
            if service.cancel.is_set():
                break
            pending = (
                pages.submit(service.page, index + 1)
                if prefetch and index + 1 < len(service.pages) else None
            )
            jobs = []
            for name in rows:
                if name not in seen:
                    seen.add(name)
                    jobs.append((name, downloads.submit(service.download, name)))
            for name, result in jobs:
                if not result.result():
                    missing.append(name)
            if service.cancel.is_set():
                break
            if pending is None and index + 1 < len(service.pages):
                pending = pages.submit(service.page, index + 1)
        if not service.cancel.is_set():
            for name in missing:
                if not service.download(name):
                    raise RuntimeError("retry failed")
    return perf_counter() - start


class PrototypeTests(unittest.TestCase):
    def test_bounds_order_dedup_and_retry(self):
        service = FakeService([["a", "b", "c"], ["c", "d"], ["e"]], missing_once={"b"})
        simulate(service, True)
        self.assertEqual(service.calls, [0, 1, 2])
        self.assertCountEqual(service.writes, ["a", "b", "c", "d", "e"])
        self.assertEqual(service.max_pages, 1)
        self.assertLessEqual(service.max_downloads, 6)

    def test_page_failure_waits_for_prior_downloads(self):
        service = FakeService([["a"], ["b"]], download_delay=0.02, fail_page=1)
        with self.assertRaisesRegex(RuntimeError, "page failed"):
            simulate(service, True)
        self.assertEqual(service.writes, ["a"])
        self.assertEqual(service.active_downloads, 0)

    def test_fetch_overlaps_download(self):
        next_page = Event()

        class OverlapService(FakeService):
            def page(self, index):
                result = super().page(index)
                if index == 1:
                    next_page.set()
                return result

            def download(self, name):
                if name == "a":
                    assert next_page.wait(2), "next page did not overlap download"
                return super().download(name)

        service = OverlapService([["a"], ["b"]])
        simulate(service, True)
        self.assertEqual(service.writes, ["a", "b"])

    def test_cancellation_stops_next_page_processing(self):
        service = FakeService([["a"], ["b"]], download_delay=0.02, cancel_on="a")
        simulate(service, True)
        self.assertEqual(service.calls, [0, 1])
        self.assertEqual(service.writes, [])

    def test_mock_timings(self):
        pages = [[f"{p}-{i}" for i in range(6)] for p in range(4)]
        for label, page_delay, download_delay in [("page-heavy", 0.08, 0.02), ("download-heavy", 0.02, 0.12)]:
            baseline = simulate(FakeService(pages, page_delay, download_delay), False)
            overlap = simulate(FakeService(pages, page_delay, download_delay), True)
            print(f"{label}: sequential={baseline:.3f}s overlap={overlap:.3f}s (synthetic)")
        # One outlier dominates the sweep: only the next page's latency can
        # be hidden, not the slow download itself.
        baseline = simulate(FakeService(pages, 0.02, 0.01, "0-0", 0.35), False)
        overlap = simulate(FakeService(pages, 0.02, 0.01, "0-0", 0.35), True)
        print(f"slow-final-file: sequential={baseline:.3f}s overlap={overlap:.3f}s (synthetic)")
        baseline = simulate(FakeService([pages[0]], 0.05, 0.05), False)
        overlap = simulate(FakeService([pages[0]], 0.05, 0.05), True)
        print(f"single-page: sequential={baseline:.3f}s overlap={overlap:.3f}s (synthetic)")


if __name__ == "__main__":
    unittest.main()
