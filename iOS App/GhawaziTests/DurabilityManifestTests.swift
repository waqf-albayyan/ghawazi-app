// DATA-001 — the durability manifest is the closed inventory for canonical user-authored finance data.
import XCTest
@testable import Ghawazi

final class DurabilityManifestTests: XCTestCase {

    private let fixedDate = Date(timeIntervalSinceReferenceDate: 123_456)

    func testManifestPinsExactCanonicalDomainInventoryAndVersions() throws {
        XCTAssertEqual(
            DurabilityDomainID.allCases,
            [
                .accounts, .transactions,
                .islamicFinance, .nisabSettings, .goals, .recurringItems,
                .liabilities, .sharing, .recurringEnvelopes, .manualAssets,
                .budgets, .salary,
            ]
        )
        XCTAssertEqual(Set(DurabilityDomainID.allCases.map(\.rawValue)).count, 12)

        let registry = try makeRegistry()
        XCTAssertEqual(registry.descriptors.map(\.id), DurabilityDomainID.allCases)
        XCTAssertEqual(registry.descriptors.map(\.schemaVersion), Array(repeating: 1, count: 12))
    }

    func testRegistryRejectsMissingAndDuplicateAdapters() throws {
        let complete = makeAdapters()

        XCTAssertThrowsError(try DurabilityDomainRegistry(adapters: Array(complete.dropLast()))) { error in
            XCTAssertEqual(error as? DurabilityArchiveError, .missingAdapter(.salary))
        }

        XCTAssertThrowsError(try DurabilityDomainRegistry(adapters: complete + [complete[0]])) { error in
            XCTAssertEqual(error as? DurabilityArchiveError, .duplicateAdapter(.accounts))
        }
    }

    func testPurposePoliciesPinExactRequiredAndAllowedSets() {
        let complete = Set(DurabilityDomainID.allCases)
        let scoped: Set<DurabilityDomainID> = [.accounts, .transactions]

        XCTAssertEqual(DurabilityArchive.requiredDomains(for: .recoverySnapshot), complete)
        XCTAssertEqual(DurabilityArchive.allowedDomains(for: .recoverySnapshot), complete)
        XCTAssertEqual(DurabilityArchive.requiredDomains(for: .completePortableArchive), complete)
        XCTAssertEqual(DurabilityArchive.allowedDomains(for: .completePortableArchive), complete)
        XCTAssertEqual(DurabilityArchive.requiredDomains(for: .scopedTransactionExport), scoped)
        XCTAssertEqual(DurabilityArchive.allowedDomains(for: .scopedTransactionExport), scoped)
    }

    func testExportUsesDeterministicManifestOrderAndPayloads() async throws {
        let registry = try makeRegistry()
        let first = try await registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
        let second = try await registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)

