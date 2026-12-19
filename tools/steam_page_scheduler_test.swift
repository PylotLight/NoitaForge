import Foundation

// Offline tests for the same scheduler used by steam_sync.swift. No Steam,
// network, subprocesses, or save files. These do not test Steam URL lifetime
// or the wrapper's process-group cancellation.
@main struct SteamPageSchedulerTest {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func main() throws {
        let serial = SteamPageScheduler<Int>()
        var loads = 0
        let first = try serial.fetch(0) { loads += 1; return 7 }
        require(first == 7 && loads == 1, "sequential fallback")

        let scheduler = SteamPageScheduler<Int>()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        scheduler.prefetch(1) {
            started.signal()
            release.wait()
            return 42
        }
        require(started.wait(timeout: .now() + 2) == .success, "page worker did not start")
        // Mock six simultaneous downloads while the single page is pending.
        let gate = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        for _ in 0..<6 {
            group.enter()
            DispatchQueue.global().async { gate.wait(); group.leave() }
        }
        for _ in 0..<6 { gate.signal() }
        require(group.wait(timeout: .now() + 2) == .success, "mock downloads stuck")
        release.signal()
        let next = try scheduler.fetch(1) { fatalError("prefetched page reloaded") }
        require(next == 42, "prefetched value")
        let after = try scheduler.fetch(2) { 43 }
        require(after == 43, "subsequent page")

        enum FakeFailure: Error { case page }
        scheduler.prefetch(3) { throw FakeFailure.page }
        do {
            _ = try scheduler.fetch(3) { 0 }
            fatalError("failure lost")
        } catch FakeFailure.page {}
        let afterFailure = try scheduler.fetch(4) { 44 }
        require(afterFailure == 44, "scheduler unusable after error")

        let finishing = DispatchSemaphore(value: 0)
        scheduler.prefetch(5) { finishing.wait(); return 5 }
        DispatchQueue.global().async { finishing.signal() }
        scheduler.drain()
        let afterDrain = try scheduler.fetch(6) { 6 }
        require(afterDrain == 6, "drain did not clear pending page")

        var ordered: [Int] = []
        try steamPageBatches(prefetch: false, load: { $0 }, prepare: { index, page in
            require(index == page, "incorrect page")
            return (index < 100, { ordered.append(index); return true })
        })
        require(ordered == [0, 50, 100], "batch ordering or final page")

        var batches: [Int] = []
        do {
            try steamPageBatches(prefetch: true, load: { index in
                if index == 50 { throw FakeFailure.page }
                return index
            }, prepare: { index, _ in
                (true, { batches.append(index); return true })
            })
            fatalError("batch page failure lost")
        } catch FakeFailure.page {}
        require(batches == [0], "failure interrupted prior batch")

        let cancelLock = NSLock()
        var processed: [Int] = []
        try steamPageBatches(prefetch: true, load: { index in
            Thread.sleep(forTimeInterval: 0.01)
            return index
        }, prepare: { index, _ in
            (true, {
                cancelLock.lock(); processed.append(index); cancelLock.unlock()
                return false
            })
        })
        require(processed == [0], "cancel processed another page")

        func timed(prefetch: Bool, page: Double, download: Double, pages: Int) throws -> Double {
            let start = Date()
            try steamPageBatches(prefetch: prefetch, load: { index in
                Thread.sleep(forTimeInterval: page)
                return index
            }, prepare: { index, _ in
                (index / 50 + 1 < pages, {
                    Thread.sleep(forTimeInterval: download)
                    return true
                })
            })
            return Date().timeIntervalSince(start)
        }
        for (name, page, download, pages) in [("page-heavy", 0.08, 0.02, 4),
                                               ("download-heavy", 0.02, 0.12, 4),
                                               ("single-page", 0.05, 0.05, 1)] {
            let baseline = try timed(prefetch: false, page: page, download: download, pages: pages)
            let overlap = try timed(prefetch: true, page: page, download: download, pages: pages)
            print(String(format: "%@: baseline %.3fs, overlap %.3fs (synthetic)", name, baseline, overlap))
        }
        print("steam_page_scheduler: sequential, overlap, ordering, error and drain passed")
    }
}
