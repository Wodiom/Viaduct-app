import AppKit

final class AgentDelegate: NSObject, NSApplicationDelegate {}

let app = NSApplication.shared
let delegate = AgentDelegate()
app.delegate = delegate
// No Dock icon, no menu bar, never frontmost: Safari has to stay the active app.
app.setActivationPolicy(.prohibited)
app.run()
