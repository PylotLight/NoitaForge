import Foundation

/// Single-owner page scheduling seam. Production uses `fetch` synchronously.
/// `prefetch` is exercised only in isolated tests: it is deliberately not
/// enabled in the importer while Steam link lifetime is unverified.
final class SteamPageScheduler<Page> {
    private let queue = DispatchQueue(label: "noitaforge.steam-page")
    private let lock = NSLock()
    private var pending: (index: Int, group: DispatchGroup)?
    private var outcome: Swift.Result<Page, Error>?

    func prefetch(_ index: Int, _ load: @escaping () throws -> Page) {
        precondition(pending == nil, "only one page may be prefetched")
        let group = DispatchGroup()
        group.enter()
        pending = (index, group)
        queue.async {
            let result = Swift.Result { try load() }
            self.lock.lock()
            self.outcome = result
            self.lock.unlock()
            group.leave()
        }
    }

    func fetch(_ index: Int, _ load: () throws -> Page) throws -> Page {
        guard let pending else { return try load() }
        precondition(pending.index == index, "pages must be consumed in order")
        pending.group.wait()
        lock.lock()
        let result = outcome!
        outcome = nil
        lock.unlock()
        self.pending = nil
        return try result.get()
    }

    /// Wait for an outstanding load before closing its transport. The
    /// caller remains responsible for cancellation of the underlying I/O.
    func drain() {
        guard let pending else { return }
        pending.group.wait()
        lock.lock()
        outcome = nil
        lock.unlock()
        self.pending = nil
    }
}

/// Page/batch orchestration shared with offline tests. A prepared batch runs
/// to completion before its next page is consumed, including on page errors.
func steamPageBatches<Page>(
    prefetch: Bool,
    load: @escaping (Int) throws -> Page,
    prepare: (Int, Page) throws -> (hasNext: Bool, run: () -> Bool)
) throws {
    let scheduler = SteamPageScheduler<Page>()
    defer { scheduler.drain() }
    var index = 0
    while true {
        let page = try scheduler.fetch(index) { try load(index) }
        let batch = try prepare(index, page)
        let next = index + 50
        if prefetch && batch.hasNext {
            scheduler.prefetch(next) { try load(next) }
        }
        if !batch.run() || !batch.hasNext { break }
        index = next
    }
}
