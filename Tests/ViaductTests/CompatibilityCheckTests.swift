import XCTest
@testable import Viaduct

final class CompatibilityCheckTests: XCTestCase {
    func testShimmedIssuesNeverBlock() {
        let report = #"{"issues":[{"severity":"error","category":"api","message":"chrome.offscreen is missing","autoFixed":false,"shimmed":true}]}"#
        XCTAssertNil(CompatibilityCheck.verdict(fromReport: Data(report.utf8)))
    }

    func testAVerdictNamesSafari() throws {
        let report = #"{"issues":[{"severity":"error","category":"manifest","message":"background.js is missing","autoFixed":false}]}"#
        let verdict = try XCTUnwrap(CompatibilityCheck.verdict(fromReport: Data(report.utf8)))
        XCTAssertEqual(verdict.title, "This extension won't work in Safari")
        XCTAssertEqual(verdict.details, ["background.js is missing"])
    }

    func testHostAppWarningsIgnoreProxy() {
        let report = #"{"issues":[],"hostAppFeatures":["nativeMessaging","downloads","proxy"]}"#
        XCTAssertEqual(CompatibilityCheck.hostAppWarnings(fromReport: Data(report.utf8)),
                       ["nativeMessaging", "downloads"])
    }

    func testOldReportWithoutFieldWarnsNothing() {
        let report = #"{"issues":[]}"#
        XCTAssertEqual(CompatibilityCheck.hostAppWarnings(fromReport: Data(report.utf8)), [])
    }

    func testTheCheckNamesNoBrowser() {
        XCTAssertEqual(CompatibilityCheck.arguments(path: "/x.crx"), ["/x.crx", "--analyze", "--json"])
    }
}
