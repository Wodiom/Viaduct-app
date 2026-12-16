import Darwin
import Foundation

/// What the agent knows about the Safari session it's in, kept on disk so a
/// restarted agent still knows when it added each extension. Only the agent
/// writes it; the app reads it to tell when a new extension is in Safari.
///
/// Not signed: all it changes is whether an uninstall is noticed, so a
/// forged file can at most stop Viaduct adding back an extension the user can
/// restore.
struct AgentSession: Codable, Equatable {
    /// The Safari process the record belongs to: its pid and when it
    /// started, since a later Safari can be given the same pid. Quitting
    /// Safari ends the session, and with it the record.
    let safariPID: pid_t
    let safariStarted: Date
    /// `AgentController.addedAt`: what the agent takes Safari to have loaded,
    /// and since when.
    var addedAt: [UUID: Date]
    /// `AgentController.lastAdded`: when the agent itself last added each
    /// extension this session.
    var lastAdded: [UUID: Date]

    /// The saved record if it belongs to the Safari running now, nil for any
    /// other Safari or no record.
    static func load(from url: URL, safariPID: pid_t, safariStarted: Date) -> AgentSession? {
        guard let session = NoXcodeFile.read(AgentSession.self, from: url),
              session.safariPID == safariPID,
              // The file keeps whole seconds.
              abs(session.safariStarted.timeIntervalSince(safariStarted)) < 1
        else { return nil }
        return session
    }

    func save(to url: URL) throws {
        try NoXcodeFile.write(self, to: url)
    }

    /// When the process started, from the kernel, nil if it isn't running.
    /// Asked of the kernel rather than NSRunningApplication, which the agent
    /// can't fully rely on without NSApplication.
    static func startDate(of pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
