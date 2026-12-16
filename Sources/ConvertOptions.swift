import Foundation

/// The CLI flags a conversion passes. A conversion with Xcode builds, signs
/// and installs; one without stages a temporary extension. Only what differs
/// between runs lives here.
struct ConvertOptions {
    var inputPath: String = ""
    var appName: String = ""
    /// Apple team id to sign with, or "auto" to let the CLI detect one.
    var team: String = "auto"
    var force: Bool = false              // --force

    /// Build argv (excluding the leading cli.js path) for a conversion.
    func conversionArgs() -> [String] {
        var args = [inputPath, "--install", "--team", team]
        if !appName.isEmpty { args += ["--app-name", appName] }
        if force { args.append("--force") }
        return args
    }

    /// Build argv for a conversion without Xcode: the CLI stages the extension
    /// as `staged_extension` inside `outputDir`, for Safari to load as a
    /// temporary extension. Converting into the same folder again replaces it
    /// in place. Nothing is built or signed, so there's no team.
    func temporaryConversionArgs(outputDir: URL) -> [String] {
        var args = [inputPath, "--temp-load", "-o", outputDir.path]
        if !appName.isEmpty { args += ["--app-name", appName] }
        if force { args.append("--force") }
        return args
    }

    /// Build argv for putting the extension on an iPhone or iPad. Same app
    /// name and team as the Mac build, so the device gets the same bundle id
    /// and a reinstall replaces the app in place.
    func deviceInstallArgs(udid: String, resultPath: String) -> [String] {
        var args = [inputPath, "--platforms", "ios", "--install", "--device", udid, "--verify",
                    "--result", resultPath, "--team", team]
        if !appName.isEmpty { args += ["--app-name", appName] }
        if force { args.append("--force") }
        return args
    }

    /// Sign with the best team this Mac has. The id is named only when the app
    /// overrides the CLI's own pick: on a Mac holding a personal team and a paid
    /// one, the CLI left alone takes whichever Xcode cached first. Every other
    /// time it's "auto" — the CLI lands on the same team, and an auto-detected
    /// team that turns out unable to sign (no Xcode account, a revoked
    /// certificate) is rebuilt ad-hoc instead of failing the run. A named team
    /// gets no such fallback (aqueduct 1.18.3, Viaduct-CLI issue #19).
    mutating func useTeam(from teams: [SigningAccount.Team]) {
        if let chosen = SigningAccount.signingTeam(from: teams), chosen != teams.first {
            team = chosen.id
        } else {
            team = "auto"
        }
    }

    /// Validation message, or nil if OK to run a conversion.
    func validationError() -> String? {
        if inputPath.isEmpty { return "Choose an input (.zip, .crx, or extension folder)." }
        if !FileManager.default.fileExists(atPath: inputPath) {
            return "Input path does not exist: \(inputPath)"
        }
        return nil
    }
}
