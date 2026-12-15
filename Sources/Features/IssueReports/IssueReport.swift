import Foundation

/// Builds the reports the app sends: the extension, every version that
/// matters and the log, so the reporter only adds a sentence.
enum IssueReport {
    /// A conversion that failed, or that the won't-work check stopped.
    static func conversionFailure(extensionName: String, version: String?, storeId: String?, summary: String?,
                                  log: [String], cliVersion: String) -> ProblemReport {
        var sections: [ProblemReport.Section] = [.init(heading: "Extension",
                                                       text: describe(extensionName, version: version, storeId: storeId))]
        if let summary { sections.append(.init(heading: "Viaduct said", text: summary)) }
        sections += [.init(heading: "Versions", text: "Viaduct \(appVersion) · CLI \(cliVersion)"),
                     .init(heading: "OS & Xcode version", text: systemLine)]
        return ProblemReport(kind: .conversionFailure, title: "Conversion failed: \(extensionName)",
                             sections: sections, log: log)
    }

    /// What a report calls the extension: its manifest name, else the name the
    /// app was given (a store install that failed before anything downloaded
    /// has only that), else the file's name.
    static func extensionName(manifestName: String?, appName: String, inputPath: String) -> String {
        if let manifestName, !manifestName.isEmpty { return manifestName }
        if !appName.isEmpty { return appName }
        if !inputPath.isEmpty { return URL(fileURLWithPath: inputPath).deletingPathExtension().lastPathComponent }
        return "Unknown extension"
    }

    /// An extension that installed but misbehaves.
    static func convertedButBroken(extensionName: String, version: String?, storeId: String?,
                                   cliVersion: String) -> ProblemReport {
        let steps = "1. Converted it with the Viaduct app \(appVersion) (CLI \(cliVersion))\n2. Turned it on in Safari"
        return ProblemReport(
            kind: .convertedButBroken, title: "\(extensionName) doesn't work in Safari",
            sections: [.init(heading: "Extension", text: describe(extensionName, version: version, storeId: storeId)),
                       .init(heading: "Steps to reproduce", text: steps),
                       .init(heading: "Safari & OS version", text: "Safari \(safariVersion), macOS \(osVersion)")])
    }

    /// Anything else, from Settings: the versions that matter and the last
    /// error, if any.
    static func general(cliVersion: String, lastError: String?) -> ProblemReport {
        var sections = [versions(cliVersion: cliVersion)]
        if let lastError { sections.append(.init(heading: "Last error", text: lastError)) }
        return ProblemReport(kind: .general, title: nil, sections: sections)
    }

    /// From Settings when the extensions installed without Xcode didn't load:
    /// what ViaductAgent's last run reported. The status file never holds
    /// the password.
    static func withoutXcode(status: AgentStatus?, cliVersion: String) -> ProblemReport {
        var sections = [versions(cliVersion: cliVersion)]
        if let status {
            var lines = ["Result: \(status.result.rawValue)"]
            if let step = status.error { lines.append("Step: \(step)") }
            lines.append("Last run: \(status.lastRun.ISO8601Format())")
            if !status.missing.isEmpty { lines.append("Missing folders: \(status.missing.count)") }
            sections.append(.init(heading: "Without Xcode", text: lines.joined(separator: "\n")))
        }
        return ProblemReport(kind: .general, title: nil, sections: sections)
    }

    private static func versions(cliVersion: String) -> ProblemReport.Section {
        .init(heading: "Versions",
              text: "Viaduct \(appVersion) · CLI \(cliVersion)\nmacOS \(osVersion), Safari \(safariVersion)")
    }

    private static func describe(_ name: String, version: String?, storeId: String?) -> String {
        var ext = name
        if let version, !version.isEmpty { ext += " \(version)" }
        if let storeId { ext += " / https://chromewebstore.google.com/detail/\(storeId)" }
        return ext
    }

    // MARK: - Versions

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }

    private static var systemLine: String {
        "macOS \(osVersion), \(xcodeVersion.map { "Xcode \($0)" } ?? "no Xcode found")"
    }

    private static var xcodeVersion: String? {
        CLIRunner.installedXcodeApp().flatMap { shortVersion(ofApp: $0) }
    }

    private static var safariVersion: String {
        shortVersion(ofApp: URL(fileURLWithPath: "/Applications/Safari.app")) ?? "?"
    }

    private static func shortVersion(ofApp app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }
}
