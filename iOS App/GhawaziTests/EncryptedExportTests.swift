// v0.10.3-alpha — Encrypted export.
// Done-when: export is password-encrypted and only decrypts with the password. Covers the pure
// `EncryptedExportCoder` (round-trip, wrong/empty password, no plaintext leakage, per-export
// randomness, tamper/version rejection) and the `BackupService` end-to-end encrypted file path.
import XCTest
import SwiftData
@testable import Ghawazi

final class EncryptedExportTests: XCTestCase {

    private let password = "correct horse battery staple"
    private let plaintext = Data(#"{"merchant":"Carrefour","amount":"OMR 1.250"}"#.utf8)

    // MARK: - Coder round-trip

    func testEncryptThenDecryptWithSamePasswordRecoversPlaintext() throws {
        let encrypted = try EncryptedExportCoder.encrypt(plaintext, password: password)
        let decrypted = try EncryptedExportCoder.decrypt(encrypted, password: password)
        XCTAssertEqual(decrypted, plaintext)
    }

    func testWrongPasswordFailsToDecrypt() throws {
        let encrypted = try EncryptedExportCoder.encrypt(plaintext, password: password)
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(encrypted, password: "wrong")) { error in
            XCTAssertEqual(error as? BackupError, .wrongPassword)
        }
    }

