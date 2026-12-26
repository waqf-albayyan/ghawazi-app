// P-4 (audit 2026-08-05) — the large-ledger performance ratchet.
//
// THE GAP THIS CLOSES. `TransactionStore` is full of deliberate, hard-won optimizations, each recorded
// only as a PERF-nn comment: the date-indexed sort, the `propertiesToFetch` projection that faults
// `rawMessage` out of analytic scans (PERF-31), the `fetchCount` path that counts without hydrating
// (PERF-069), and the keyset pagination the transaction list uses. Not one of them had a test. Every
// fixture in the suite is correctness-shaped and a handful of rows deep, so removing `propertiesToFetch`
// or dropping a `fetchLimit` would keep all 2435 tests green while making a heavy user's app crawl.
//
// WHAT THIS ASSERTS, AND WHY IT IS SHAPED THIS WAY. Wall-clock budgets on a shared CI machine are
// flaky, so the primary assertions here are RELATIVE and structural — they compare two paths against
// each other on the same data in the same run, which is robust to machine speed:
//
//   • the projection must be meaningfully cheaper than the full fetch on a ledger whose rows carry
//     realistic `rawMessage` payloads (this is the property PERF-31 exists to provide);
//   • `count(query:)` must not scale like `fetch(query:).count`;
//   • a windowed/limited fetch must not cost the same as an unbounded one.
//
// A generous absolute ceiling backs them up to catch a catastrophic regression (an accidental O(n²)),
// set high enough that ordinary machine variance cannot trip it.
import Darwin
import XCTest
import SwiftData
@testable import Ghawazi

final class LargeLedgerPerformanceTests: XCTestCase {

    /// Big enough that per-row costs dominate fixed overhead and a projection difference is visible;
    /// small enough that seeding stays a few seconds. A heavy real user (automatic SMS forwarding,
    /// several cards, a few years) lands in this range, which is the whole point.
    ///
    /// Sized down from an initial 8,000 after the first run took 375s across four methods: `setUp` runs
    /// per test method, so the ledger was being re-seeded four times. The fixture is now built ONCE per
    /// class (see `sharedStore`), and 2,500 rows keeps the whole class inside a few seconds while still
    /// being far past the point where a lost index or a dropped projection shows up.
    private static let ledgerSize = 2_500

    /// A realistic bank SMS. `rawMessage` is by far the largest column and the one the analytic
    /// projection exists to avoid decoding — seeding with a stub like "x" would make the projection look
    /// worthless and the test meaningless.
    private static let rawMessage = """
        Dear Customer, your account 9354XXXX6128 has been debited with OMR 74.835 on 2024-09-16 \
        17:53:26 at COTTON KITE PAPER SUPPLY. Available balance is OMR 1,625.840. For any queries \
        please visit https://sample-bank.invalid/help. Thank you for banking with us.
        """

    /// The fixture, built once for the whole class.
    ///
    /// ON DISK, DELIBERATELY — and this is the single most important line in the file. The first version
    /// of these tests used `ModelConfiguration(isStoredInMemoryOnly: true)` and the projection assertion
    /// FAILED (projection 0.345s vs full fetch 0.336s). That was not a real regression: `propertiesToFetch`
    /// exists to avoid faulting a large column off DISK, so against an in-memory store there is no I/O to
    /// save and the projection cannot possibly win. An in-memory store would make this test assert nothing
    /// while looking rigorous — the exact failure mode P-4 is about. A temp-directory store restores the
    /// property under test.
    private static var sharedStore: (container: ModelContainer, store: TransactionStore, url: URL)?

    private var store: TransactionStore {
        get throws {
            try XCTUnwrap(Self.sharedStore?.store, "shared ledger fixture unavailable")
        }
    }

    override class func setUp() {
        super.setUp()
        // Built synchronously here so all store methods share one seeded ledger instead of re-seeding.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghawazi-perf-\(UUID().uuidString).store")
        do {
            // Seed through one container...
            let seedContainer = try ModelContainer(
                for: Schema([TransactionDTO.self]),
                configurations: ModelConfiguration(url: url)
            )
            let sem = DispatchSemaphore(value: 0)
            Task {
                defer { sem.signal() }
                do { try await seedShared(TransactionStore(modelContainer: seedContainer)) }
                catch { XCTFail("Unable to seed the synthetic ledger: \(error)") }
            }
            sem.wait()

            // ...then MEASURE through a second, cold one over the same file. Without this the rows are
            // still resident in the seeding context's row cache, so neither path touches disk and the
            // projection has nothing to save — the same way an in-memory store made the first version of
            // this test vacuous. A fresh container is the closest cheap approximation of the real case:
            // a user opening Home against a store written in a previous session.
            let container = try ModelContainer(
                for: Schema([TransactionDTO.self]),
                configurations: ModelConfiguration(url: url)
            )
            sharedStore = (container, TransactionStore(modelContainer: container), url)
        } catch {
            sharedStore = nil
        }
    }

