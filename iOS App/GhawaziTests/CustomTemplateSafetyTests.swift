// SEC-334/335 — user-authored regex must be bounded: catastrophic nested-quantifier shapes and
// over-long patterns are rejected before they can run on the parsing hot path.
import XCTest
@testable import Ghawazi

@MainActor
final class CustomTemplateSafetyTests: XCTestCase {

    func testLegitLearnedPatternIsSafe() {
        XCTAssertTrue(CustomTemplate.isPatternSafe(#"debited\D{0,10}?([\d,]+\.\d{1,3})"#))
        XCTAssertTrue(CustomTemplate.isPatternSafe(#"([\d,]+\.\d{1,3})"#))
        XCTAssertTrue(CustomTemplate.isPatternSafe(nil))   // absent optional pattern
    }

    func testCatastrophicNestedQuantifierRejected() {
        XCTAssertFalse(CustomTemplate.isPatternSafe(#"(a+)+"#))
        XCTAssertFalse(CustomTemplate.isPatternSafe(#"(\d*)*"#))
        XCTAssertFalse(CustomTemplate.isPatternSafe(#"(x+)*y"#))
    }

    func testOverlongPatternRejected() {
        let long = String(repeating: "a", count: CustomTemplate.maxPatternLength + 1)
        XCTAssertFalse(CustomTemplate.isPatternSafe(long))
    }

    func testStoreRefusesToPersistUnsafeTemplate() {
        let defaults = UserDefaults(suiteName: "ct-safety-\(UUID().uuidString)")!
        let store = CustomTemplateStore(defaults: defaults)
        store.add(CustomTemplate(name: "evil", amountPattern: #"(a+)+"#))
        XCTAssertTrue(store.templates.isEmpty, "An unsafe pattern must never be persisted")
        store.add(CustomTemplate(name: "ok", amountPattern: #"([\d,]+\.\d{1,3})"#))
        XCTAssertEqual(store.templates.count, 1)
    }
}
