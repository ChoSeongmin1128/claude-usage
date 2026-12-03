import Foundation
import XCTest

@testable import ClaudeUsage

final class ClaudeResetCreditDiagnosticsTests: XCTestCase {
    func testMissingAndNullResetCreditFieldsHaveDistinctClassifications() {
        XCTAssertEqual(classify(#"{}"#), .absent)
        XCTAssertEqual(classify(#"{"cedar_ember":null}"#), .null)
    }

    func testMalformedOrUnconfirmedCountsAreNeverReportedAsKnownZero() {
        for body in [
            #"[]"#,
            #"not JSON"#,
            #"{"cedar_ember":[]}"#,
            #"{"cedar_ember":{"eligible":true,"grants":[]}}"#,
            #"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":true}]}}"#,
            #"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":null}],"exhausted":[{}]}}"#,
        ] {
            XCTAssertEqual(classify(body), .unrecognized, body)
        }
    }

    func testKnownCountsReportOnlyZeroOrPositive() {
        XCTAssertEqual(
            classify(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":0}]}}"#),
            .knownZero)
        XCTAssertEqual(classify(#"{"cedar_ember":{"eligible":true,"exhausted":[{}]}}"#), .knownZero)
        XCTAssertEqual(
            classify(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":3}]}}"#),
            .knownPositive)
    }

    func testServerErrorBodiesAreNotClassifiedAsInventories() {
        for status in [nil, 400, 401, 403, 429, 500] {
            XCTAssertEqual(
                classify(#"{"cedar_ember":{"eligible":true,"exhausted":[{}]}}"#, status: status), .notEvaluated)
        }
    }

    private func classify(_ body: String, status: Int? = 200) -> ClaudeResetCreditDiagnostics.Inventory {
        ClaudeResetCreditDiagnostics.Inventory.classify(Data(body.utf8), status: status)
    }
}
