import CoreGraphics
import Foundation
import os

private let log = Logger(subsystem: "com.magicelk235.viaduct.agent", category: "input-hold")

/// Holds back mouse and keyboard events while it runs.
protocol EventTapping {
    /// Starts dropping every event `dropping` returns true for. Returns false
    /// when the tap can't be created, for instance without Accessibility access.
    func start(dropping: @escaping (CGEvent) -> Bool) -> Bool
    func stop()
}

/// The pointer's position, and putting it back.
protocol CursorControl {
    var location: CGPoint? { get }
    func warp(to point: CGPoint)
}

/// Keeps the user's mouse and keyboard out of Safari while Viaduct sends one
/// click or keypress and waits for it to take, so a key typed or a mouse
/// moved at that moment can't land in between.
///
/// Every event Viaduct posts carries `marker`, and only those get through.
/// The hold ends when the body returns or throws, or after `cap` seconds,
/// whichever comes first; the cap runs on its own queue so a busy caller
/// can't stretch it. The pointer goes back where it was when the hold
/// started.
///
/// Holds nest. An `around` called while another one's body runs just runs
/// its own body: the outer hold alone starts the tap, puts the pointer back
/// and ends it, and its cap bounds everything inside. That keeps a whole
/// multi-step job held without gaps between the clicks and keys in it.
///
/// If the tap can't be created, for instance without Accessibility access,
/// the body runs unheld once the user has been idle for a moment, and
/// `NotIdle` is thrown when they never are. Holds inside it don't wait again.
final class InputHold {
    /// Set as `eventSourceUserData` on every event Viaduct posts.
    static let marker: Int64 = 0x5649_4144_5543_54

    /// The tap couldn't be created and the user didn't go quiet in time.
    struct NotIdle: Error {}

    private let tap: EventTapping
    private let cursor: CursorControl
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.magicelk235.viaduct.input-hold.cap")
    private let lock = NSLock()
    /// True while an outer hold's body runs, even past its cap.
    private var active = false

    init(tap: EventTapping, cursor: CursorControl, now: @escaping () -> Date) {
        self.tap = tap
        self.cursor = cursor
        self.now = now
    }

    /// Runs `body` under the hold for at most `cap` seconds. `waitForIdle` is
    /// only called when the tap can't be created; it returns false when the
    /// user didn't go quiet.
    func around<T>(cap: TimeInterval = 1,
                   ifUnavailable waitForIdle: () async -> Bool,
                   _ body: () async throws -> T) async throws -> T {
        let outer = lock.withLock { () -> Bool in
            defer { active = true }
            return !active
        }
        guard outer else { return try await body() }
        defer { lock.withLock { active = false } }

        let start = now()
        let now = self.now
        // Past the cap nothing is dropped, even if the timer is late to stop the tap.
        let held = tap.start { event in
            event.getIntegerValueField(.eventSourceUserData) != Self.marker
                && now().timeIntervalSince(start) < cap
        }
        if !held {
            log.info("input hold unavailable; waiting for the user to be idle")
            guard await waitForIdle() else { throw NotIdle() }
        }
        // Read only now: during an idle wait the user may still have moved it.
        let saved = cursor.location

        let release = Release(tap: held ? tap : nil, cursor: cursor, saved: saved)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { release.run() }
        timer.schedule(deadline: .now() + cap)
        timer.resume()
        defer {
            release.run()
            timer.cancel()
        }
        return try await body()
    }

    /// Ends one hold, once, from whichever of the body and the cap gets there first.
    private final class Release {
        private let lock = NSLock()
        private var done = false
        private let tap: EventTapping?
        private let cursor: CursorControl
        private let saved: CGPoint?

        init(tap: EventTapping?, cursor: CursorControl, saved: CGPoint?) {
            self.tap = tap
            self.cursor = cursor
            self.saved = saved
        }

        func run() {
            let first = lock.withLock { () -> Bool in
                defer { done = true }
                return !done
            }
            guard first else { return }
            // The pointer goes back while the tap still holds the user's
            // mouse, so it doesn't jump after they've started moving again.
            if let saved { cursor.warp(to: saved) }
            tap?.stop()
        }
    }
}

/// An active session event tap. It runs on a thread of its own so it keeps
/// answering while the agent's main thread is busy; a tap that stops
/// answering gets turned off by the system, and then the user's input waits
/// until it does.
final class SessionEventTap: EventTapping {
    private static let types: [CGEventType] = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
        .scrollWheel, .keyDown, .keyUp, .flagsChanged,
    ]

    private let lock = NSLock()
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var dropping: ((CGEvent) -> Bool)?

    deinit { stop() }

    func start(dropping: @escaping (CGEvent) -> Bool) -> Bool {
        stop()
        let mask = Self.types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        lock.withLock {
            self.port = port
            self.source = source
            self.dropping = dropping
        }
        CFRunLoopAddSource(Self.runLoop, source, .commonModes)
        CFRunLoopWakeUp(Self.runLoop)
        return true
    }

    func stop() {
        let (port, source) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?) in
            defer {
                self.port = nil
                self.source = nil
                self.dropping = nil
            }
            return (self.port, self.source)
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let source { CFRunLoopRemoveSource(Self.runLoop, source, .commonModes) }
    }

    private static let callback: CGEventTapCallBack = { _, type, event, info in
        guard let info else { return Unmanaged.passUnretained(event) }
        return Unmanaged<SessionEventTap>.fromOpaque(info).takeUnretainedValue().handle(type, event)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system took the tap away; don't fight it, the hold is over.
            log.notice("input hold tap disabled by the system (\(type.rawValue))")
            stop()
            return Unmanaged.passUnretained(event)
        default:
            let dropping = lock.withLock { self.dropping }
            return dropping?(event) == true ? nil : Unmanaged.passUnretained(event)
        }
    }

    private final class LoopBox {
        var loop: CFRunLoop?
    }

    /// The run loop of the thread every tap runs on, started on first use.
    private static let runLoop: CFRunLoop = {
        let box = LoopBox()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.loop = CFRunLoopGetCurrent()
            // A run loop with nothing in it returns at once.
            RunLoop.current.add(NSMachPort(), forMode: .default)
            ready.signal()
            RunLoop.current.run()
        }
        thread.name = "com.magicelk235.viaduct.input-hold"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return box.loop!
    }()
}

/// The real pointer.
struct SystemCursor: CursorControl {
    var location: CGPoint? { CGEvent(source: nil)?.location }
    func warp(to point: CGPoint) { CGWarpMouseCursorPosition(point) }
}