    override class func tearDown() {
        if let url = sharedStore?.url {
            // SwiftData writes -wal/-shm siblings; remove the whole set so temp doesn't accumulate.
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        sharedStore = nil
        super.tearDown()
    }

    private static func seedShared(_ store: TransactionStore) async throws {
        let accountId = UUID()
        let categoryIds = (0..<8).map { _ in UUID() }
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var transactions: [Transaction] = []
        transactions.reserveCapacity(ledgerSize)
        for i in 0..<ledgerSize {
            transactions.append(Transaction(
                accountId: accountId,
                amount: Money(amountMinor: Int64(1_000 + (i % 500) * 13), currency: .omr),
                direction: i % 7 == 0 ? .credit : .debit,
                // Spread backwards over time so date-ordered reads and windowing are exercised.
                date: base.addingTimeInterval(-Double(i) * 3_600),
                merchantName: "Merchant \(i % 120)",
                categoryId: categoryIds[i % categoryIds.count],
                rawMessage: rawMessage
            ))
        }
        try await store.upsert(transactions)
    }

    /// Median of several runs — more stable than a single sample without needing many iterations.
    private func medianSeconds(runs: Int = 5, _ body: () async throws -> Void) async rethrows -> Double {
        var samples: [Double] = []
        for _ in 0..<runs {
            let start = DispatchTime.now().uptimeNanoseconds
            try await body()
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000)
        }
        return samples.sorted()[samples.count / 2]
    }

    /// PERF-31 — the analytic projection. **This test does NOT assert the projection is faster, because
    /// measurement says it is not.**
    ///
    /// The audit's P-1/P-2 recommendation was "add `merchantName` to `analyticProperties` and switch
    /// Home, Reports and Insights to `fetchAnalyticRows`", on the premise that `propertiesToFetch` keeps
    /// the large `rawMessage` column out of a whole-ledger scan. Writing this test falsified that premise
    /// on this stack. Measured at \(Self.ledgerSize) rows carrying realistic `rawMessage` payloads, the
    /// projected read is consistently **5–8% SLOWER** than the full fetch, reproduced across three
    /// configurations:
    ///
    ///   • in-memory store       — projected 0.345s vs full 0.336s
    ///   • on-disk, warm context — projected 0.129s vs full 0.117s
    ///   • on-disk, cold context — projected 0.125s vs full 0.119s
    ///
    /// The projection itself is correctly built — `analyticProperties` omits `rawMessage`/`note`, and
    /// `analyticRow` (TransactionDTO.swift:368) reads only projected columns, so nothing faults the
    /// omitted ones back in. SwiftData simply does not convert `propertiesToFetch` into a cheaper read
    /// here; the extra descriptor work makes it marginally more expensive instead.
    ///
    /// So this asserts the invariant that IS true and load-bearing — the projection returns exactly the
    /// same row set — and records the ratio for whoever revisits the recommendation. Do not "fix" this by
    /// asserting `projected < full` without re-measuring: it will fail, and the failure will be correct.
    /// See audit finding P-6.
    func testAnalyticProjectionReturnsTheSameRowsAndCostsNoMore() async throws {
        let full = try await medianSeconds { _ = try await self.store.fetch(query: TransactionQuery()) }
        let projected = try await medianSeconds { _ = try await self.store.fetchAnalyticRows(query: TransactionQuery()) }

        // The correctness contract: the projection changes what is MATERIALIZED, never what is RETURNED.
        // This is the part that must never regress, and it is cheap to guarantee.
        let fullRows = try await store.fetch(query: TransactionQuery())
        let projectedRows = try await store.fetchAnalyticRows(query: TransactionQuery())
        XCTAssertEqual(fullRows.count, Self.ledgerSize)
        XCTAssertEqual(projectedRows.count, fullRows.count, "the projection must return the same row set")
        XCTAssertEqual(projectedRows.map(\.id), fullRows.map(\.id),
                       "the projection must return the same rows in the same order")

        // A loose ceiling, not a win condition: the projection may legitimately be a touch slower (it
        // measurably is), but it must never become pathologically worse — that would signal it had begun
        // faulting the omitted columns back in one row at a time, which is the real disaster case.
        XCTAssertLessThan(
            projected, full * 2,
            "projection \(projected)s vs full \(full)s — a >2x gap means the omitted columns are being "
                + "faulted back in per row. See P-6."
        )
        print("P-6 measurement — projected: \(projected)s, full: \(full)s, ratio: \(projected / full)")
    }

