import Foundation
import XCTest

@testable import ClaudeUsage

final class ClaudeResetCreditDiagnosticsTests: XCTestCase {
    func testMissingAndNullResetCreditFieldsHaveDistinctClassifications() {
        XCTAssertEqual(classify(#"{}"#), .absent)
        XCTAssertEqual(classify(#"{"cedar_ember":null}"#), .null)
    }

    func testIneligibleResponseDistinguishesUnsupportedSurfaceWithoutLoggingReason() {
        XCTAssertEqual(
            classify(#"{"cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[]}}"#),
            .unavailable(.unsupportedSurface))
        XCTAssertEqual(
            classify(#"{"cedar_ember":{"eligible":false,"ineligible_reason":"arbitrary-server-value"}}"#).code,
            "explicitlyIneligible")
    }

    func testUnconfirmedInventoryReportsFixedClassification() {
        let cases: [(String, ClaudeResetCreditDiagnostics.Inventory)] = [
            (#"[]"#, .invalidResponse),
            ("not JSON", .invalidResponse),
            (#"{"cedar_ember":[]}"#, .malformedBlock),
            (#"{"cedar_ember":{"eligible":null,"grants":[]}}"#, .unavailable(.invalidEligibility)),
            (#"{"cedar_ember":{"eligible":true,"grants":null}}"#, .unavailable(.missingInventory)),
            (#"{"cedar_ember":{"eligible":true,"grants":[]}}"#, .unavailable(.emptyInventory)),
            (#"{"cedar_ember":{"eligible":true,"grants":{},"exhausted":[{}]}}"#, .unavailable(.malformedInventory)),
            (#"{"cedar_ember":{"eligible":true,"exhausted":[null]}}"#, .unavailable(.malformedInventory)),
            (#"{"cedar_ember":{"eligible":true,"grants":[{"resets_left":1}]}}"#, .unavailable(.malformedGrant)),
            (
                #"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":true}]}}"#,
                .unavailable(.invalidGrantCount)
            ),
            (
                #"{"cedar_ember":{"eligible":true,"grants":[{"id":"fixture","resets_left":null}],"exhausted":[{}]}}"#,
                .unavailable(.invalidGrantCount)
            ),
        ]
        for (body, expected) in cases {
            XCTAssertEqual(classify(body), expected, body)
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
