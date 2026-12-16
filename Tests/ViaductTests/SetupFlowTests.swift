import XCTest
@testable import Viaduct

@MainActor
final class SetupFlowTests: XCTestCase {
    func testNoXcodeDropsAccountAndDevices() {
        XCTAssertEqual(SetupFlow.steps(hasBrowsers: true, licensed: true, noXcode: true),
                       [.xcode, .diskAccess, .storeButton, .license])
        XCTAssertEqual(SetupFlow.steps(hasBrowsers: true, licensed: true, noXcode: false),
                       [.xcode, .appleAccount, .diskAccess, .storeButton, .license, .devices])
    }

    func testXcodeStepDoneWhenUserChoseNoXcode() {
        XCTAssertTrue(SetupFlow.isXcodeDone(status: .notInstalled, noXcodeChosen: true))
        XCTAssertFalse(SetupFlow.isXcodeDone(status: .notInstalled, noXcodeChosen: false))
        XCTAssertFalse(SetupFlow.isXcodeDone(status: nil, noXcodeChosen: false))
        XCTAssertTrue(SetupFlow.isXcodeDone(status: .ready, noXcodeChosen: false))
    }
}