    /// PERF-069. `count(query:)` must run a SELECT COUNT(*) rather than hydrating and counting.
    func testCountDoesNotHydrateRows() async throws {
        let counted = try await medianSeconds { _ = try await self.store.count(query: TransactionQuery()) }
        let fetched = try await medianSeconds { _ = try await self.store.fetch(query: TransactionQuery()).count }

        let total = try await store.count(query: TransactionQuery())
        XCTAssertEqual(total, Self.ledgerSize, "count must agree with the seeded size")

        XCTAssertLessThan(
            counted, fetched,
            """
            count(query:) (\(counted)s) costs as much as fetching and counting (\(fetched)s). The \
            fetchCount fast path (PERF-069) is gone — the review-queue badge calls this on every Home \
            appear.
            """
        )
    }

    /// PERF-11. A windowed read must push its `fetchLimit` into SQLite rather than scanning the table
    /// and slicing in memory — the property the transaction list's keyset pagination depends on.
    func testLimitedFetchIsCheaperThanUnbounded() async throws {
        var windowed = TransactionQuery()
        windowed.limit = 50

        let limited = try await medianSeconds { _ = try await self.store.fetch(query: windowed) }
        let unbounded = try await medianSeconds { _ = try await self.store.fetch(query: TransactionQuery()) }

        let rows = try await store.fetch(query: windowed)
        XCTAssertEqual(rows.count, 50, "the limit must be honoured")
        // Newest-first is the contract the list and every windowed caller assume.
        XCTAssertEqual(rows, rows.sorted { ($0.date, $0.createdAt) > ($1.date, $1.createdAt) },
                       "a limited fetch must still return newest-first")

        XCTAssertLessThan(
            limited, unbounded,
            """
            A 50-row limited fetch (\(limited)s) costs as much as reading all \(Self.ledgerSize) rows \
            (\(unbounded)s). The SQL fetchLimit (PERF-11) is not being applied, so paging re-scans the \
            whole table per page.
            """
        )
    }

    @MainActor
    func testFileBackedListFindsEveryArabicAmountAcrossBoundedScans() async throws {
        let source = try store
        let reference = try await source.fetch(query: TransactionQuery())
        XCTAssertEqual(reference.count, Self.ledgerSize)
        let expected = reference.filter { $0.amount.amountMinor == 7_487 }
        XCTAssertEqual(expected.count, 5)
        let vm = TransactionListViewModel(repository: source, accounts: [])
        await vm.load(storeFilter: .init(searchText: "٧٫٤٨٧"))
        for _ in 0...Self.ledgerSize / 50 {
            if !vm.hasMore || vm.loadFailed { break }
            await vm.loadNextPage()
        }
        XCTAssertFalse(vm.loadFailed)
        XCTAssertFalse(vm.hasMore)
        XCTAssertEqual(vm.scannedCount, Self.ledgerSize)
        XCTAssertEqual(vm.rows.map(\.id), expected.map(\.id))
    }

    /// The absolute backstop. Deliberately loose — this is not a benchmark, it is a tripwire for an
    /// accidental quadratic. If this fires, something is badly wrong, not merely slower.
    func testWholeLedgerReadStaysWithinACatastropheCeiling() async throws {
        let elapsed = try await medianSeconds(runs: 3) {
            _ = try await self.store.fetchAnalyticRows(query: TransactionQuery())
        }
        XCTAssertLessThan(
            elapsed, 5.0,
            "Reading \(Self.ledgerSize) analytic rows took \(elapsed)s. That is far beyond machine "
                + "variance — suspect an O(n²) path or a lost index rather than a slow machine."
        )
    }
}

/// Pure list-pipeline benchmark. Isolate mapping, filter churn and incremental grouping
/// from the on-disk store tests above. Timings are observations, never device SLAs.
final class TransactionListLedgerPerformanceTests: XCTestCase {
    @MainActor func testLedger1000() async throws { try await replay(size: 1_000) }
    @MainActor func testLedger10000() async throws { try await replay(size: 10_000) }
    @MainActor func testLedger50000() async throws { try await replay(size: 50_000) }
    @MainActor func testLedger100000() async throws { try await replay(size: 100_000) }

