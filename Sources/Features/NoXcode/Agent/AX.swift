import ApplicationServices
import Foundation

/// Small conveniences over the AXUIElement C API. Every read returns nil (or
/// an empty list) when the attribute is missing or the app didn't answer.
extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value
    }

    func string(_ name: String) -> String? {
        attribute(name) as? String
    }

    func element(_ name: String) -> AXUIElement? {
        guard let value = attribute(name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func elements(_ name: String) -> [AXUIElement] {
        attribute(name) as? [AXUIElement] ?? []
    }

    var role: String? { string("AXRole") }
    var subrole: String? { string("AXSubrole") }
    var identifier: String? { string("AXIdentifier") }
    var title: String? { string("AXTitle") }
    var children: [AXUIElement] { elements("AXChildren") }

    /// The element's frame in global screen coordinates, top-left origin: the
    /// same space `CGEvent` mouse positions use.
    var frame: CGRect? {
        guard let position = attribute("AXPosition"), let size = attribute("AXSize"),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    @discardableResult
    func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(self, action as CFString) == .success
    }

    @discardableResult
    func set(_ name: String, to value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(self, name as CFString, value) == .success
    }

    func isSame(as other: AXUIElement?) -> Bool {
        guard let other else { return false }
        return CFEqual(self, other)
    }

    /// The first descendant, depth first in child order, that matches.
    func first(maxDepth: Int = 12, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
        guard maxDepth > 0 else { return nil }
        for child in children {
            if matches(child) { return child }
            if let found = child.first(maxDepth: maxDepth - 1, where: matches) { return found }
        }
        return nil
    }

    /// Every matching descendant, depth first in child order, which is the
    /// order they appear on screen in lists and forms.
    /// With `intoMatches` false, a match's own descendants aren't searched.
    func all(maxDepth: Int = 12, intoMatches: Bool = true, where matches: (AXUIElement) -> Bool) -> [AXUIElement] {
        var found: [AXUIElement] = []
        collect(into: &found, maxDepth: maxDepth, intoMatches: intoMatches, where: matches)
        return found
    }

    private func collect(into found: inout [AXUIElement], maxDepth: Int, intoMatches: Bool,
                         where matches: (AXUIElement) -> Bool) {
        guard maxDepth > 0 else { return }
        for child in children {
            if matches(child) {
                found.append(child)
                if !intoMatches { continue }
            }
            child.collect(into: &found, maxDepth: maxDepth - 1, intoMatches: intoMatches, where: matches)
        }
    }
}

/// Polls `probe` every `interval` until it returns a value. Nil if `timeout`
/// passes first.
func waitFor<T>(
    upTo timeout: TimeInterval,
    every interval: TimeInterval = 0.05,
    _ probe: () throws -> T?
) async throws -> T? {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if let value = try probe() { return value }
        if Date() >= deadline { return nil }
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
    }
}
