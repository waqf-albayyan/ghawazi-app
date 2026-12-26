// The contract every bank template/parser conforms to, so the engine can treat them uniformly.
import Foundation

/// Top-level parsing contract consumed by `IngestionService` and the review pipeline.
///
/// `ParsingEngine` (v0.2.2) is the concrete implementation; individual bank templates
/// (`BankTemplate`, v0.2.0) are an internal detail of the engine — callers never touch them.
///
/// Returns `nil` for messages that are not recognized as financial notifications (e.g. OTP
/// codes, promotional SMS). Returning nil is not an error; it means "not my message".
/// Throwing is reserved for unrecoverable internal faults (e.g. a malformed regex pattern).
public protocol MessageParser: Sendable {
    func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult?
}