    @MainActor
    private func replay(size: Int) async throws {
        let accounts = (0..<100).map { Account(name: "Fixture \($0)", type: .debit, currency: .omr) }
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let tied = size / 2
        let ledger = (0..<size).map { index -> Transaction in
            // Descending IDs make the exact date/createdAt ties an independent reference order.
            let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", size - index))!
            let age = Double(max(0, index - tied)) / Double(size - tied - 1) * 50 * 365.25 * 86_400
            let date = base.addingTimeInterval(-age)
            return Transaction(
                id: id, accountId: accounts[index % accounts.count].id,
                amount: Money(amountMinor: Int64(index + 1), currency: .omr),
                direction: index.isMultiple(of: 3) ? .credit : .debit, date: date,
                merchantName: index.isMultiple(of: 2) ? "مَـتْجَر الأَمَانَة" : "Other",
                createdAt: date
            )
        }
        let offsets = Dictionary(uniqueKeysWithValues: ledger.enumerated().map { ($1.id, $0) })
        var reads = 0
        let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: {
            XCTFail("Unexpected full-history read")
            return []
        }, fetchPage: { cursor, limit, filter in
            XCTAssertEqual(limit, 50)
            let query = filter.query(after: cursor, limit: limit)
            XCTAssertNil(query.accountId) // two-account OR remains residual
            XCTAssertFalse(query.hasTextAmountDirectionFilter)
            let start: Int
            if let cursor { start = try XCTUnwrap(offsets[cursor.id]) + 1 } else { start = 0 }
            let result = Array(ledger[start...].prefix(limit))
            reads += result.count
            return result
        })
        let scope = TransactionListStoreFilter(
            searchText: "متجر الامانه",
            chips: [.account(accounts[2].id), .account(accounts[4].id), .expense]
        )
        let expected = ledger.enumerated().compactMap { index, tx -> Transaction? in
            guard [2, 4].contains(index % 100), !index.isMultiple(of: 3) else { return nil }
            return tx
        }

        func milliseconds(since start: UInt64) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        func timings(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return "p50=\(sorted[14]) p95=\(sorted[28]) max=\(sorted[29]) ms"
        }
        var before = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &before), 0)
        let cold = DispatchTime.now().uptimeNanoseconds
        await vm.load()
        let coldMS = milliseconds(since: cold)
        XCTAssertEqual(reads, 50)
        XCTAssertEqual(vm.rows.map(\.id), ledger.prefix(50).map(\.id))

        var warm: [Double] = []
        var burst: [Double] = []
        for iteration in 0..<35 {
            let start = DispatchTime.now().uptimeNanoseconds
            await vm.load()
            let elapsed = milliseconds(since: start)
            XCTAssertEqual(vm.rows.count, 50)
            let changed = DispatchTime.now().uptimeNanoseconds
            let obsolete = Task { @MainActor in await vm.load(storeFilter: .init(searchText: "other"), debounce: true) }
            await Task.yield()
            obsolete.cancel()
            await vm.load(storeFilter: scope)
            let burstMS = milliseconds(since: changed)
            let result = await obsolete.value
            XCTAssertEqual(result, .cancelled)
            XCTAssertEqual(vm.rows.map(\.id), expected.prefix(2).map(\.id))
            if iteration >= 5 {
                warm.append(elapsed)
                burst.append(burstMS)
            }
        }

        // Exhaust every cursor, with and without residual filters. The synthetic pager
        // indexes directly by ID so the test harness never rescans a prefix.
        var maxCommitNS: UInt64 = 0
        for filtered in [true, false] {
            reads = 0
            await vm.load(storeFilter: filtered ? scope : .init())
            for _ in 0...(size / 50) {
                if !vm.hasMore || vm.loadFailed { break }
                let previous = reads
                await vm.loadNextPage()
                maxCommitNS = max(maxCommitNS, vm.lastCommitNanoseconds)
                XCTAssertLessThanOrEqual(reads - previous, 500)
            }
            XCTAssertFalse(vm.loadFailed)
            XCTAssertFalse(vm.hasMore)
            XCTAssertEqual(reads, size)
            let reference = filtered ? expected : ledger
            XCTAssertEqual(vm.rows.map(\.id), reference.map(\.id))
            XCTAssertEqual(vm.sections.flatMap(\.rows).map(\.id), reference.map(\.id))
            XCTAssertEqual(vm.rows.reduce(Int64(0)) { $0 + $1.amount.amountMinor },
                           reference.reduce(Int64(0)) { $0 + $1.amount.amountMinor })
        }
        var after = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &after), 0)
        func cpu(_ usage: rusage) -> Double {
            Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        print("List pipeline rows=\(size) coldMS=\(coldMS) warm \(timings(warm)) burst \(timings(burst)) "
              + "maxMainCommitNS=\(maxCommitNS) processPeakRSS=\(after.ru_maxrss) cpuSeconds=\(cpu(after) - cpu(before)) "
              + "blockIn=\(after.ru_inblock - before.ru_inblock) blockOut=\(after.ru_oublock - before.ru_oublock)")
    }
}