    func testEmptyPasswordIsRejected() {
        XCTAssertThrowsError(try EncryptedExportCoder.encrypt(plaintext, password: "")) {
            XCTAssertEqual($0 as? BackupError, .emptyPassword)
        }
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(Data("{}".utf8), password: "")) {
            XCTAssertEqual($0 as? BackupError, .emptyPassword)
        }
    }

    // MARK: - The ciphertext actually hides the data

    func testEncryptedBytesDoNotContainThePlaintext() throws {
        let encrypted = try EncryptedExportCoder.encrypt(plaintext, password: password)
        XCTAssertNil(encrypted.range(of: Data("Carrefour".utf8)), "merchant must not appear in the file")
        XCTAssertNil(encrypted.range(of: Data("1.250".utf8)), "amount must not appear in the file")
    }

    func testEncryptingTwiceProducesDifferentBytes() throws {
        // Fresh salt + nonce each time → identical input encrypts to different output.
        let a = try EncryptedExportCoder.encrypt(plaintext, password: password)
        let b = try EncryptedExportCoder.encrypt(plaintext, password: password)
        XCTAssertNotEqual(a, b)
        // …yet both still decrypt back to the same plaintext.
        XCTAssertEqual(try EncryptedExportCoder.decrypt(a, password: password), plaintext)
        XCTAssertEqual(try EncryptedExportCoder.decrypt(b, password: password), plaintext)
    }

    // MARK: - Rejecting bad input

    func testGarbageInputFailsToDecode() {
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(Data("not an envelope".utf8), password: password)) {
            XCTAssertEqual($0 as? BackupError, .decodeFailed)
        }
    }

    func testTamperedCiphertextIsRejected() throws {
        var encrypted = try EncryptedExportCoder.encrypt(plaintext, password: password)
        // Flip the last byte of the JSON's base64 `combined` payload, then re-parse: GCM must reject it.
        let envelope = try JSONDecoder().decode(EncryptedExportEnvelope.self, from: encrypted)
        var combined = [UInt8](envelope.combined)
        combined[combined.count - 1] ^= 0xFF
        let tampered = EncryptedExportEnvelope(
            formatVersion: envelope.formatVersion, kdf: envelope.kdf, iterations: envelope.iterations,
            salt: envelope.salt, combined: Data(combined)
        )
        encrypted = try JSONEncoder().encode(tampered)
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(encrypted, password: password)) {
            XCTAssertEqual($0 as? BackupError, .wrongPassword)
        }
    }

    func testNewerEnvelopeVersionIsRejected() throws {
        let future = EncryptedExportEnvelope.currentFormatVersion + 1
        let envelope = EncryptedExportEnvelope(
            formatVersion: future, kdf: "PBKDF2-HMAC-SHA256", iterations: 1,
            salt: Data(count: 16), combined: Data(count: 32)
        )
        let data = try JSONEncoder().encode(envelope)
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(data, password: password)) {
            XCTAssertEqual($0 as? BackupError, .unsupportedFormatVersion(future))
        }
    }

    // MARK: - Service end-to-end (encrypted file → fresh install)

    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    func testEncryptedExportImportReproducesDataSetWithPassword() async throws {
        // Device 1: seed and write an encrypted file.
        let (tx1, acc1) = try makeStores()
        let account = Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr)
        try await acc1.insert(account)
        let tx = Transaction(
            accountId: account.id,
            amount: Money(amountMinor: 1_250, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 1_000_000),
            merchantName: "Carrefour"
        )
        try await tx1.insert(tx)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghawazi-enc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("export.ghw")

        try await BackupService(transactions: tx1, accounts: acc1, destination: InMemoryBackupDestination())
            .exportEncrypted(to: url, password: password)

        // The on-disk file must not leak the merchant in cleartext.
        let fileBytes = try Data(contentsOf: url)
        XCTAssertNil(fileBytes.range(of: Data("Carrefour".utf8)))

        // Device 2 (clean install): import with the password reproduces the data.
        let (tx2, acc2) = try makeStores()
        try await BackupService(transactions: tx2, accounts: acc2, destination: InMemoryBackupDestination())
            .importEncryptedFile(at: url, password: password)

        let restoredAccounts = try await acc2.fetchAll(includeArchived: true)
        XCTAssertEqual(restoredAccounts.map(\.id), [account.id])
        let restored = try await tx2.fetch(id: tx.id)
        XCTAssertEqual(restored?.merchantName, "Carrefour")
        XCTAssertEqual(restored?.amount.amountMinor, 1_250)
        XCTAssertEqual(restored?.amount.currency.minorUnitScale, 3)
    }

    func testImportWithWrongPasswordThrows() async throws {
        let (tx1, acc1) = try makeStores()
        try await acc1.insert(Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr))
        let data = try await BackupService(transactions: tx1, accounts: acc1, destination: InMemoryBackupDestination())
            .exportEncryptedData(password: password)

        let (tx2, acc2) = try makeStores()
        let service = BackupService(transactions: tx2, accounts: acc2, destination: InMemoryBackupDestination())
        do {
            _ = try await service.importEncryptedData(data, password: "nope")
            XCTFail("Expected BackupError.wrongPassword")
        } catch BackupError.wrongPassword {
            // expected — and nothing was imported
            let remainingAccounts = try await acc2.fetchAll(includeArchived: true)
            XCTAssertTrue(remainingAccounts.isEmpty)
        }
    }

    // MARK: - SEC-066: header AAD binding

    func testTamperingEnvelopeHeaderBreaksDecryption() throws {
        // `kdf` does NOT feed key derivation, so pre-AAD a tampered kdf would still decrypt. With AAD (v2)
        // the header is authenticated, so any header edit must fail GCM open.
        let encrypted = try EncryptedExportCoder.encrypt(plaintext, password: password)
        let original = try JSONDecoder().decode(EncryptedExportEnvelope.self, from: encrypted)
        XCTAssertGreaterThanOrEqual(original.formatVersion, 2, "New exports must be AAD-bound v2")
        let tamperedEnvelope = EncryptedExportEnvelope(
            formatVersion: original.formatVersion,
            kdf: "PBKDF2-HMAC-SHA1",   // tampered algorithm label (does not affect key derivation)
            iterations: original.iterations,
            salt: original.salt,
            combined: original.combined
        )
        let tampered = try JSONEncoder().encode(tamperedEnvelope)
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(tampered, password: password)) { error in
            XCTAssertEqual(error as? BackupError, .wrongPassword)
        }
    }

    // MARK: - SEC-073: GCM nonce uniqueness across the key lifetime

    func testNoncesNeverRepeatAcrossEncryptions() throws {
        // The combined box is nonce(12) ‖ ciphertext ‖ tag(16). Encrypting the same plaintext under the
        // same password many times must yield a distinct nonce each time; a repeat is catastrophic for GCM.
        var nonces = Set<Data>()
        for _ in 0..<200 {
            let encrypted = try EncryptedExportCoder.encrypt(plaintext, password: password)
            let env = try JSONDecoder().decode(EncryptedExportEnvelope.self, from: encrypted)
            XCTAssertTrue(nonces.insert(Data(env.combined.prefix(12))).inserted, "GCM nonce repeated — catastrophic")
        }
    }
}

// MARK: - Test double

private actor InMemoryBackupDestination: BackupDestination {
    private var stored: Data?
    func write(_ data: Data) async throws { stored = data }
    func read() async throws -> Data? { stored }
}
