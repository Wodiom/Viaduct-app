@testable import Viaduct
import XCTest

final class LicenseSummaryTests: XCTestCase {
    func testSummarySaysWhetherViaductIsUnlimited() {
        XCTAssertEqual(LicenseSummary.text(unlimited: true, freeLeft: 2, quota: 2), "Viaduct is unlimited on this Mac.")
        XCTAssertEqual(LicenseSummary.text(unlimited: false, freeLeft: 2, quota: 2),
                       "2 of 2 free conversions left. On the free plan, Viaduct removes what you convert after 7 days.")
    }
}
