import CoreGraphics
import XCTest
@testable import Viaduct

final class InputHoldTests: XCTestCase {
    /// Stands in for the session event tap. `stop()` can come from the cap's
    /// own queue, so its state sits behind a lock.
    final class FakeTap: EventTapping {
        private let lock = NSLock()
        private var _dropping: ((CGEvent) -> Bool)?
        private var _stops = 0
        let canStart: Bool
        var onStop: (() -> Void)?

        init(canStart: Bool = true) { self.canStart = canStart }

        var dropping: ((CGEvent) -> Bool)? { lock.withLock { _dropping } }
        var stops: Int { lock.withLock { _stops } }

        func start(dropping: @escaping (CGEvent) -> Bool) -> Bool {
            guard canStart else { return false }
            lock.withLock { _dropping = dropping }
            return true
        }

        func stop() {
            lock.withLock {
                _dropping = nil
                _stops += 1
            }
            onStop?()
        }
    }

    final class FakeCursor: CursorControl {
        private let lock = NSLock()
        private var _location: CGPoint?
        private var _warps: [CGPoint] = []

        init(at location: CGPoint?) { _location = location }

        var location: CGPoint? {
            get { lock.withLock { _location } }
            set { lock.withLock { _location = newValue } }
        }
        var warps: [CGPoint] { lock.withLock { _warps } }

        func warp(to point: CGPoint) {
            lock.withLock {
                _warps.append(point)
                _location = point
            }
        }
    }

    final class FakeClock {
        private let lock = NSLock()
        private var _current = Date(timeIntervalSince1970: 1_000_000)
        var current: Date { lock.withLock { _current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { _current += seconds } }
    }

    struct Boom: Error {}

    private func mouseMoved() -> CGEvent {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left)!
    }

    func testDropsUserEventsButPassesMarked() async {
        let tap = FakeTap()
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: Date.init)

        let ours = mouseMoved()
        ours.setIntegerValueField(.eventSourceUserData, value: InputHold.marker)
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0x24, keyDown: true)!

        let verdicts = await hold.around { () -> (user: Bool, key: Bool, ours: Bool)? in
            guard let dropping = tap.dropping else { return nil }
            return (dropping(mouseMoved()), dropping(key), dropping(ours))
        }

        XCTAssertEqual(verdicts?.user, true)
        XCTAssertEqual(verdicts?.key, true)
        XCTAssertEqual(verdicts?.ours, false)
        XCTAssertNil(tap.dropping)
        XCTAssertEqual(tap.stops, 1)
    }

    func testRestoresCursorAfterBody() async {
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let hold = InputHold(tap: FakeTap(), cursor: cursor, now: Date.init)

        await hold.around {
            // The click moves the pointer onto Safari's button.
            cursor.location = CGPoint(x: 640, y: 480)
        }

        XCTAssertEqual(cursor.warps, [CGPoint(x: 100, y: 200)])
        XCTAssertEqual(cursor.location, CGPoint(x: 100, y: 200))
    }

    func testHoldReleasesAfterCapEvenIfEffectNeverArrives() async {
        let tap = FakeTap()
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let clock = FakeClock()
        let released = expectation(description: "tap stopped by the cap")
        tap.onStop = { released.fulfill() }
        let hold = InputHold(tap: tap, cursor: cursor, cap: 0.05, now: { clock.current })

        await hold.around {
            let dropping = tap.dropping
            cursor.location = CGPoint(x: 640, y: 480)
            // The effect never shows; the body is still waiting for it when
            // the cap runs out.
            clock.advance(0.06)
            XCTAssertEqual(dropping?(mouseMoved()), false, "past the cap nothing is dropped")
            await fulfillment(of: [released], timeout: 2)
            XCTAssertNil(tap.dropping)
            XCTAssertEqual(cursor.warps, [CGPoint(x: 100, y: 200)])
        }

        XCTAssertEqual(tap.stops, 1)
        XCTAssertEqual(cursor.warps.count, 1)
    }

    func testReleasesWhenBodyThrows() async {
        let tap = FakeTap()
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let hold = InputHold(tap: tap, cursor: cursor, now: Date.init)

        do {
            try await hold.around {
                cursor.location = CGPoint(x: 640, y: 480)
                throw Boom()
            }
            XCTFail("expected the body's error")
        } catch {
            XCTAssertTrue(error is Boom)
        }

        XCTAssertNil(tap.dropping)
        XCTAssertEqual(tap.stops, 1)
        XCTAssertEqual(cursor.warps, [CGPoint(x: 100, y: 200)])
    }

    func testRunsUnheldWhenTapCannotStart() async {
        let tap = FakeTap(canStart: false)
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: Date.init)
        var runs = 0

        let result = await hold.around { () -> Int in
            runs += 1
            return 7
        }

        XCTAssertEqual(result, 7)
        XCTAssertEqual(runs, 1)
        XCTAssertNil(tap.dropping)
    }
}
