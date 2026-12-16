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
        private var _starts = 0
        let canStart: Bool
        var onStop: (() -> Void)?

        init(canStart: Bool = true) { self.canStart = canStart }

        var dropping: ((CGEvent) -> Bool)? { lock.withLock { _dropping } }
        var stops: Int { lock.withLock { _stops } }
        /// Every attempt to start, including ones that couldn't.
        var starts: Int { lock.withLock { _starts } }

        func start(dropping: @escaping (CGEvent) -> Bool) -> Bool {
            lock.withLock { _starts += 1 }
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

    /// The idle wait a held input never needs.
    private let neverIdle: () async -> Bool = {
        XCTFail("waited for idle with the tap running")
        return false
    }

    /// A guard on `clock` whose user last touched the keyboard or mouse at
    /// `lastInput()`, with Safari in front and the target key.
    private func makeGuard(clock: FakeClock, lastInput: @escaping () -> Date) -> RealInputGuard {
        RealInputGuard(
            secondsSinceInput: { clock.current.timeIntervalSince(lastInput()) },
            safariFrontmost: { true },
            targetIsKey: { true },
            sleep: { clock.advance($0) },
            now: { clock.current }
        )
    }

    private func mouseMoved() -> CGEvent {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left)!
    }

    func testDropsUserEventsButPassesMarked() async throws {
        let tap = FakeTap()
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: Date.init)

        let ours = mouseMoved()
        ours.setIntegerValueField(.eventSourceUserData, value: InputHold.marker)
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0x24, keyDown: true)!

        let verdicts = try await hold.around(ifUnavailable: neverIdle) { () -> (user: Bool, key: Bool, ours: Bool)? in
            guard let dropping = tap.dropping else { return nil }
            return (dropping(mouseMoved()), dropping(key), dropping(ours))
        }

        XCTAssertEqual(verdicts?.user, true)
        XCTAssertEqual(verdicts?.key, true)
        XCTAssertEqual(verdicts?.ours, false)
        XCTAssertNil(tap.dropping)
        XCTAssertEqual(tap.stops, 1)
    }

    func testRestoresCursorAfterBody() async throws {
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let hold = InputHold(tap: FakeTap(), cursor: cursor, now: Date.init)

        try await hold.around(ifUnavailable: neverIdle) {
            // The click moves the pointer onto Safari's button.
            cursor.location = CGPoint(x: 640, y: 480)
        }

        XCTAssertEqual(cursor.warps, [CGPoint(x: 100, y: 200)])
        XCTAssertEqual(cursor.location, CGPoint(x: 100, y: 200))
    }

    func testHoldReleasesAfterCapEvenIfEffectNeverArrives() async throws {
        let tap = FakeTap()
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let clock = FakeClock()
        let released = expectation(description: "tap stopped by the cap")
        tap.onStop = { released.fulfill() }
        let hold = InputHold(tap: tap, cursor: cursor, now: { clock.current })

        try await hold.around(cap: 0.05, ifUnavailable: neverIdle) {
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
            try await hold.around(ifUnavailable: neverIdle) {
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

    func testRunsUnheldWhenTapCannotStart() async throws {
        let tap = FakeTap(canStart: false)
        let clock = FakeClock()
        let start = clock.current
        // The user was typing right up to now.
        let guard_ = makeGuard(clock: clock, lastInput: { start })
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: { clock.current })
        var ranAfter: [TimeInterval] = []

        let result = try await hold.around(ifUnavailable: guard_.waitUntilIdle) { () -> Int in
            ranAfter.append(clock.current.timeIntervalSince(start))
            return 7
        }

        XCTAssertEqual(result, 7)
        XCTAssertEqual(ranAfter.count, 1)
        XCTAssertGreaterThanOrEqual(ranAfter[0], RealInputGuard.quietPeriod - 1e-6)
        XCTAssertLessThan(ranAfter[0], RealInputGuard.quietPeriod + 0.15)
        XCTAssertNil(tap.dropping)
    }

    func testIdleFallbackGivesUpLikeTheGuard() async {
        let tap = FakeTap(canStart: false)
        let clock = FakeClock()
        let start = clock.current
        // The user never stops.
        let guard_ = makeGuard(clock: clock, lastInput: { clock.current })
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: { clock.current })
        var runs = 0

        do {
            try await hold.around(ifUnavailable: guard_.waitUntilIdle) { runs += 1 }
            XCTFail("expected the hold to give up")
        } catch {
            XCTAssertTrue(error is InputHold.NotIdle)
        }

        XCTAssertEqual(runs, 0)
        XCTAssertGreaterThanOrEqual(clock.current.timeIntervalSince(start), RealInputGuard.giveUp - 1e-6)
        XCTAssertLessThan(clock.current.timeIntervalSince(start), RealInputGuard.giveUp + 0.5)
    }

    func testCapCanBeLongerForOneHold() async throws {
        let tap = FakeTap()
        let clock = FakeClock()
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: { clock.current })

        let verdicts = try await hold.around(cap: 2, ifUnavailable: neverIdle) { () -> [Bool?] in
            let dropping = tap.dropping
            clock.advance(1.5)
            let early = dropping?(mouseMoved())
            clock.advance(0.6)
            return [early, dropping?(mouseMoved())]
        }

        XCTAssertEqual(verdicts, [true, false])
    }

    func testNestedHoldLeavesTapAndCursorToTheOuterOne() async throws {
        let tap = FakeTap()
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let hold = InputHold(tap: tap, cursor: cursor, now: Date.init)

        try await hold.around(cap: 2, ifUnavailable: neverIdle) {
            for target in [CGPoint(x: 640, y: 480), CGPoint(x: 700, y: 500)] {
                try await hold.around(ifUnavailable: neverIdle) {
                    cursor.location = target
                }
                // Between the inner sends the user is still held off and the
                // pointer stays where the send left it.
                XCTAssertEqual(tap.dropping?(mouseMoved()), true)
                XCTAssertEqual(cursor.warps, [])
            }
        }

        XCTAssertEqual(tap.starts, 1)
        XCTAssertEqual(tap.stops, 1)
        XCTAssertNil(tap.dropping)
        XCTAssertEqual(cursor.warps, [CGPoint(x: 100, y: 200)])
    }

    func testOuterCapEndsHoldWhileInnerSendsContinue() async throws {
        let tap = FakeTap()
        let cursor = FakeCursor(at: CGPoint(x: 100, y: 200))
        let clock = FakeClock()
        let released = expectation(description: "tap stopped by the outer cap")
        tap.onStop = { released.fulfill() }
        let hold = InputHold(tap: tap, cursor: cursor, now: { clock.current })

        try await hold.around(cap: 0.05, ifUnavailable: neverIdle) {
            let dropping = tap.dropping
            try await hold.around(ifUnavailable: neverIdle) {
                clock.advance(0.06)
                XCTAssertEqual(dropping?(mouseMoved()), false, "past the outer cap nothing is dropped")
                await fulfillment(of: [released], timeout: 2)
            }
            // A send after the cap goes out unheld; it doesn't start the tap again.
            try await hold.around(ifUnavailable: neverIdle) {
                XCTAssertNil(tap.dropping)
            }
        }

        XCTAssertEqual(tap.starts, 1)
        XCTAssertEqual(tap.stops, 1)
        XCTAssertEqual(cursor.warps, [CGPoint(x: 100, y: 200)])
    }

    func testUnavailableTapWaitsForIdleOnceForTheOuterHold() async throws {
        let tap = FakeTap(canStart: false)
        let hold = InputHold(tap: tap, cursor: FakeCursor(at: .zero), now: Date.init)
        var idleWaits = 0
        var sends = 0

        try await hold.around(cap: 2, ifUnavailable: { idleWaits += 1; return true }) {
            for _ in 0..<2 {
                try await hold.around(ifUnavailable: neverIdle) { sends += 1 }
            }
        }

        XCTAssertEqual(idleWaits, 1)
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(tap.starts, 1)
    }
}