        XCTAssertEqual(first.sections.map(\.id), DurabilityDomainID.allCases)
        XCTAssertEqual(first, second)
        XCTAssertEqual(try DurabilityArchiveCoder.encode(first), try DurabilityArchiveCoder.encode(second))
        XCTAssertTrue(first.sections.allSatisfy { !$0.sha256.isEmpty })
        XCTAssertTrue(first.sections.allSatisfy { $0.recordCount == 1 })
    }

    func testCompleteAndRecoveryRejectMissingRequiredSectionBeforeWrites() async throws {
        for purpose in [DurabilityArchivePurpose.recoverySnapshot, .completePortableArchive] {
            let registry = try makeRegistry()
            let valid = try await registry.makeArchive(purpose: purpose, createdAt: fixedDate)
            let incomplete = DurabilityArchive(
                formatVersion: valid.formatVersion,
                createdAt: valid.createdAt,
                purpose: purpose,
                sections: Array(valid.sections.dropLast())
            )

            await assertValidationFailure(incomplete, registry: registry, equals: .missingRequiredSection(.salary))
        }
    }

    func testScopedPurposeRejectsMissingOrIncompatibleSectionBeforeWrites() async throws {
        let registry = try makeRegistry()
        let valid = try await registry.makeArchive(purpose: .scopedTransactionExport, createdAt: fixedDate)
        let missingTransactions = DurabilityArchive(
            formatVersion: valid.formatVersion,
            createdAt: valid.createdAt,
            purpose: valid.purpose,
            sections: valid.sections.filter { $0.id != .transactions }
        )
        await assertValidationFailure(
            missingTransactions, registry: registry, equals: .missingRequiredSection(.transactions)
        )

        let complete = try await registry.makeArchive(
            purpose: .completePortableArchive,
            createdAt: fixedDate
        )
        let salary = try XCTUnwrap(complete.sections.first { $0.id == .salary })
        let incompatible = DurabilityArchive(
            formatVersion: valid.formatVersion,
            createdAt: valid.createdAt,
            purpose: valid.purpose,
            sections: valid.sections + [salary]
        )
        await assertValidationFailure(
            incompatible, registry: registry, equals: .purposeIncompatibleSection(.salary, .scopedTransactionExport)
        )
    }

    func testDuplicateSectionRejectsBeforeWrites() async throws {
        let registry = try makeRegistry()
        let valid = try await registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
        let duplicate = DurabilityArchive(
            formatVersion: valid.formatVersion,
            createdAt: valid.createdAt,
            purpose: valid.purpose,
            sections: valid.sections + [valid.sections[0]]
        )
        await assertValidationFailure(duplicate, registry: registry, equals: .duplicateSection(.accounts))
    }

    func testUnknownDomainIDRejectsBeforeWrites() async throws {
        let registry = try makeRegistry()
        let valid = try await registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
        let encoded = try DurabilityArchiveCoder.encode(valid)
        let source = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        let unknown = Data(source.replacingOccurrences(of: "\"accounts\"", with: "\"unknown-ledger\"").utf8)

        do {
            _ = try await registry.validateArchive(unknown)
            XCTFail("Expected an unknown domain id to fail")
        } catch let error as DurabilityArchiveError {
            XCTAssertEqual(error, .unknownDomainID("unknown-ledger"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testNewerArchiveAndSectionVersionsRejectBeforeWrites() async throws {
        let registry = try makeRegistry()
        let valid = try await registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
        let newerArchive = DurabilityArchive(
            formatVersion: DurabilityArchive.currentFormatVersion + 1,
            createdAt: valid.createdAt,
            purpose: valid.purpose,
            sections: valid.sections
        )
        await assertValidationFailure(
            newerArchive,
            registry: registry,
            equals: .unsupportedArchiveVersion(DurabilityArchive.currentFormatVersion + 1)
        )

        var sections = valid.sections
        let original = sections[0]
        sections[0] = DurabilitySection(
            id: original.id,
            schemaVersion: original.schemaVersion + 1,
            payload: original.payload,
            recordCount: original.recordCount
        )
        let newerSection = DurabilityArchive(
            formatVersion: valid.formatVersion,
            createdAt: valid.createdAt,
            purpose: valid.purpose,
            sections: sections
        )
        await assertValidationFailure(
            newerSection, registry: registry, equals: .unsupportedSectionVersion(.accounts, 2)
        )
    }

    func testCorruptHashAndRecordCountRejectBeforeWrites() async throws {
        let registry = try makeRegistry()
        let valid = try await registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
        let original = valid.sections[0]

        var hashSections = valid.sections
        hashSections[0] = DurabilitySection(
            id: original.id,
            schemaVersion: original.schemaVersion,
            payload: Data("tampered".utf8),
            recordCount: original.recordCount,
            sha256: original.sha256
        )
        await assertValidationFailure(
            DurabilityArchive(
                formatVersion: valid.formatVersion,
                createdAt: valid.createdAt,
                purpose: valid.purpose,
                sections: hashSections
            ),
            registry: registry,
            equals: .checksumMismatch(.accounts)
        )

        var countSections = valid.sections
        countSections[0] = DurabilitySection(
            id: original.id,
            schemaVersion: original.schemaVersion,
            payload: original.payload,
            recordCount: original.recordCount + 1
        )
        await assertValidationFailure(
            DurabilityArchive(
                formatVersion: valid.formatVersion,
                createdAt: valid.createdAt,
                purpose: valid.purpose,
                sections: countSections
            ),
            registry: registry,
            equals: .recordCountMismatch(.accounts)
        )
    }

    // MARK: - Helpers

    private func makeRegistry() throws -> DurabilityDomainRegistry {
        try DurabilityDomainRegistry(adapters: makeAdapters())
    }

    private func makeAdapters() -> [any DurabilityDomainAdapter] {
        DurabilityDomainID.allCases.map { StubAdapter(id: $0) }
    }

    private func assertValidationFailure(
        _ archive: DurabilityArchive,
        registry: DurabilityDomainRegistry,
        equals expected: DurabilityArchiveError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await registry.validateArchive(try DurabilityArchiveCoder.encode(archive))
            XCTFail("Expected validation failure", file: file, line: line)
        } catch let error as DurabilityArchiveError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }
}

private struct StubAdapter: DurabilityDomainAdapter {
    let descriptor: DurabilityDomainDescriptor
    private let payload: Data

    init(id: DurabilityDomainID) {
        descriptor = DurabilityDomainDescriptor(id: id, schemaVersion: 1)
        // Registry validation also checks relationships across the typed account, transaction, Islamic,
        // goal, recurring, liability and sharing payloads. Keep these manifest-only stubs decodable as
        // their real domain types; their no-op validator deliberately owns the synthetic record count.
        switch id {
        case .accounts:
            payload = try! DurabilityPayloadCoder.encode([Account](), recordCount: 1)
        case .transactions:
            payload = try! DurabilityPayloadCoder.encode([Transaction](), recordCount: 1)
        case .islamicFinance:
            payload = try! DurabilityPayloadCoder.encode(
                IslamicFinanceDurabilityValue(
                    metalHoldings: [], metalPrices: [], sadaqah: [], envelopes: [], goldGoals: [], hawlStart: nil
                ),
                recordCount: 1
            )
        case .goals:
            payload = try! DurabilityPayloadCoder.encode([Goal](), recordCount: 1)
        case .recurringItems:
            payload = try! DurabilityPayloadCoder.encode([RecurringItem](), recordCount: 1)
        case .liabilities:
            payload = try! DurabilityPayloadCoder.encode([Liability](), recordCount: 1)
        case .sharing:
            payload = try! DurabilityPayloadCoder.encode(
                SharingDurabilityValue(
                    splits: [], subAccounts: [], jointGoals: [], households: [], householdEntries: []
                ),
                recordCount: 1
            )
        default:
            payload = Data("{\"recordCount\":1,\"value\":[\"\(id.rawValue)\"]}".utf8)
        }
    }

    func exportPayload() async throws -> Data { payload }
    func validateImport(_ payload: Data) async throws {}
    func replaceAll(with payload: Data) async throws {}
}
