import XCTest
@testable import Viaduct

final class StoreRequestTests: XCTestCase {
    let id = "eimadpbcbfnmbkopoojfekhnkhdbieeh"

    func test_installAndRemove() {
        let install = StoreRequest(url: URL(string: "viaduct://install?id=\(id)&name=Dark%20Reader")!)
        XCTAssertEqual(install?.action, .install(name: "Dark Reader"))
        XCTAssertEqual(install?.storeId, id)
        XCTAssertEqual(StoreRequest(url: URL(string: "viaduct://remove?id=\(id)")!)?.action, .remove)
    }

    func test_safariParameterIsFine() {
        XCTAssertEqual(StoreRequest(url: URL(string: "viaduct://install?id=\(id)&browser=safari")!)?.storeId, id)
    }

    /// 1.5's Firefox add-on sent `browser=firefox`. Those aren't Viaduct's
    /// any more, and never turn into a Safari install.
    func test_anyOtherBrowserIsIgnoredNotSafari() {
        for browser in ["firefox", "Firefox", "chrome", ""] {
            XCTAssertNil(StoreRequest(url: URL(string: "viaduct://install?id=\(id)&browser=\(browser)")!), browser)
        }
        XCTAssertNil(StoreRequest(url: URL(string: "viaduct://remove?id=\(id)&browser=firefox")!))
        XCTAssertNil(StoreRequest(url: URL(string: "viaduct://install?id=\(id)&browser")!))
    }

    func test_rejectsMalformed() {
        for s in ["https://install?id=\(id)", "viaduct://open?id=\(id)", "viaduct://install",
                  "viaduct://install?id=abc", "viaduct://remove?id=../\(id)"] {
            XCTAssertNil(StoreRequest(url: URL(string: s)!), s)
        }
    }

    func test_progressPollsAnswerOnlyTheirOwnInstall() {
        let current = InstallProgressBridge.StoreInstall(storeId: id, stage: .downloading)
        XCTAssertEqual(InstallProgressBridge.answer(to: id, current: current, refused: []), .snapshot)
        XCTAssertEqual(InstallProgressBridge.answer(to: "other", current: current, refused: []), .idle)
        XCTAssertEqual(InstallProgressBridge.answer(to: "other", current: current, refused: ["other"]), .refused)
        XCTAssertEqual(InstallProgressBridge.answer(to: nil, current: nil, refused: []), .snapshot)
    }

    func test_busNamesMatchTheShippedSafariExtension() {
        XCTAssertEqual(ProgressBus.request.rawValue, "com.magicelk235.viaduct.progress.request")
        XCTAssertEqual(ProgressBus.state.rawValue, "com.magicelk235.viaduct.progress.state")
    }
}
