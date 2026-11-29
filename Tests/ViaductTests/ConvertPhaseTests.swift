import XCTest
@testable import Viaduct

final class ConvertPhaseTests: XCTestCase {
    func testDetectionFollowsTheCLIsLines() {
        XCTAssertEqual(ConvertPhase.detect(from: "› Extracting Dark Reader.crx …"), .extracting)
        XCTAssertEqual(ConvertPhase.detect(from: #"✓ Loaded "Dark Reader" (MV3)"#), .reading)
        XCTAssertEqual(ConvertPhase.detect(from: "Building (Release)…"), .building)
        XCTAssertEqual(ConvertPhase.detect(from: "✓ Installed → /Applications/Dark Reader.app"), .installing)
        XCTAssertNil(ConvertPhase.detect(from: "anything else"))
    }

    func testCopyNamesSafari() {
        XCTAssertEqual(ConvertPhase.installing.title, "Installing to Safari")
        XCTAssertEqual(ConvertPhase.done.subtitle, "Turn it on in Safari → Settings → Extensions")
    }
}
